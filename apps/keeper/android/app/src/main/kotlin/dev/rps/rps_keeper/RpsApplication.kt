package dev.rps.rps_keeper

import android.app.Activity
import android.app.Application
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
class RpsApplication : Application() {
    companion object {
        const val ENGINE_ID = "rps"
    }

    override fun onCreate() {
        super.onCreate()
        ActivityTracker.install(this)
        val engine = FlutterEngine(this)
        val messenger = engine.dartExecutor.binaryMessenger
        MethodChannel(messenger, "rps/keystore").setMethodCallHandler(KeystoreBridge(this))
        MethodChannel(messenger, "rps/system").setMethodCallHandler(SystemBridge(this))
        engine.dartExecutor.executeDartEntrypoint(DartExecutor.DartEntrypoint.createDefault())
        FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
    }
}

/** Tracks the resumed activity; BiometricPrompt needs a foreground FragmentActivity. */
object ActivityTracker : Application.ActivityLifecycleCallbacks {
    @Volatile var resumed: FragmentActivity? = null
        private set
    private val waiters = mutableListOf<(FragmentActivity) -> Unit>()
    private val main = Handler(Looper.getMainLooper())

    fun install(app: Application) = app.registerActivityLifecycleCallbacks(this)

    /** Calls [cb] on the main thread once an activity is resumed (now if already). */
    fun whenResumed(cb: (FragmentActivity) -> Unit) {
        val a = resumed
        if (a != null) main.post { cb(a) } else synchronized(waiters) { waiters.add(cb) }
    }

    fun cancel(cb: (FragmentActivity) -> Unit) = synchronized(waiters) { waiters.remove(cb) }

    override fun onActivityResumed(activity: Activity) {
        val fa = activity as? FragmentActivity ?: return
        resumed = fa
        val pending = synchronized(waiters) { waiters.toList().also { waiters.clear() } }
        pending.forEach { it(fa) }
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
