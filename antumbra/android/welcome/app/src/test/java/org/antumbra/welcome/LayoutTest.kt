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
                "<appicon container=\"hotseat\" rank=\"0\" x=\"0\" y=\"0\" packageName=\"com.android.dialer\" " +
                    "className=\"com.android.dialer.main.impl.MainActivity\" />",
            ),
        )
        assertTrue(xml.contains("rank=\"1\" x=\"1\" y=\"0\" packageName=\"com.android.messaging\""))
        // The dock is named, not numbered: AutoInstallsLayout reads -101 or
        // a missing container as the home screen (run 82).
        assertEquals(2, Regex("container=\"hotseat\"").findAll(xml).count())
        assertFalse(xml.contains("-101"))
        assertFalse(xml.contains("screen="))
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

    @Test
    fun theTorWidgetTakesTheTopRowOfTheFirstScreen() {
        val xml = LayoutProvider.layoutXml(
            listOf("com.android.dialer" to "com.android.dialer.main.impl.MainActivity"),
            "org.antumbra.welcome" to "org.antumbra.welcome.TorWidget",
            columns = 4,
        )
        assertTrue(
            xml.contains(
                "<appwidget container=\"desktop\" screen=\"0\" x=\"0\" y=\"0\" spanX=\"4\" spanY=\"1\" " +
                    "packageName=\"org.antumbra.welcome\" className=\"org.antumbra.welcome.TorWidget\" />",
            ),
        )
        assertEquals(1, Regex("<appwidget ").findAll(xml).count())
        assertEquals(1, Regex("<appicon ").findAll(xml).count())
        // Still none of the built-in parser's tags, and no other widget.
        for (tag in listOf("<resolve", "<favorite", "<folder", "<searchwidget", "<autoinstall")) {
            assertFalse(tag, xml.contains(tag))
        }
        // A grid the launcher misreports stays inside the screen.
        assertTrue(LayoutProvider.layoutXml(emptyList(), "a" to "b", columns = 40).contains("spanX=\"12\""))
    }
}
