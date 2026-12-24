// SPDX-License-Identifier: GPL-3.0-or-later
package org.antumbra.welcome

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * UI5's Tor page without Compose: the state line it shares with the Tor
 * card, the onion, how the session connects and what View circuits shows.
 */
class TorPageTest {
    private fun check(bootstrap: Int? = null, filter: Boolean = true, module: Boolean = true, error: String? = null) = AddOnCheck(
        "abc",
        AddOnStatus(
            if (filter) FilterStatus(1, 0, true, 10, "v", "ok") else null,
            if (module) ModuleStatus(bootstrap, "Handshaking", true, error, null, null, false) else null,
            null,
        ),
    )

    private fun session(internet: Internet = Internet.WIFI, mode: TorMode = TorMode.DIRECT, bridges: Int = 0) = SessionState(
        started = true, internet = internet, torMode = mode, bridges = List(bridges) { "192.0.2.$it:443 ${"A".repeat(40)}" },
        newMac = true, admin = false, unsafeBrowser = false, persistent = false, sessionId = "x", cell = CellLevel.OFF,
    )

    private val fp = "B".repeat(40)
    private val word = CircuitWord(listOf(Circuit(7, "GENERAL", listOf(Hop(fp, "One"), Hop("C".repeat(40), "Two")))), 1)

    @Test
    fun theStateLineInItsOrder() {
        assertEquals(TorLine.NoInternet, TorTexts.line(Internet.NONE, check(100)))
        assertEquals(TorLine.Waiting, TorTexts.line(Internet.WIFI, null))
        assertEquals(TorLine.NotAnswering, TorTexts.line(Internet.WIFI, check(100, filter = false)))
        assertEquals(TorLine.NoModule, TorTexts.line(Internet.WIFI, check(module = false)))
        assertEquals(TorLine.NoModule, TorTexts.line(Internet.MOBILE, check(null)))
        assertEquals(TorLine.Progress(45, "Handshaking"), TorTexts.line(Internet.WIFI, check(45)))
        assertEquals(TorLine.Progress(100, "Handshaking"), TorTexts.line(Internet.MOBILE, check(100)))
    }

    @Test
    fun theOnionIsPlainOnlyWhenConnected() {
        assertEquals(Onion.PLAIN, TorTexts.onion(TorTexts.line(Internet.WIFI, check(100))))
        // Connected with a complaint: still connected, as the line says (the error shows below it).
        assertEquals(Onion.PLAIN, TorTexts.onion(TorTexts.line(Internet.WIFI, check(100, error = "x"))))
        for (l in listOf(
            TorTexts.line(Internet.WIFI, check(99)),
            TorTexts.line(Internet.WIFI, check(0)),
            TorTexts.line(Internet.NONE, check(100)),
            TorTexts.line(Internet.WIFI, null),
            TorTexts.line(Internet.WIFI, check(100, filter = false)),
            TorTexts.line(Internet.WIFI, check(module = false)),
            TorTexts.line(Internet.WIFI, check(null)),
        )) assertEquals(l.toString(), Onion.CROSSED, TorTexts.onion(l))
    }

    @Test
    fun howTheSessionConnects() {
        assertEquals(TorHow.DIRECTLY, TorTexts.how(session()))
        assertEquals(TorHow.DIRECTLY, TorTexts.how(session(Internet.MOBILE)))
        assertEquals(TorHow.BRIDGES, TorTexts.how(session(mode = TorMode.BRIDGES, bridges = 2)))
        assertEquals(TorHow.NOT_USED, TorTexts.how(session(Internet.NONE, TorMode.OFFLINE)))
        assertEquals(TorHow.NOT_USED, TorTexts.how(session(Internet.NONE, TorMode.BRIDGES, 1)))
        // Its strings: "Directly", "Through N bridge(s)", and how to change it.
        assertEquals("Directly", StringsXml.of("tor_how_directly"))
        assertTrue(StringsXml.of("tor_page_change").contains("start a new one"))
    }

    @Test
    fun whatViewCircuitsShows() {
        val connected = TorTexts.line(Internet.WIFI, check(100))
        assertEquals(CircuitsView.LIST, TorTexts.circuits(connected, word))
        assertEquals(CircuitsView.NONE, TorTexts.circuits(connected, CircuitWord(emptyList(), 1)))
        assertEquals(CircuitsView.NO_WORD, TorTexts.circuits(connected, null))
        assertEquals(CircuitsView.NOT_CONNECTED, TorTexts.circuits(TorTexts.line(Internet.WIFI, check(50)), word))
        assertEquals(CircuitsView.NOT_CONNECTED, TorTexts.circuits(TorTexts.line(Internet.NONE, null), null))
        assertEquals("One (BBBBBBBB) → Two (CCCCCCCC)", TorTexts.path(word.circuits.single()))
    }

    /** The page only shows: it calls nothing that could change Tor, the module or the session. */
    @Test
    fun thePageChangesNothing() {
        val code = SourceScan.withoutComments(java.io.File("src/main/java/org/antumbra/welcome/ui/TorScreen.kt").readText()) +
            SourceScan.code("TorTexts.kt")
        listOf("Session.", "StatusPage", "torctl", "content call", "Intent", "startActivity", "Policies", "CircuitWatch.take")
            .forEach { assertTrue(it, !code.contains(it)) }
    }
}
