// SPDX-License-Identifier: GPL-3.0-or-later
package org.antumbra.welcome

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * UI5 without Android: the module's word on tor's circuits
 * (module_circuits): who may give it, which words Welcome takes, how long
 * one counts, and that it stays in memory.
 */
class CircuitWordTest {
    private val a = "A".repeat(40)
    private val b = "0123456789ABCDEF0123456789ABCDEF01234567"
    private val c = "C".repeat(39) + "9"
    private val good = "2;12 GENERAL $a~Guard1,$b~middle,$c~Exit;13 HS_CLIENT_REND $a~Guard1,$b~middle,$c~Rend"

    private fun values(list: Any? = good, at: Any? = 100L, v: Any? = 1): Map<String, Any?> =
        mapOf("v" to v, "at" to at, "list" to list)

    @Test
    fun aGoodWordIsTaken() {
        val w = CircuitWord.parse(values())!!
        assertEquals(100L, w.atS)
        assertEquals(listOf(12L, 13L), w.circuits.map { it.id })
        assertEquals("GENERAL", w.circuits[0].purpose)
        assertEquals(listOf(Hop(a, "Guard1"), Hop(b, "middle"), Hop(c, "Exit")), w.circuits[0].hops)
        assertEquals("01234567", w.circuits[0].hops[1].shortFingerprint)
        assertEquals("HS_CLIENT_REND", w.circuits[1].purpose)
        // None built: "0".
        assertEquals(emptyList<Circuit>(), CircuitWord.parse(values(list = "0"))?.circuits)
        // One hop (a directory circuit) and six.
        assertEquals(1, CircuitWord.parseList("1;5 GENERAL $a~Dir")?.single()?.hops?.size)
        assertEquals(6, CircuitWord.parseList("1;5 HS_VANGUARDS " + List(6) { "$a~N$it" }.joinToString(","))?.single()?.hops?.size)
        // Eight circuits, and every purpose tor has.
        val eight = (1..8).joinToString(";", prefix = "8;") { "$it GENERAL $a~G,$b~M,$c~E" }
        assertEquals(8, CircuitWord.parseList(eight)?.size)
        for (p in CircuitWord.PURPOSES) assertEquals(p, CircuitWord.parseList("1;1 $p $a~G")?.single()?.purpose)
        assertEquals(setOf("v", "at", "list"), CircuitWord.KEYS)
        assertEquals("module_circuits", CircuitWord.METHOD)
    }

    @Test
    fun anythingElseIsMalformed() {
        val base = values()
        listOf(
            base - "at",
            base + ("extra" to 1),
            base + ("list2" to "0"),
            values(v = 2),
            values(v = 1L),
            values(at = 100),
            values(at = "100"),
            values(at = -1L),
            values(list = null),
            values(list = 0),
            values(list = ""),
            emptyMap(),
        ).forEach { assertNull(it.toString(), CircuitWord.parse(it)) }
        listOf(
            // The count must match, be one digit, at most 8.
            "1",
            "3;12 GENERAL $a~G",
            "1;12 GENERAL $a~G;13 GENERAL $a~G",
            "01;12 GENERAL $a~G",
            "9;" + (1..9).joinToString(";") { "$it GENERAL $a~G" },
            "0;",
            // Fingerprints: 40 upper-case hex digits, nothing else.
            "1;12 GENERAL ${a.lowercase()}~G",
            "1;12 GENERAL ${a.drop(1)}~G",
            "1;12 GENERAL ${a}A~G",
            "1;12 GENERAL ${"G".repeat(40)}~G",
            "1;12 GENERAL \$$a~G",
            "1;12 GENERAL $a=G",
            "1;12 GENERAL $a",
            // Nicknames: 1 to 19 letters and digits.
            "1;12 GENERAL $a~",
            "1;12 GENERAL $a~${"n".repeat(20)}",
            "1;12 GENERAL $a~a_b",
            "1;12 GENERAL $a~a-b",
            "1;12 GENERAL $a~G~H",
            // IDs, purposes, hops.
            "1;x GENERAL $a~G",
            "1;12345678901 GENERAL $a~G",
            "1;-1 GENERAL $a~G",
            "1;12 general $a~G",
            "1;12 SOMETHING $a~G",
            "1;12 $a~G",
            "1;12 GENERAL",
            "1;12 GENERAL ",
            "1;12 GENERAL $a~G,",
            "1;12  GENERAL $a~G",
            "1;12 GENERAL $a~G BUILT",
            "1;5 GENERAL " + List(7) { "$a~N$it" }.joinToString(","),
            "2;12 GENERAL $a~G;12 GENERAL $a~H",
            // Characters outside the set, and too long.
            "1;12 GENERAL $a~G\n",
            "1;12 GENERAL $a~G\u00e9",
            "1;12 GENERAL $a~Gé",
            "1;12 GENERAL $a~G:1",
            "8;" + (1..8).joinToString(";") { "$it HS_CLIENT_REND " + List(4) { "$a~${"N".repeat(19)}" }.joinToString(",") },
        ).forEach { assertNull(it, CircuitWord.parseList(it)) }
        assertTrue(CircuitWord.MAX_LENGTH <= 2000)
    }

