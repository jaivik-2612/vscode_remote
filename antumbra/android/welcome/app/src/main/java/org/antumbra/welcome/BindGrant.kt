package org.antumbra.welcome

import android.annotation.SuppressLint
import android.os.IBinder
import java.lang.reflect.InvocationTargetException
import kotlin.system.exitProcess

/**
 * The Tor widget's bind grant (UI5), run by the module as root, never by
 * the app:
 *
 *     CLASSPATH=<Welcome's APK> app_process /system/bin org.antumbra.welcome.BindGrant PACKAGE USER
 *
 * Antumbra's first home screen puts Welcome's Tor widget (TorWidget) on
 * the launcher's top row. A launcher that is not a privileged app may bind
 * it only once the person or the system allows that launcher to bind
 * widgets; until then it shows a set-up card. `cmd appwidget grantbind`
 * has no shell command on Android 16 (run 95), so this asks the app-widget
 * service directly, as root, for the same grant (setBindAppWidgetPermission,
 * the one Settings gives when the person taps "Always allow"). It grants
 * nothing else: the launcher stays an ordinary system app, never priv-app.
 *
 * Exits 0 when the grant is given, 1 when the service refused or is not
 * there, 2 for bad arguments.
 */
object BindGrant {
    /** A package name: two or more dot-separated Java identifiers. */
    private val PACKAGE = Regex("^[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z][A-Za-z0-9_]*)+$")

    /** The package and the Android user number, or null if either is bad. */
    fun parse(args: Array<String>): Pair<String, Int>? {
        if (args.size != 2 || !PACKAGE.matches(args[0])) return null
        val user = args[1].takeIf { it.length in 1..6 && it.all(Char::isDigit) }?.toInt() ?: return null
        return args[0] to user
    }

    @JvmStatic
    fun main(args: Array<String>) {
        val (pkg, user) = parse(args) ?: run {
            System.err.println("bind-grant: usage: BindGrant PACKAGE USER")
            exitProcess(2)
        }
        try {
            grant(pkg, user)
        } catch (e: Throwable) {
            val why = (e as? InvocationTargetException)?.targetException ?: e
            System.err.println("bind-grant: not granted: ${why.javaClass.simpleName}: ${why.message}")
            exitProcess(1)
        }
        println("bind-grant: $pkg may bind widgets for user $user")
    }

    // The app-widget service's own binder interface, which is not in the
    // SDK. Hidden-API checks do not apply to app_process, and root passes
    // the service's MODIFY_APPWIDGET_BIND_PERMISSIONS check.
    @SuppressLint("PrivateApi", "DiscouragedPrivateApi")
    private fun grant(pkg: String, user: Int) {
        val binder = Class.forName("android.os.ServiceManager")
            .getMethod("getService", String::class.java)
            .invoke(null, "appwidget") as? IBinder ?: error("no appwidget service")
        val service = Class.forName("com.android.internal.appwidget.IAppWidgetService\$Stub")
            .getMethod("asInterface", IBinder::class.java)
            .invoke(null, binder) ?: error("no appwidget interface")
        val set = service.javaClass.methods.firstOrNull {
            it.name == "setBindAppWidgetPermission" && it.parameterTypes.size == 3
        } ?: error("no setBindAppWidgetPermission")
        set.invoke(service, pkg, user, true)
    }
}
