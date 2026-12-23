// SPDX-License-Identifier: GPL-3.0-or-later
package org.antumbra.welcome

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageManager
import android.database.Cursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import java.io.FileNotFoundException
import kotlin.concurrent.thread

/**
 * content://org.antumbra.welcome.launcher/launcher_layout: Antumbra's
 * first home screen for Lawnchair (UI4).
 *
 * Lawnchair, like the Launcher3 it comes from, reads this once, when it
 * makes its home screen for the first time, if Settings.Secure
 * launcher3.layout.provider names [AUTHORITY]. It adds query parameters
 * (version, gridWidth, gridHeight, hotseatSize); the layout is the same for
 * every grid. Exported with no permission because the launcher is another
 * app; it holds no state and nothing about the owner, only which of the
 * phone's own apps open the dialer, messages, contacts and the camera.
 * Read-only: no query, insert, update or delete.
 *
 * Launcher3 parses an outside layout with AutoInstallsLayout, which knows
 * `appicon` (a package and an activity) but not the `resolve`/`favorite`
 * tags of its built-in layouts: run 80's layout of those added nothing,
 * and Lawnchair fell back to its own first screen, YouTube included. So
 * the layout is made when it is read, from the apps that answer each
 * job's intent here, and names their launcher activities.
 */
class LayoutProvider : ContentProvider() {

    override fun onCreate(): Boolean = true

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (uri.authority != AUTHORITY || uri.path != "/$PATH") throw FileNotFoundException("Unknown URI: $uri")
        if (mode != "r") throw FileNotFoundException("Read-only: $uri")
        val ctx = requireNotNull(context)
        val widget = TorWidget::class.java.name.let { ctx.packageName to it }
        val columns = uri.getQueryParameter("gridWidth")?.toIntOrNull()?.takeIf { it in 2..12 } ?: DEFAULT_COLUMNS
        val bytes = layoutXml(dockApps(ctx.packageManager), widget, columns).toByteArray(Charsets.UTF_8)
        val (read, write) = ParcelFileDescriptor.createPipe()
        thread(name = "antumbra-layout") {
            ParcelFileDescriptor.AutoCloseOutputStream(write).use { it.write(bytes) }
        }
        return read
    }

    override fun getType(uri: Uri): String = "text/xml"

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor? = null

    override fun insert(uri: Uri, values: ContentValues?): Uri? = throw UnsupportedOperationException("read-only")

    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?): Int =
        throw UnsupportedOperationException("read-only")

    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int =
        throw UnsupportedOperationException("read-only")

    companion object {
        const val AUTHORITY = "org.antumbra.welcome.launcher"
        const val PATH = "launcher_layout"

        /** Antumbra's grid (ui/lawnchair-prefs.sh), when the launcher does not say. */
        const val DEFAULT_COLUMNS = 5

        /** The Settings.Secure key Lawnchair reads the authority from. */
        const val SETTING = "launcher3.layout.provider"

        /** The dock's jobs, in order: phone, messages, contacts, camera. */
        private fun dockIntents(): List<Intent> = listOf(
            Intent(Intent.ACTION_DIAL),
            Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_APP_MESSAGING),
            Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_APP_CONTACTS),
            Intent(MediaStore.INTENT_ACTION_STILL_IMAGE_CAMERA),
        )

        /**
         * (package, launcher activity) of the app that answers each job,
         * in the dock's order; a job no single app answers (none, or the
         * chooser) is left out, and so is an app already in the dock.
         */
        fun dockApps(pm: PackageManager): List<Pair<String, String>> {
            val out = mutableListOf<Pair<String, String>>()
            for (intent in dockIntents()) {
                val pkg = pm.resolveActivity(intent, PackageManager.MATCH_DEFAULT_ONLY)?.activityInfo?.packageName
                if (pkg == null || pkg == "android" || out.any { it.first == pkg }) continue
                val cls = pm.getLaunchIntentForPackage(pkg)?.component?.className ?: continue
                out += pkg to cls
            }
            return out
        }

        /**
         * The layout: the given apps in the dock, nothing on the home
         * screen. An outside layout names the dock container="hotseat" with
         * rank for the position (AutoInstallsLayout.parseContainerAndScreen);
         * the number -101 is read as the home screen, which in run 82 left
         * the dock empty.
         * With [widget] (package, provider class), UI5's Tor widget across
         * the top row of the first home screen, where At a Glance was
         * (Lawnchair's is off, ui/lawnchair-prefs.sh): an `appwidget` the
         * launcher binds only if it may (the module grants Lawnchair that,
         * as root, through [BindGrant]); without the grant the launcher
         * shows a set-up card there and the dock still comes.
         * No Google folder, no other widget, no web search.
         */
        fun layoutXml(
            apps: List<Pair<String, String>>,
            widget: Pair<String, String>? = null,
            columns: Int = DEFAULT_COLUMNS,
        ): String = buildString {
            append("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n")
            append("<!-- Antumbra's first home screen (UI4, UI5): the dock and the Tor widget. -->\n")
            append("<workspace>\n")
            if (widget != null) {
                append("    <appwidget container=\"desktop\" screen=\"0\" x=\"0\" y=\"0\" ")
                append("spanX=\"${columns.coerceIn(2, 12)}\" spanY=\"1\" ")
                append("packageName=\"${xml(widget.first)}\" className=\"${xml(widget.second)}\" />\n")
            }
            apps.forEachIndexed { i, (pkg, cls) ->
                append("    <appicon container=\"hotseat\" rank=\"$i\" x=\"$i\" y=\"0\" ")
                append("packageName=\"${xml(pkg)}\" className=\"${xml(cls)}\" />\n")
            }
            append("</workspace>\n")
        }

        private fun xml(s: String): String =
            s.replace("&", "&amp;").replace("\"", "&quot;").replace("<", "&lt;").replace(">", "&gt;")
    }
}
