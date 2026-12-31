// SPDX-License-Identifier: GPL-3.0-or-later
package org.antumbra.welcome

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** WEL13: satellite is a read-only line; no source changes satellite settings. */
class SatelliteTest {
    @Test
    fun readFromThePublicFeatureOnly() {
        assertTrue(SourceScan.code("StatusActivity.kt").contains("hasSystemFeature(\"android.hardware.telephony.satellite\")"))
    }

    @Test
    fun noSwitchAndNoSatelliteApi() {
        val forbidden = listOf("SatelliteManager", "requestSatelliteEnabled", "satellite_mode", "requestEnabled")
        for (f in SourceScan.sources()) {
            val code = SourceScan.withoutComments(f.readText())
            for (w in forbidden) assertFalse("${f.name} uses $w", code.contains(w))
        }
        val screen = SourceScan.code("ui/StatusScreen.kt")
        val card = screen.substringAfter("R.string.card_satellite").substringBefore("tag = \"card_satellite\"")
        assertFalse("the satellite card has a switch", card.contains("Switch") || card.contains("onClick"))
    }
}
