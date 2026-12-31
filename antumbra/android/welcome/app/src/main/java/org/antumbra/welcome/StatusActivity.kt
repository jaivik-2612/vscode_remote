// SPDX-License-Identifier: GPL-3.0-or-later
package org.antumbra.welcome

import android.app.StatusBarManager
import android.content.ComponentName
import android.content.Intent
import android.graphics.drawable.Icon
import android.os.Bundle
import android.os.SystemClock
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.BackHandler
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.testTagsAsResourceId
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.antumbra.welcome.ui.AntumbraTheme
import org.antumbra.welcome.ui.PositionActions
import org.antumbra.welcome.ui.StatusScreen
import org.antumbra.welcome.ui.StatusUi
import org.antumbra.welcome.ui.TorScreen

/**
 * Screen 2, after Start. Also the "Antumbra" entry in the launcher. Its
 * Tor card opens the Tor page (UI5) in the same activity; back (the bar's
 * arrow or the system's) returns to the status screen.
 */
class StatusActivity : ComponentActivity() {
    private var check by mutableStateOf<AddOnCheck?>(null)
    private var phone by mutableStateOf(PhoneStatus())
    private var emergency by mutableStateOf(EmergencyUi())
    private var message by mutableStateOf<String?>(null)
    private var messageIsError by mutableStateOf(false)

    /** The module's fresh word on tor's circuits (UI5), for the Tor page; in memory only. */
    private var circuits by mutableStateOf<CircuitWord?>(null)

    /** The Tor page is on screen (UI5), and its View circuits is open: kept here for the window's flags. */
    private var torPage by mutableStateOf(false)
    private var circuitsOpen by mutableStateOf(false)

    @OptIn(ExperimentalComposeUiApi::class)
    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        setContent {
            val session by Session.state.collectAsState()
            AntumbraTheme {
                Surface(color = MaterialTheme.colorScheme.surface, modifier = Modifier.fillMaxSize()) {
                    // The Tor card is shown only in a started session.
                    val showTor = torPage && session.started
                    BackHandler(enabled = showTor) { closeTor() }
                    val ui = StatusUi(
                        session = session,
                        check = check,
                        policyFailures = WelcomeModel.policyFailures,
                        wifiNotOn = WelcomeModel.wifiNotOn,
                        canPowerOff = QuickPowerOff.canPowerOff(this@StatusActivity),
                        message = message,
                        messageIsError = messageIsError,
                        phone = phone,
                        emergency = emergency,
                        position = Position.ui,
                        // WEL9: a count only; which apps stays in the session.
                        locationApps = if (session.started) Session.locationApps().size else 0,
                        // WEL13: public, no permission; the feature's name as a string,
                        // since PackageManager's constant needs API 35.
                        satellite = packageManager.hasSystemFeature("android.hardware.telephony.satellite"),
                    )
                    Box(Modifier.semantics { testTagsAsResourceId = true }) {
                        if (showTor) {
                            TorScreen(
                                ui = ui,
                                circuits = circuits,
                                circuitsOpen = circuitsOpen,
                                onToggleCircuits = { circuitsOpen = !circuitsOpen },
                                onBack = ::closeTor,
                                onEmergencyCall = ::emergencyCall,
                            )
                        } else {
                            StatusScreen(
                                ui = ui,
                                onOpenWelcome = ::openWelcome,
                                onWifiSettings = { startActivity(Intent(Settings.ACTION_WIFI_SETTINGS)) },
                                onAddTile = ::addTile,
                                onPowerOff = {
                                    message = QuickPowerOff.trigger(this@StatusActivity).ifEmpty { null }
                                    messageIsError = true
                                },
                                onEmergencyCall = ::emergencyCall,
                                position = PositionActions(
                                    onShow = { Position.press(this@StatusActivity) },
                                    onStop = { Position.stop(this@StatusActivity) },
                                    onHide = { Position.hide(this@StatusActivity) },
                                ),
                                // The emergency card leaves the screen with the
                                // status screen: a search for a position ends, as
                                // when the activity stops (WEL10).
                                onOpenTor = {
                                    Position.leave(this@StatusActivity)
                                    torPage = true
                                },
                            )
                        }
                    }
                }
            }
        }
        // Poll the status page, the SIM, the cell radio and the emergency
        // card every two seconds while the screen is visible. The card's
        // VoLTE line only in a Phone-mode session.
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                while (true) {
                    check = withContext(Dispatchers.IO) { AddOnCheck.run() }
                    // UI5: the Tor page shows the module's word only while it is fresh.
                    circuits = CircuitWatch.fresh(SystemClock.elapsedRealtime())
                    val p = withContext(Dispatchers.IO) { CellWatch.status(this@StatusActivity) }
                    phone = p
                    val s = Session.current()
                    val phoneMode = s.started && PhoneTexts.phoneMode(s.cell, p.carried)
                    emergency = withContext(Dispatchers.IO) { EmergencyWatch.read(this@StatusActivity, p, phoneMode) }
                    // WEL9: a change of the default phone or SMS app brings a pass.
                    withContext(Dispatchers.IO) { AppWatch.rolesLook(this@StatusActivity) }
                    delay(2000)
                }
            }
        }
        // No screenshots and no recents thumbnail while a position (WEL10)
        // or tor's circuits (UI5) are on screen; the screen stays on while a
        // position is looked for (WindowRules).
        lifecycleScope.launch {
            snapshotFlow { WindowRules.flags(Position.ui.state, torCircuits = torPage && circuitsOpen) }
                .collect { window.setFlags(it, WindowRules.MASK) }
        }
    }

    /** The screen left: a search ends, Location goes off when safe (not for a rotation). */
    override fun onStop() {
        super.onStop()
        if (!isChangingConfigurations) Position.leave(this)
    }

    /** Back from the Tor page: View circuits closes with it. */
    private fun closeTor() {
        circuitsOpen = false
        torPage = false
    }

    private fun openWelcome() {
        // Re-enables Welcome as home if this app is the device owner.
        runCatching { Home.claim(this) }
        Home.showWelcome(this)
        finish()
    }

    private fun emergencyCall() {
        if (!EmergencyCall.open(this)) {
            message = getString(R.string.emergency_call_unavailable)
            messageIsError = true
        }
    }

    private fun addTile() {
        val statusBar = getSystemService(StatusBarManager::class.java)
        statusBar.requestAddTileService(
            ComponentName(this, QuickPowerOffTileService::class.java),
            getString(R.string.tile_label),
            Icon.createWithResource(this, R.drawable.ic_power),
            mainExecutor,
        ) { result ->
            messageIsError = false
            message = getString(
                when (result) {
                    StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ADDED,
                    StatusBarManager.TILE_ADD_REQUEST_RESULT_TILE_ALREADY_ADDED,
                    -> R.string.tile_added
                    else -> R.string.tile_not_added
                },
            )
        }
    }
}
