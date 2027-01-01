// SPDX-License-Identifier: GPL-3.0-or-later
package org.antumbra.welcome

import org.antumbra.welcome.TorWidget.State
import org.junit.Assert.assertEquals
import org.junit.Test

/** UI5: what the Tor widget says, from the status page (display only). */
class TorWidgetTest {
    private fun module(bootstrap: Int? = null, network: Boolean? = null, error: String? = null) = AddOnStatus(
        null,
        ModuleStatus(bootstrap, null, network, error, null, null, false),
        null,
    )

    @Test
    fun connectedOnlyAtAHundred() {
        assertEquals(TorWidget.Look(State.CONNECTED), TorWidget.look(module(100, true)))
        assertEquals(TorWidget.Look(State.CONNECTING, 45), TorWidget.look(module(45, true)))
        assertEquals(TorWidget.Look(State.CONNECTING, 0), TorWidget.look(module(0, null)))
    }

    @Test
    fun torsComplaintComesFirst() {
        assertEquals(State.PROBLEM, TorWidget.look(module(100, true, "bridges need lyrebird")).state)
    }

    @Test
    fun noInternetSessionIsOff() {
        assertEquals(State.OFF, TorWidget.look(module(null, false)).state)
        assertEquals(State.OFF, TorWidget.look(module(100, false)).state)
    }

    @Test
    fun nothingKnownIsUnknownNeverConnected() {
        assertEquals(State.UNKNOWN, TorWidget.look(AddOnStatus.UNKNOWN).state)
        assertEquals(State.UNKNOWN, TorWidget.look(module()).state)
        assertEquals(State.UNKNOWN, TorWidget.look(StatusPage.parse("not json")).state)
    }
}
