package dev.rps.rps_keeper

import android.content.Context
import android.content.pm.PackageManager
import android.security.keystore.KeyGenParameterSpec
import android.util.Log
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import androidx.biometric.BiometricManager.Authenticators
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.KeyStore
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Per-entry AES-256-GCM keys in Android Keystore. Each key:
 *  - is non-exportable, StrongBox-backed when available,
 *  - needs strong biometric auth for EVERY operation (timeout 0),
 *  - is invalidated when a new biometric is enrolled,
 *  - is only usable while the device is unlocked.
 * The auth is bound to the operation via BiometricPrompt.CryptoObject, so
 * approving one prompt authorises exactly one seal/open.
 *
 * UNVERIFIED in the sandbox: all of this needs a real device.
 */
class KeystoreBridge(private val ctx: Context) : MethodChannel.MethodCallHandler {
    private val ks: KeyStore by lazy { KeyStore.getInstance("AndroidKeyStore").apply { load(null) } }
    private val prefs by lazy { ctx.getSharedPreferences("rps_key_auth", Context.MODE_PRIVATE) }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            val alias = call.argument<String>("alias") ?: return result.error("bad_args", "alias", null)
            require(alias.startsWith("rps_e_")) { "bad alias" }
            when (call.method) {
                "createKey" -> {
                    createKey(alias, call.argument<String>("auth") ?: "biometric")
                    result.success(null)
                }
                "containsKey" -> result.success(ks.containsAlias(alias))
                "deleteKey" -> {
                    if (ks.containsAlias(alias)) ks.deleteEntry(alias)
                    prefs.edit().remove(alias).apply()
                    result.success(null)
                }
                "seal", "open" -> crypt(
                    encrypt = call.method == "seal",
                    alias = alias,
                    data = call.argument<ByteArray>("data")!!,
                    aad = call.argument<ByteArray>("aad")!!,
                    title = call.argument<String>("title") ?: "RPS",
                    subtitle = call.argument<String>("subtitle") ?: "",
                    result = result,
                )
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            fail(result, call.method, e)
        }
    }

    /** Logs the full exception to logcat (tag RpsKeystore) and reports its class and message. */
    private fun fail(result: MethodChannel.Result, op: String, e: Exception) {
        Log.e("RpsKeystore", "$op failed", e)
        result.error("keystore_error", "${e.javaClass.simpleName}: ${e.message ?: ""}".take(300), null)
    }

    private fun createKey(alias: String, auth: String) {
        if (ks.containsAlias(alias)) throw IllegalStateException("alias exists")
        fun spec(strongBox: Boolean) = KeyGenParameterSpec.Builder(
            alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
            .setUserAuthenticationRequired(true)
            .setUserAuthenticationParameters(0, KeyProperties.AUTH_BIOMETRIC_STRONG)
            .setInvalidatedByBiometricEnrollment(true)
            .setUnlockedDeviceRequired(true)
            .setIsStrongBoxBacked(strongBox)
            .build()

        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        val hasStrongBox = ctx.packageManager.hasSystemFeature(PackageManager.FEATURE_STRONGBOX_KEYSTORE)
        try {
            gen.init(spec(hasStrongBox))
            gen.generateKey()
        } catch (e: StrongBoxUnavailableException) {
            gen.init(spec(false))
            gen.generateKey()
        }
        prefs.edit().putString(alias, auth).apply()
    }

    private fun crypt(
        encrypt: Boolean, alias: String, data: ByteArray, aad: ByteArray,
        title: String, subtitle: String, result: MethodChannel.Result,
    ) {
        val key = ks.getKey(alias, null) as? SecretKey ?: return result.error("no_key", alias, null)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        try {
            if (encrypt) {
                cipher.init(Cipher.ENCRYPT_MODE, key)
            } else {
                if (data.size < 12 + 16) return result.error("unwrap_failed", "short", null)
                cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, data, 0, 12))
            }
        } catch (e: KeyPermanentlyInvalidatedException) {
            Log.w("RpsKeystore", "key invalidated: $alias", e)
            return result.error("invalidated", null, null)
        }

        val needsCredential = prefs.getString(alias, "biometric") == "biometric+pin"
        val activity = ActivityTracker.resumed ?: return result.error("denied", "app not in foreground", null)

        fun runCrypto() {
            val prompt = BiometricPrompt(activity, ContextCompat.getMainExecutor(ctx),
                object : BiometricPrompt.AuthenticationCallback() {
                    override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) {
                        try {
                            val c = r.cryptoObject?.cipher ?: return result.error("denied", "no cipher", null)
                            c.updateAAD(aad)
                            val out = if (encrypt) c.iv + c.doFinal(data) else c.doFinal(data, 12, data.size - 12)
                            result.success(out)
                        } catch (e: AEADBadTagException) {
                            result.error("unwrap_failed", null, null)
                        } catch (e: Exception) {
                            fail(result, if (encrypt) "seal" else "open", e)
                        }
                    }

                    override fun onAuthenticationError(code: Int, msg: CharSequence) {
                        Log.i("RpsKeystore", "auth error $code: $msg")
                        result.error("denied", msg.toString(), null)
                    }
                    // onAuthenticationFailed: one bad finger; the prompt stays up.
                })
            val info = BiometricPrompt.PromptInfo.Builder()
                .setTitle(title)
                .setSubtitle(subtitle)
                .setNegativeButtonText("Deny")
                .setConfirmationRequired(true)
                .setAllowedAuthenticators(Authenticators.BIOMETRIC_STRONG)
                .build()
            prompt.authenticate(info, BiometricPrompt.CryptoObject(cipher))
        }

        if (!needsCredential) return runCrypto()
        // biometric+pin: screen-lock credential first (no crypto), then the
        // biometric-bound key operation. Two prompts, both required.
        val pre = BiometricPrompt(activity, ContextCompat.getMainExecutor(ctx),
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) = runCrypto()
                override fun onAuthenticationError(code: Int, msg: CharSequence) {
                    result.error("denied", msg.toString(), null)
                }
            })
        pre.authenticate(
            BiometricPrompt.PromptInfo.Builder()
                .setTitle(title)
                .setSubtitle("Enter your screen lock first")
                .setAllowedAuthenticators(Authenticators.DEVICE_CREDENTIAL)
                .build(),
        )
    }
}
