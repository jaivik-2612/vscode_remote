// SPDX-License-Identifier: GPL-3.0-or-later
package org.antumbra.welcome

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * UI1, the look: Material You's dynamic colour with the seed's fallback,
 * edge to edge with nothing under a system bar, and the emergency parts
 * kept where they were (pinned "Emergency call", the card first).
 */
class LookTest {
    private val theme = SourceScan.code("ui/Theme.kt")
    private val parts = SourceScan.code("ui/Components.kt")
    private val welcome = SourceScan.code("ui/WelcomeScreen.kt")
    private val status = SourceScan.code("ui/StatusScreen.kt")

    @Test
    fun dynamicColourFollowsTheSystemWithTheSeedsFallback() {
        assertTrue(theme.contains("isSystemInDarkTheme()"))
        assertTrue(theme.contains("if (dark) dynamicDarkColorScheme(context) else dynamicLightColorScheme(context)"))
        assertTrue(theme.contains(".getOrElse { if (dark) AntumbraDark else AntumbraLight }"))
        assertTrue(theme.contains("const val SEED: Long = 0xFF4D2C9E"))
        // In the app alone: no font bundled, nothing written to settings.
        for (code in listOf(theme, parts, welcome, status)) {
            assertFalse(code.contains("FontFamily(Font("))
            assertFalse(code.contains("Settings.Secure.put"))
            assertFalse(code.contains("Settings.System.put"))
            assertFalse(code.contains("Settings.Global.put"))
        }
    }

    @Test
    fun thePageScrollsBetweenTheBars() {
        // The bars' insets are taken before the scroll, so no row of the
        // page is ever laid out under the status or the navigation bar.
        val i = parts.indexOf(".padding(inner)")
        assertTrue(i > 0)
        assertTrue(parts.indexOf(".consumeWindowInsets(inner)") > i)
        assertTrue(parts.indexOf(".verticalScroll(scrollState)") > i)
        assertTrue(parts.contains("contentWindowInsets = WindowInsets.safeDrawing"))
        assertTrue(parts.contains(".navigationBarsPadding()"))
        assertTrue(parts.contains(".imePadding()"))
        // UI3: OxygenOS's large title, which shrinks to one line as the page scrolls.
        assertTrue(parts.contains("LargeTopAppBar("))
        assertTrue(parts.contains("TopAppBarDefaults.exitUntilCollapsedScrollBehavior()"))
        for (code in listOf(welcome, status)) {
            assertTrue(code.contains("ScreenScaffold("))
            assertFalse(code.contains("statusBarsPadding"))
            assertFalse(code.contains("verticalScroll"))
        }
    }

    @Test
    fun emergencyPartsKeepTheirPlace() {
        // "Emergency call" stays pinned on both screens, above Start and above Power off now.
        val wa = welcome.substring(welcome.indexOf("private fun WelcomeActions("))
        assertTrue(wa.indexOf("EmergencyCallButton(") in 0 until wa.indexOf("testTag(\"start_button\")"))
        val sb = status.substring(status.indexOf("bottomBar = {"))
        assertTrue(sb.indexOf("EmergencyCallButton(") in 0 until sb.indexOf("PowerOff(ui, onPowerOff)"))
        // The emergency card comes before the first choice, and on the status screen before Tor.
        assertTrue(welcome.indexOf("EmergencyCard(") in 0 until welcome.indexOf("R.string.section_internet"))
        assertTrue(status.indexOf("EmergencyCard(") in 0 until status.indexOf("R.string.card_tor"))
    }

    @Test
    fun oxygenStylePagesInTheSchemesColours() {
        // UI3 (D14 changed to B): cards on a page a tone apart, both from the scheme in use.
        assertTrue(theme.contains("fun pageColor("))
        assertTrue(theme.contains("fun cardColor("))
        assertTrue(parts.contains("containerColor = page,"))
        for (code in listOf(parts, welcome, status, SourceScan.code("ui/EmergencyCard.kt"))) {
            assertFalse(code.contains("color = MaterialTheme.colorScheme.surfaceContainer,"))
        }
        assertTrue(parts.contains("colors = oxygenSwitchColors()"))
    }
}
