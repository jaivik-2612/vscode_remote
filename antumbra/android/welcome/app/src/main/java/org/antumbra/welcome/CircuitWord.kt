// SPDX-License-Identifier: GPL-3.0-or-later
package org.antumbra.welcome

/** One relay of a circuit: its fingerprint (40 upper-case hex digits) and nickname. */
data class Hop(val fingerprint: String, val nickname: String) {
    /** The first 8 hex digits, enough to tell two relays of the same nickname apart on screen. */
    val shortFingerprint: String get() = fingerprint.take(8)
}

/** A circuit tor has built: its ID, its purpose (tor's word) and its relays, guard first. */
data class Circuit(val id: Long, val purpose: String, val hops: List<Hop>)

/**
 * The module's word on tor's circuits (UI5, method "module_circuits"), for
 * the Tor page's View circuits. Welcome cannot ask tor itself: the control
 * socket belongs to tor's uid. So the module, as root, reads
 * `GETINFO circuit-status` while tor is connected and gives Welcome the
 * built circuits, at most [MAX_CIRCUITS], reduced to IDs, purposes,
 * fingerprints and nicknames:
 *
 *   content call --user 0 --uri content://org.antumbra.welcome.state \
 *     --method module_circuits --extra v:i:1 --extra at:l:AT --extra list:s:LIST
 *
 * LIST is the number of circuits, then ";" and one circuit after the
 * other, separated by ";": "ID PURPOSE FP~Nick,FP~Nick,...", for example
 * "1;12 GENERAL AAAA...~Guard,BBBB...~Middle,CCCC...~Exit"; "0" for none
 * ('content' cannot pass an empty value). AT is the module's reading time,
 * whole seconds since boot (/proc/uptime, Welcome's elapsedRealtime, both
 * CLOCK_BOOTTIME; truncated and taken before the reading, so a word only
 * ever looks older than it is). The module repeats an unchanged list every
 * 2 minutes, so a word older than [FRESH_MS] means it stopped telling.
 *
 * Only root may give it ([receive], [ModuleCalls]). Welcome keeps it in
 * memory ([CircuitWatch]) and shows it on the Tor page only: it is never
 * logged, written, or handed to another app (which relays this phone uses
 * would help anyone who watches the network).
 */
data class CircuitWord(val circuits: List<Circuit>, val atS: Long) {
    /** True if the module read it at most [FRESH_MS] before [now] (elapsedRealtime), and not after. */
    fun fresh(now: Long): Boolean = now - atS * 1000 in 0..FRESH_MS

    companion object {
        /** The provider's method (StateProvider.call). */
        const val METHOD = "module_circuits"
        const val VERSION = 1

        /** The extras of a word, every one of them, and nothing else. */
        val KEYS = setOf("v", "at", "list")

        /** How long a word counts: the module repeats it every 2 minutes. */
        const val FRESH_MS = 180_000L

        const val MAX_CIRCUITS = 8

        /** tor's circuits have 1 (directory) to 4 (onion services) hops; a little room above. */
        const val MAX_HOPS = 6

        /** The longest list the module sends. */
        const val MAX_LENGTH = 2000

        /** tor's circuit purposes (control-spec, CIRC event), every one the module passes on. */
        val PURPOSES = setOf(
            "GENERAL", "HS_CLIENT_HSDIR", "HS_CLIENT_INTRO", "HS_CLIENT_REND", "HS_SERVICE_HSDIR",
            "HS_SERVICE_INTRO", "HS_SERVICE_REND", "TESTING", "CONTROLLER", "MEASURE_TIMEOUT",
            "HS_VANGUARDS", "PATH_BIAS_TESTING", "CIRCUIT_PADDING", "CONFLUX_LINKED", "CONFLUX_UNLINKED",
        )

        private val ID = Regex("[0-9]{1,10}")
        private val COUNT = Regex("[0-9]")
        private val HOP = Regex("([0-9A-F]{40})~([A-Za-z0-9]{1,19})")
        private val ALLOWED = Regex("[A-Za-z0-9 ~,;_]+")

        /**
         * The word in [values] (the call's extras), or null unless they are
         * exactly [KEYS]: v the Int 1, at a Long of 0 or more, list a
         * String that [parseList] takes.
         */
        fun parse(values: Map<String, Any?>): CircuitWord? {
            if (values.keys != KEYS) return null
            if (values["v"] != VERSION) return null
            val at = values["at"] as? Long ?: return null
            if (at < 0) return null
            val list = values["list"] as? String ?: return null
            return CircuitWord(parseList(list) ?: return null, at)
        }

        /**
         * The circuits in [text], or null if any part of it is not as the
         * module writes it: at most [MAX_LENGTH] characters of
         * [A-Za-z0-9 ~,;_]; the count (0 to [MAX_CIRCUITS]) and exactly
         * that many circuits; each an ID of 1 to 10 digits (no two the
         * same), a purpose of [PURPOSES] and 1 to [MAX_HOPS] hops, each a
         * fingerprint of 40 upper-case hex digits, "~" and a nickname of 1
         * to 19 letters and digits. One bad part refuses the whole word.
         */
        fun parseList(text: String): List<Circuit>? {
            if (text.length > MAX_LENGTH || !ALLOWED.matches(text)) return null
            val parts = text.split(';')
            if (!COUNT.matches(parts[0])) return null
            val n = parts[0].toInt()
            if (n > MAX_CIRCUITS || parts.size != n + 1) return null
            val out = ArrayList<Circuit>(n)
            for (part in parts.drop(1)) {
                val fields = part.split(' ')
                if (fields.size != 3) return null
                val (id, purpose, path) = fields
                if (!ID.matches(id) || purpose !in PURPOSES) return null
                val hopTexts = path.split(',')
                if (hopTexts.size > MAX_HOPS) return null
                val hops = hopTexts.map { h ->
                    val m = HOP.matchEntire(h) ?: return null
                    Hop(m.groupValues[1], m.groupValues[2])
                }
                out += Circuit(id.toLong(), purpose, hops)
            }
            if (out.map { it.id }.toSet().size != out.size) return null
            return out
        }

        /**
         * The provider's whole call for this method, apart from Android
         * classes, like [ModuleWord.receive]: any caller but root is
         * refused before anything is looked at; from root the word, or
         * null for a malformed one (which clears the word held: the Tor
         * page then says the module has not sent circuits), goes to [take].
         */
        fun receive(uid: Int, method: String, arg: String?, values: () -> Map<String, Any?>, take: (CircuitWord?) -> Unit) {
            if (!ModuleWord.isAllowedWriter(uid)) throw SecurityException("uid $uid may not call $method")
            require(method == METHOD) { "Unknown method: $method" }
            require(arg == null) { "No argument expected" }
            val word = parse(values())
            take(word)
            requireNotNull(word) { "Malformed word" }
        }
    }
}

/**
 * The module's last word on the circuits, in memory only, for the life of
 * the process: nothing of it is written to a file, the log or a property,
 * or handed to another app. Read by the Tor page while it is visible.
 */
object CircuitWatch {
    @Volatile
    private var word: CircuitWord? = null

    /** The module's word (StateProvider.call, from root only); null for a malformed one, which clears it. */
    fun take(circuitWord: CircuitWord?) {
        word = circuitWord
    }

    /** The last word if it is fresh at [now] (elapsedRealtime), else null. */
    fun fresh(now: Long): CircuitWord? = word?.takeIf { it.fresh(now) }
}
