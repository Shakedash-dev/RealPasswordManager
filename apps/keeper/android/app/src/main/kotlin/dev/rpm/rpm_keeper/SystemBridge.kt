package dev.rpm.rpm_keeper

import android.annotation.SuppressLint
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.view.WindowManager
import androidx.biometric.BiometricManager.Authenticators
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** OS services for the Dart keeper. UNVERIFIED in the sandbox. */
class SystemBridge(private val ctx: Context) : MethodChannel.MethodCallHandler {
    private val main = Handler(Looper.getMainLooper())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                // noBackupFilesDir: state must never ride along in Android backups.
                "filesDir" -> result.success(ctx.noBackupFilesDir.absolutePath)
                "wrapDevice" -> result.success(deviceCrypt(true, call.argument<ByteArray>("data")!!))
                "unwrapDevice" -> result.success(deviceCrypt(false, call.argument<ByteArray>("data")!!))
                "deviceName" -> result.success(
                    Settings.Global.getString(ctx.contentResolver, Settings.Global.DEVICE_NAME) ?: Build.MODEL,
                )
                "startService" -> {
                    val i = Intent(ctx, KeeperService::class.java)
                        .putExtra("status", call.argument<String>("status") ?: "")
                    ContextCompat.startForegroundService(ctx, i)
                    result.success(null)
                }
                "stopService" -> {
                    ctx.stopService(Intent(ctx, KeeperService::class.java))
                    result.success(null)
                }
                "bringToFront" -> bringToFront(
                    call.argument<String>("title") ?: "RPM request",
                    call.argument<String>("subtitle") ?: "",
                    (call.argument<Int>("timeoutMs") ?: 60000).toLong(),
                    result,
                )
                "authenticate" -> authenticate(
                    call.argument<String>("title") ?: "RPM",
                    call.argument<String>("subtitle") ?: "",
                    result,
                )
                "setSecure" -> {
                    val secure = call.argument<Boolean>("secure") == true
                    ActivityTracker.resumed?.window?.let {
                        if (secure) it.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
                        else it.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    }
                    result.success(null)
                }
                "requestNotificationPermission" -> result.success(
                    ctx.getSystemService(NotificationManager::class.java).areNotificationsEnabled(),
                )
                "isIgnoringBatteryOptimizations" -> result.success(
                    ctx.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(ctx.packageName),
                )
                // Android 14+: full-screen intents need the user's OK unless
                // the app is a phone or alarm app. Without it, a request is a
                // heads-up notification that does not wake a dark screen.
                "canUseFullScreenIntent" -> result.success(
                    Build.VERSION.SDK_INT < 34 ||
                        ctx.getSystemService(NotificationManager::class.java).canUseFullScreenIntent(),
                )
                "requestFullScreenIntent" -> {
                    if (Build.VERSION.SDK_INT >= 34) {
                        ctx.startActivity(
                            Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT)
                                .setData(Uri.parse("package:${ctx.packageName}"))
                                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                        )
                    }
                    result.success(null)
                }
                "openStatusNotificationSettings" -> {
                    ctx.startActivity(
                        Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                            .putExtra(Settings.EXTRA_APP_PACKAGE, ctx.packageName)
                            .putExtra(Settings.EXTRA_CHANNEL_ID, KeeperService.CH_STATUS)
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                    )
                    result.success(null)
                }
                "requestIgnoreBatteryOptimizations" -> {
                    @SuppressLint("BatteryLife")
                    val i = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS)
                        .setData(Uri.parse("package:${ctx.packageName}"))
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    ctx.startActivity(i)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("system_error", e.javaClass.simpleName, null)
        }
    }

    /** Non-auth-bound key for the keeper's Noise static key at rest. */
    private fun deviceCrypt(encrypt: Boolean, data: ByteArray): ByteArray {
        val alias = "rpm_device"
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        if (!ks.containsAlias(alias)) {
            if (!encrypt) throw IllegalStateException("device key missing")
            val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
            gen.init(
                KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .build(),
            )
            gen.generateKey()
        }
        val key = ks.getKey(alias, null) as SecretKey
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        return if (encrypt) {
            c.init(Cipher.ENCRYPT_MODE, key)
            c.iv + c.doFinal(data)
        } else {
            c.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, data, 0, 12))
            c.doFinal(data, 12, data.size - 12)
        }
    }

    /**
     * If no activity is resumed, posts a high-priority notification with a
     * full-screen intent and waits for the user to open the app.
     * UNVERIFIED: Android 14+ may require the user to grant full-screen
     * intents; otherwise it is a heads-up notification the user must tap.
     */
    private fun bringToFront(title: String, subtitle: String, timeoutMs: Long, result: MethodChannel.Result) {
        val km = ctx.getSystemService(android.app.KeyguardManager::class.java)
        if (ActivityTracker.resumed != null && !km.isKeyguardLocked) return result.success(true)
        // Keep the CPU up while the request waits for the user (screen off).
        val wake = ctx.getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "rpm:request")
            .apply { setReferenceCounted(false); acquire(timeoutMs + 5_000) }
        var done = false
        lateinit var waiter: (FragmentActivity) -> Unit
        val timeout = Runnable {
            if (done) return@Runnable
            done = true
            ActivityTracker.cancel(waiter)
            KeeperService.clearRequest(ctx)
            wake.release()
            result.success(false)
        }
        waiter = { _ ->
            if (!done) {
                done = true
                main.removeCallbacks(timeout)
                KeeperService.clearRequest(ctx)
                wake.release()
                result.success(true)
            }
        }
        KeeperService.postRequest(ctx, title, subtitle)
        ActivityTracker.whenResumed(waiter)
        main.postDelayed(timeout, timeoutMs)
    }

    private fun authenticate(title: String, subtitle: String, result: MethodChannel.Result) {
        val activity = ActivityTracker.resumed ?: return result.success(false)
        val prompt = BiometricPrompt(activity, ContextCompat.getMainExecutor(ctx),
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(r: BiometricPrompt.AuthenticationResult) = result.success(true)
                override fun onAuthenticationError(code: Int, msg: CharSequence) = result.success(false)
            })
        prompt.authenticate(
            BiometricPrompt.PromptInfo.Builder()
                .setTitle(title)
                .setSubtitle(subtitle)
                .setAllowedAuthenticators(Authenticators.BIOMETRIC_STRONG or Authenticators.DEVICE_CREDENTIAL)
                .build(),
        )
    }
}
