// SPDX-License-Identifier: GPL-3.0-or-later
package org.antumbra.welcome.ui

import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.graphics.vector.PathBuilder
import androidx.compose.ui.graphics.vector.path
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import org.antumbra.welcome.CircuitWord
import org.antumbra.welcome.CircuitsView
import org.antumbra.welcome.Onion
import org.antumbra.welcome.R
import org.antumbra.welcome.TorHow
import org.antumbra.welcome.TorTexts

/**
 * UI5's Tor page, opened from the status screen's Tor card: an onion,
 * plain while Tor is connected and crossed out otherwise; the Tor card's
 * state line and progress ([TorPart]); how this session connects
 * (directly, or through its bridges: chosen on the Welcome screen, and
 * changed only by a new session); and View circuits, tor's built circuits
 * as the module last told them ([circuits]: its fresh word, or null),
 * shown while [circuitsOpen] (the activity keeps it: while open, the
 * window takes no screenshot, WindowRules). Display only: nothing on this
 * page changes Tor.
 */
@Composable
fun TorScreen(
    ui: StatusUi,
    circuits: CircuitWord?,
    circuitsOpen: Boolean,
    onToggleCircuits: () -> Unit,
    onBack: () -> Unit,
    onEmergencyCall: () -> Unit,
    scrollState: ScrollState = rememberScrollState(),
) {
    val line = TorTexts.line(ui.session.internet, ui.check)
    ScreenScaffold(
        title = stringResource(R.string.tor_page_title),
        titleTag = "tor_title",
        scrollState = scrollState,
        bottomBar = { EmergencyCallButton(onEmergencyCall, Modifier.fillMaxWidth()) },
        onBack = onBack,
    ) {
        val onion = TorTexts.onion(line)
        Box(Modifier.fillMaxWidth().padding(top = 8.dp), contentAlignment = Alignment.Center) {
            Icon(
                if (onion == Onion.PLAIN) OnionPlain else OnionCrossed,
                contentDescription = stringResource(if (onion == Onion.PLAIN) R.string.tor_onion_on else R.string.tor_onion_off),
                tint = if (onion == Onion.PLAIN) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.size(96.dp).testTag("tor_onion"),
            )
        }
        Card(stringResource(R.string.tor_page_state), "tor_state") { TorPart(ui) }
        Card(stringResource(R.string.tor_page_session), "tor_session") {
            val s = ui.session
            ValueLine(
                stringResource(R.string.tor_page_connects),
                when (TorTexts.how(s)) {
                    TorHow.DIRECTLY -> stringResource(R.string.tor_how_directly)
                    TorHow.BRIDGES -> pluralStringResource(R.plurals.tor_how_bridges, s.bridges.size, s.bridges.size)
                    TorHow.NOT_USED -> stringResource(R.string.value_tor_unused)
                },
                tag = "tor_how",
            )
            Text(
                stringResource(R.string.tor_page_change),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        Circuits(TorTexts.circuits(line, circuits), circuits, circuitsOpen, onToggleCircuits)
        Spacer(Modifier.height(16.dp))
        Text(
            stringResource(R.string.tor_page_display_only),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.padding(horizontal = 8.dp),
        )
    }
}

/** View circuits: a button that shows or hides the list (read-only). */
@Composable
private fun Circuits(view: CircuitsView, word: CircuitWord?, open: Boolean, onToggle: () -> Unit) {
    SectionTitle(stringResource(R.string.tor_circuits_title))
    OutlinedButton(
        onClick = onToggle,
        modifier = Modifier.fillMaxWidth().height(56.dp).testTag("tor_circuits_toggle"),
    ) { Text(stringResource(if (open) R.string.tor_circuits_hide else R.string.tor_circuits_view)) }
    if (!open) return
    Spacer(Modifier.height(12.dp))
    RowGroup(Modifier.testTag("tor_circuits")) {
        when (view) {
            CircuitsView.NOT_CONNECTED -> CircuitNote(stringResource(R.string.tor_circuits_not_connected))
            CircuitsView.NO_WORD -> CircuitNote(stringResource(R.string.tor_circuits_no_word))
            CircuitsView.NONE -> CircuitNote(stringResource(R.string.tor_circuits_none))
            CircuitsView.LIST -> word?.circuits.orEmpty().forEachIndexed { i, c ->
                if (i > 0) GroupDivider()
                Column(
                    verticalArrangement = Arrangement.spacedBy(2.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = RowMinHeight)
                        .testTag("tor_circuit")
                        .padding(horizontal = 16.dp, vertical = 12.dp),
                ) {
                    Text(
                        if (c.purpose == "GENERAL") {
                            stringResource(R.string.tor_circuit, c.id)
                        } else {
                            stringResource(R.string.tor_circuit_purpose, c.id, c.purpose)
                        },
                        style = MaterialTheme.typography.bodyLarge,
                        color = MaterialTheme.colorScheme.onSurface,
                    )
                    Text(
                        TorTexts.path(c),
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        }
    }
}

@Composable
private fun CircuitNote(text: String) {
    Text(
        text,
        style = MaterialTheme.typography.bodyLarge,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = Modifier.fillMaxWidth().padding(16.dp).testTag("tor_circuits_note"),
    )
}

/**
 * The onion, Antumbra's own drawing: a bulb with two inner layers and a
 * sprout, in strokes on a 24-unit grid. Icon tints it.
 */
private fun PathBuilder.onionLayers() {
    // The bulb: a point at the top, round below.
    moveTo(12f, 3.5f)
    curveTo(12.8f, 5.6f, 14.2f, 6.8f, 15.8f, 8.1f)
    curveTo(18.2f, 10f, 19.5f, 12f, 19.5f, 14.6f)
    curveTo(19.5f, 18.6f, 16.2f, 21.5f, 12f, 21.5f)
    curveTo(7.8f, 21.5f, 4.5f, 18.6f, 4.5f, 14.6f)
    curveTo(4.5f, 12f, 5.8f, 10f, 8.2f, 8.1f)
    curveTo(9.8f, 6.8f, 11.2f, 5.6f, 12f, 3.5f)
    close()
    // The middle layer.
    moveTo(12f, 8.6f)
    curveTo(14.6f, 10.4f, 16.3f, 12.2f, 16.3f, 14.7f)
    curveTo(16.3f, 17.1f, 14.4f, 18.9f, 12f, 18.9f)
    curveTo(9.6f, 18.9f, 7.7f, 17.1f, 7.7f, 14.7f)
    curveTo(7.7f, 12.2f, 9.4f, 10.4f, 12f, 8.6f)
    close()
    // The core.
    moveTo(12f, 12.4f)
    curveTo(13.2f, 13.1f, 13.8f, 13.8f, 13.8f, 14.8f)
    curveTo(13.8f, 15.8f, 13f, 16.5f, 12f, 16.5f)
    curveTo(11f, 16.5f, 10.2f, 15.8f, 10.2f, 14.8f)
    curveTo(10.2f, 13.8f, 10.8f, 13.1f, 12f, 12.4f)
    close()
    // The sprout.
    moveTo(12f, 3.5f)
    curveTo(12.3f, 2.4f, 13.2f, 1.7f, 14.6f, 1.6f)
}

private fun onion(crossed: Boolean): ImageVector =
    ImageVector.Builder(if (crossed) "onion_crossed" else "onion", 24.dp, 24.dp, 24f, 24f).apply {
        path(
            stroke = SolidColor(Color.Black),
            strokeLineWidth = 1.4f,
            strokeLineCap = StrokeCap.Round,
            strokeLineJoin = StrokeJoin.Round,
        ) { onionLayers() }
        if (crossed) {
            path(stroke = SolidColor(Color.Black), strokeLineWidth = 2f, strokeLineCap = StrokeCap.Round) {
                moveTo(3f, 3f)
                lineTo(21f, 21f)
            }
        }
    }.build()

/** Tor connected. */
val OnionPlain: ImageVector by lazy { onion(crossed = false) }

/** Tor not connected: connecting, cannot connect, no Internet, off or not known. */
val OnionCrossed: ImageVector by lazy { onion(crossed = true) }
