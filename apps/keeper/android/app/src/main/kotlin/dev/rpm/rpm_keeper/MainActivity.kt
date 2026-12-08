package dev.rpm.rpm_keeper

import android.Manifest
import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.graphics.Color
import android.os.Build
import android.os.Bundle
import android.view.Gravity
import android.view.ViewGroup
import android.widget.TextView
import io.flutter.embedding.android.FlutterFragmentActivity

/**
 * Attaches to the engine owned by [RpmApplication]; never destroys it.
 *
 * Opened by a request notification (extra [EXTRA_REQUEST]) while the screen
 * is off or locked: it turns the screen on, shows over the lock screen only
 * as a plain cover (no app content), and asks for the unlock. The entry keys
 * need an unlocked device anyway. UNVERIFIED in the sandbox: needs a device.
 */
class MainActivity : FlutterFragmentActivity() {
    companion object {
        const val EXTRA_REQUEST = "rpm_request"
    }

    private var cover: TextView? = null
    private var userPresent: BroadcastReceiver? = null

    override fun getCachedEngineId(): String = RpmApplication.ENGINE_ID

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setTurnScreenOn(true)
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
        }
        handleRequest(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleRequest(intent)
    }

    private val keyguard get() = getSystemService(KeyguardManager::class.java)

    private fun handleRequest(i: Intent?) {
        if (i?.getBooleanExtra(EXTRA_REQUEST, false) != true) return
        i.removeExtra(EXTRA_REQUEST)
        setTurnScreenOn(true)
        if (!keyguard.isKeyguardLocked) return
        setShowWhenLocked(true)
        showCover()
        watchUnlock()
        keyguard.requestDismissKeyguard(this, object : KeyguardManager.KeyguardDismissCallback() {
            override fun onDismissSucceeded() = unlocked()
            override fun onDismissCancelled() {
                cover?.text = "Unlock your phone to answer the request from your computer."
            }
            override fun onDismissError() {
                cover?.text = "Unlock your phone to answer the request from your computer."
            }
        })
    }

    /** Hides the app while it shows over the lock screen. */
    private fun showCover() {
        if (cover != null) return
        cover = TextView(this).apply {
            text = "Unlock to answer the request"
            setTextColor(Color.WHITE)
            textSize = 20f
            gravity = Gravity.CENTER
            setPadding(64, 64, 64, 64)
            setBackgroundColor(Color.rgb(0x0E, 0x12, 0x2B))
            isClickable = true
        }
        addContentView(cover, ViewGroup.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT,
        ))
    }

    /** Unlocked from the lock screen itself rather than our prompt. */
    private fun watchUnlock() {
        if (userPresent != null) return
        userPresent = object : BroadcastReceiver() {
            override fun onReceive(c: Context, i: Intent) = unlocked()
        }
        registerReceiver(userPresent, IntentFilter(Intent.ACTION_USER_PRESENT))
    }

    private fun unlocked() {
        (cover?.parent as? ViewGroup)?.removeView(cover)
        cover = null
        userPresent?.let { runCatching { unregisterReceiver(it) } }
        userPresent = null
        setShowWhenLocked(false)
        ActivityTracker.recheck()
    }

    override fun onResume() {
        super.onResume()
        if (cover != null && !keyguard.isKeyguardLocked) unlocked()
    }

    override fun onDestroy() {
        userPresent?.let { runCatching { unregisterReceiver(it) } }
        userPresent = null
        super.onDestroy()
    }
}