    @Test
    fun onlyRootMayGiveItAndNothingIsReadBefore() {
        var held: CircuitWord? = CircuitWord(emptyList(), 50)
        for (uid in listOf(2000, 1000, 10123, 1002000, 2950, 2951, -1)) {
            var read = false
            assertThrows(SecurityException::class.java) {
                ModuleCalls.receive(uid, CircuitWord.METHOD, null, { read = true; values() }, { error("word") }, { error("carrier") }, { error("cell") }) { held = it }
            }
            assertFalse("uid $uid", read)
            assertThrows(SecurityException::class.java) {
                CircuitWord.receive(uid, CircuitWord.METHOD, null, { read = true; values() }) { held = it }
            }
            assertFalse("uid $uid", read)
        }
        assertEquals(50L, held?.atS)
    }

    @Test
    fun rootGivesItAndAMalformedOneClearsIt() {
        var held: CircuitWord? = null
        var cell: CellWord? = CellWord(CellLevel.PHONE, null, RadioWord.OFF, 1)
        ModuleCalls.receive(0, CircuitWord.METHOD, null, { values() }, { error("word") }, { error("carrier") }, { cell = it }) { held = it }
        assertEquals(2, held?.circuits?.size)
        // The cell word is untouched by a circuits word.
        assertEquals(CellLevel.PHONE, cell?.gate)
        assertThrows(IllegalArgumentException::class.java) {
            ModuleCalls.receive(0, CircuitWord.METHOD, null, { values(list = "1;1 GENERAL $a~") }, { error("word") }, { error("carrier") }, { cell = it }) { held = it }
        }
        assertNull(held)
        assertEquals(CellLevel.PHONE, cell?.gate)
        assertThrows(IllegalArgumentException::class.java) {
            ModuleCalls.receive(0, CircuitWord.METHOD, "x", { values() }, { error("word") }, { error("carrier") }, { cell = it }) { held = it }
        }
        assertNull(held)
        // A cell word does not reach the circuits.
        ModuleCalls.receive(0, CellWord.METHOD, null, { mapOf("v" to 1, "gate" to "off", "cell" to "none", "radio" to "on", "at" to 3L) },
            { error("word") }, { error("carrier") }, { cell = it }) { error("circuits") }
        assertEquals(CellLevel.OFF, cell?.gate)
    }

    @Test
    fun aWordCountsFor180Seconds() {
        val w = CircuitWord(emptyList(), 1000)
        assertTrue(w.fresh(1_000_000))
        assertTrue(w.fresh(1_180_000))
        assertFalse(w.fresh(1_180_001))
        // A reading that seems to be in the future: the clocks disagree, it does not count.
        assertFalse(w.fresh(999_999))
        CircuitWatch.take(w)
        assertEquals(w, CircuitWatch.fresh(1_100_000))
        assertNull(CircuitWatch.fresh(1_200_000))
        CircuitWatch.take(null)
        assertNull(CircuitWatch.fresh(1_100_000))
    }

    /** The word stays in memory: never logged, written, persisted or handed out. */
    @Test
    fun theWordIsKeptInMemoryOnly() {
        val src = SourceScan.code("CircuitWord.kt")
        assertFalse(src.contains("Log."))
        listOf("FileOutputStream", "writeText", "openFileOutput", "SharedPreferences", "setprop", "Settings.", "Intent", "Bundle")
            .forEach { assertFalse(it, src.contains(it)) }
        // Nothing else reads it but the status screen's poll, and the provider only gives it.
        val readers = SourceScan.sources().filter { f -> f.name != "CircuitWord.kt" && SourceScan.withoutComments(f.readText()).contains("CircuitWatch") }
        assertEquals(setOf("StatusActivity.kt", "StateProvider.kt"), readers.map { it.name }.toSet())
        val provider = SourceScan.code("StateProvider.kt")
        assertFalse(provider.contains("CircuitWatch.fresh"))
        assertTrue(SourceScan.code("StatusActivity.kt").contains("CircuitWatch.fresh(SystemClock.elapsedRealtime())"))
        // Nothing of it is logged anywhere.
        SourceScan.sources().forEach { f ->
            val code = SourceScan.withoutComments(f.readText())
            assertFalse(f.name, Regex("Log\\.[a-z]\\([^)]*(circuit|Hop\\b|nickname|fingerprint)", RegexOption.IGNORE_CASE).containsMatchIn(code))
        }
        val calls = File("src/main/java/org/antumbra/welcome/CellWord.kt").readText().let { it.substring(it.indexOf("object ModuleCalls")) }
        assertTrue(calls.indexOf("isAllowedWriter(uid)") < calls.indexOf("CircuitWord.METHOD ->"))
        // The provider passes its circuits to the full call.
        assertTrue(provider.contains("CellWatch::take, CircuitWatch::take)"))
    }
}
