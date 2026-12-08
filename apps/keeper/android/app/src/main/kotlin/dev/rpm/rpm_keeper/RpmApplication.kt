package dev.rpm.rpm_keeper

import android.app.Activity
import android.app.Application
import android.app.KeyguardManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import androidx.fragment.app.FragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/**
 * Owns the Flutter engine so the Dart keeper (TCP listener, registry) keeps
 * running when the activity is closed. [KeeperService] keeps the process
 * alive. UNVERIFIED here: process survival under Doze / OEM battery savers.
 */
class RpmApplication : Application() {
    companion object {
        const val ENGINE_ID = "rpm"
    }

    override fun onCreate() {
        super.onCreate()
        ActivityTracker.install(this)
        val engine = FlutterEngine(this)
        val messenger = engine.dartExecutor.binaryMessenger
        MethodChannel(messenger, "rpm/keystore").setMethodCallHandler(KeystoreBridge(this))
        MethodChannel(messenger, "rpm/system").setMethodCallHandler(SystemBridge(this))
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
    }
}

/**
 * Tracks the resumed activity; BiometricPrompt needs a foreground
 * FragmentActivity. Waiters run only once the device is also unlocked: an
 * activity resumed over the lock screen cannot use the entry keys.
 */
object ActivityTracker : Application.ActivityLifecycleCallbacks {
    @Volatile var resumed: FragmentActivity? = null
        private set
    private val waiters = mutableListOf<(FragmentActivity) -> Unit>()
    private val main = Handler(Looper.getMainLooper())

    fun install(app: Application) = app.registerActivityLifecycleCallbacks(this)

    /** Calls [cb] on the main thread once an activity is resumed (now if already). */
    fun whenResumed(cb: (FragmentActivity) -> Unit) {
        synchronized(waiters) { waiters.add(cb) }
        main.post { recheck() }
    }

    fun cancel(cb: (FragmentActivity) -> Unit) = synchronized(waiters) { waiters.remove(cb) }

    private fun locked(a: Activity) =
        a.getSystemService(KeyguardManager::class.java).isKeyguardLocked

    override fun onActivityResumed(activity: Activity) {
        val fa = activity as? FragmentActivity ?: return
        resumed = fa
        recheck()
    }

    /** Runs the waiters if an activity is resumed and the device unlocked. */
    fun recheck() {
        val fa = resumed ?: return
        if (locked(fa)) return
        val pending = synchronized(waiters) { waiters.toList().also { waiters.clear() } }
        pending.forEach { main.post { it(fa) } }
    }

    override fun onActivityPaused(activity: Activity) {
        if (resumed === activity) resumed = null
    }

    override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) {}
    override fun onActivityStarted(activity: Activity) {}
    override fun onActivityStopped(activity: Activity) {}
    override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) {}
    override fun onActivityDestroyed(activity: Activity) {}
}
