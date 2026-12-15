// SPDX-License-Identifier: GPL-3.0-or-later
package org.antumbra.welcome

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import java.io.FileNotFoundException
import kotlin.concurrent.thread

/**
 * content://org.antumbra.welcome.launcher/launcher_layout: Antumbra's
 * first home screen for Lawnchair (UI4), the file res/raw/launcher_layout.
 *
 * Lawnchair, like the Launcher3 it comes from, reads this once, when it
 * makes its home screen for the first time, if Settings.Secure
 * launcher3.layout.provider names [AUTHORITY]. It adds query parameters
 * (version, gridWidth, gridHeight, hotseatSize); the layout is the same for
 * every grid. Exported with no permission because the launcher is another
 * app; the file holds no state and nothing about the phone or its owner.
 * Read-only: no query, insert, update or delete.
 */
class LayoutProvider : ContentProvider() {

    override fun onCreate(): Boolean = true

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (uri.authority != AUTHORITY || uri.path != "/$PATH") throw FileNotFoundException("Unknown URI: $uri")
        if (mode != "r") throw FileNotFoundException("Read-only: $uri")
        val bytes = requireNotNull(context).resources.openRawResource(R.raw.launcher_layout).use { it.readBytes() }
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

        /** The Settings.Secure key Lawnchair reads the authority from. */
        const val SETTING = "launcher3.layout.provider"
    }
}
