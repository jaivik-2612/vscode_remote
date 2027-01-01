// SPDX-License-Identifier: GPL-3.0-or-later
package org.antumbra.welcome

/** What the Tor card's state line says (the status screen and the Tor page, UI5). */
sealed interface TorLine {
    /** A session without Internet: Tor does not connect. */
    data object NoInternet : TorLine

    /** No check yet. */
    data object Waiting : TorLine

    /** The status page did not answer as the DNS filter. */
    data object NotAnswering : TorLine

    /** The module has not reported Tor's progress. */
    data object NoModule : TorLine

    /** Tor's bootstrap progress (100: connected) and, while it connects, tor's summary. */
    data class Progress(val percent: Int, val summary: String?) : TorLine
}

/** The Tor page's onion: plain only while Tor is connected, crossed out otherwise. */
enum class Onion { PLAIN, CROSSED }

/** How this session connects to Tor, as Welcome's session knows it. */
enum class TorHow { DIRECTLY, BRIDGES, NOT_USED }

/** What View circuits shows. */
enum class CircuitsView {
    /** Tor is not connected (yet): circuits appear once it is. */
    NOT_CONNECTED,

    /** Connected, but no fresh word from the module. */
    NO_WORD,

    /** The module's fresh word holds no built circuit. */
    NONE,

    /** The module's fresh word's circuits. */
    LIST,
}

/**
 * The Tor card's and the Tor page's choices, apart from Compose so that
 * they can be unit-tested. Display only: nothing here changes Tor.
 */
object TorTexts {
    /** The state line, in this order: no Internet, no check yet, no filter, no module report, progress. */
    fun line(internet: Internet, check: AddOnCheck?): TorLine {
        val module = check?.status?.module
        val progress = module?.torBootstrap
        return when {
            internet == Internet.NONE -> TorLine.NoInternet
            check == null -> TorLine.Waiting
            !check.status.filterAnswered -> TorLine.NotAnswering
            module == null || progress == null -> TorLine.NoModule
            else -> TorLine.Progress(progress, module.torSummary)
        }
    }

    /** Connected exactly when the state line says so (bootstrap 100). */
    fun connected(line: TorLine): Boolean = line is TorLine.Progress && line.percent >= 100

    fun onion(line: TorLine): Onion = if (connected(line)) Onion.PLAIN else Onion.CROSSED

    /** Directly, through the session's bridges, or not at all (no Internet). */
    fun how(s: SessionState): TorHow = when {
        s.internet == Internet.NONE || s.torMode == TorMode.OFFLINE -> TorHow.NOT_USED
        s.torMode == TorMode.BRIDGES -> TorHow.BRIDGES
        else -> TorHow.DIRECTLY
    }

    /** [word] the module's fresh word (null: none, or too old). */
    fun circuits(line: TorLine, word: CircuitWord?): CircuitsView = when {
        !connected(line) -> CircuitsView.NOT_CONNECTED
        word == null -> CircuitsView.NO_WORD
        word.circuits.isEmpty() -> CircuitsView.NONE
        else -> CircuitsView.LIST
    }

    /** "Guard (AAAAAAAA) → Middle (BBBBBBBB) → Exit (CCCCCCCC)". */
    fun path(c: Circuit): String = c.hops.joinToString(" → ") { "${it.nickname} (${it.shortFingerprint})" }
}
