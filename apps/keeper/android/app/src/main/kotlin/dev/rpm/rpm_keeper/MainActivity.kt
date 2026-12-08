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
 * as a plain cover (no app content), and asks the system to unlock, which
 * shows the fingerprint / PIN screen. Once unlocked this activity is on top,
 * so the request continues here without tapping the notification.
 *
 * The unlock is asked for once the window has focus: asked earlier (screen
 * still turning on) Android cancels it, which is the likely reason it only
 * worked sometimes. Tapping the cover asks again.
 * UNVERIFIED in the sandbox: needs a device.
 */
class MainActivity : FlutterFragmentActivity() {
    companion object {
        const val EXTRA_REQUEST = "rpm_request"
        private const val TEXT_WAIT = "Request from your computer\n\nUnlock to answer it"
        private const val TEXT_TAP = "Request from your computer\n\nTap to unlock"
    }

    private var cover: TextView? = null
    private var userPresent: BroadcastReceiver? = null
    private var wantUnlock = false
    private var asking = false

    override fun getCachedEngineId(): String = RpmApplication.ENGINE_ID

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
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
        if (!keyguard.isKeyguardLocked) return
        setShowWhenLocked(true)
        setTurnScreenOn(true)
        showCover()
        watchUnlock()
        wantUnlock = true
        if (hasWindowFocus()) askUnlock()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus && wantUnlock) askUnlock()
    }

    /** Shows the system's fingerprint / PIN screen over ours. */
    private fun askUnlock() {
        if (asking) return
        if (!keyguard.isKeyguardLocked) return unlocked()
        asking = true
        keyguard.requestDismissKeyguard(this, object : KeyguardManager.KeyguardDismissCallback() {
            override fun onDismissSucceeded() {
                asking = false
                unlocked()
            }
            override fun onDismissCancelled() = notNow()
            override fun onDismissError() = notNow()
        })
    }

    private fun notNow() {
        asking = false
        cover?.text = TEXT_TAP
    }

    /** Hides the app while it shows over the lock screen. */
    private fun showCover() {
        if (cover != null) return
        cover = TextView(this).apply {
            text = TEXT_WAIT
            setTextColor(Color.WHITE)
            textSize = 20f
            gravity = Gravity.CENTER
            setPadding(64, 64, 64, 64)
            setBackgroundColor(Color.rgb(0x0E, 0x12, 0x2B))
            isClickable = true
            setOnClickListener { askUnlock() }
        }
        addContentView(cover, ViewGroup.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT,
        ))
    }

    /** Unlocked from the lock screen itself (e.g. fingerprint) rather than our prompt. */
    private fun watchUnlock() {
        if (userPresent != null) return
        userPresent = object : BroadcastReceiver() {
            override fun onReceive(c: Context, i: Intent) = unlocked()
        }
        registerReceiver(userPresent, IntentFilter(Intent.ACTION_USER_PRESENT))
    }

    private fun unlocked() {
        wantUnlock = false
        (cover?.parent as? ViewGroup)?.removeView(cover)
        cover = null
        userPresent?.let { runCatching { unregisterReceiver(it) } }
        userPresent = null
        setShowWhenLocked(false)
        setTurnScreenOn(false)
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
