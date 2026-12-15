// SPDX-License-Identifier: GPL-3.0-or-later
package org.antumbra.welcome

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * UI4, Antumbra's first Lawnchair home screen: `appicon` entries in the
 * dock (the tags Launcher3's AutoInstallsLayout knows for an outside
 * layout), nothing else.
 */
class LayoutTest {
    @Test
    fun theDockHoldsTheGivenAppsInOrder() {
        val xml = LayoutProvider.layoutXml(
            listOf(
                "com.android.dialer" to "com.android.dialer.main.impl.MainActivity",
                "com.android.messaging" to "com.android.messaging.ui.conversationlist.ConversationListActivity",
            ),
        )
        assertTrue(xml.contains("<workspace>"))
        assertTrue(xml.trimEnd().endsWith("</workspace>"))
        assertTrue(
            xml.contains(
                "<appicon container=\"-101\" screen=\"0\" x=\"0\" y=\"0\" packageName=\"com.android.dialer\" " +
                    "className=\"com.android.dialer.main.impl.MainActivity\" />",
            ),
        )
        assertTrue(xml.contains("screen=\"1\" x=\"1\" y=\"0\" packageName=\"com.android.messaging\""))
        assertEquals(2, Regex("<appicon ").findAll(xml).count())
        // Not the built-in parser's tags (AutoInstallsLayout skips them), and
        // nothing but the dock.
        for (tag in listOf("<resolve", "<favorite", "<folder", "<appwidget", "<searchwidget", "<autoinstall")) {
            assertFalse(tag, xml.contains(tag))
        }
    }

    @Test
    fun namesAreEscaped() {
        val xml = LayoutProvider.layoutXml(listOf("a\"b" to "c<d>&"))
        assertTrue(xml.contains("packageName=\"a&quot;b\" className=\"c&lt;d&gt;&amp;\""))
    }

    @Test
    fun noAppsIsAnEmptyWorkspace() {
        val xml = LayoutProvider.layoutXml(emptyList())
        assertFalse(xml.contains("<appicon"))
        assertTrue(xml.contains("<workspace>\n</workspace>"))
    }
}
