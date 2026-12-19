package jp.choiromr.mobile.omr

import java.io.File
import kotlin.math.abs
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SymbolPlacementTest {
    private val width = 900
    private val height = 300
    private val sp = 12.0

    /** Five lines from x0 to x1, the top line at [top] + slope * (x - x0). */
    private fun staff(m: ByteArray, top: Double, slope: Double = 0.0, x0: Int = 50, x1: Int = 850) {
        for (x in x0 until x1) for (i in 0..4) {
            val y = (top + i * sp + slope * (x - x0)).toInt()
            m[y * width + x] = 1
        }
    }

    private fun vertical(m: ByteArray, x: Int, y0: Int, y1: Int) { for (y in y0..y1) { m[y * width + x] = 1; m[y * width + x + 1] = 1 } }

    private fun head(m: ByteArray, cx: Double, cy: Double, hollow: Boolean = false) {
        for (y in (cy - 6).toInt()..(cy + 6).toInt()) for (x in (cx - 8).toInt()..(cx + 8).toInt()) {
            val r = ((x - cx) / 7.0) * ((x - cx) / 7.0) + ((y - cy) / 5.0) * ((y - cy) / 5.0)
            if (r <= 1.0 && (!hollow || r >= 0.45)) m[y * width + x] = 1
        }
    }

    @Test fun pitchesFromClefAndStep() {
        assertEquals(SymbolPlacement.diatonic("E4"), SymbolPlacement.clefBottom("clef_G2"))
        assertEquals(SymbolPlacement.diatonic("G2"), SymbolPlacement.clefBottom("clef_F4"))
        assertEquals(SymbolPlacement.diatonic("F3"), SymbolPlacement.clefBottom("clef_C3"))
    }

    @Test fun barlinesAndNoteheadsSnapOnATiltedStaff() {
        val m = ByteArray(width * height)
        val slope = 0.03  // about 1.7 degrees: 24 px over the staff
        staff(m, 100.0, slope)
        fun topAt(x: Int) = 100.0 + slope * (x - 50)
        vertical(m, 450, topAt(450).toInt(), (topAt(450) + 4 * sp).toInt())
        // G4 (second line from the bottom) at x 300; B4 (middle line) half note at x 600.
        head(m, 300.0, topAt(300) + 3 * sp)
        head(m, 600.0, topAt(600) + 2 * sp, hollow = true)
        val lines = (0..4).map { 100.0 + 12.0 + it * sp }  // detected (median) lines of the tilted staff
        val tokens = listOf(
            PlacedToken("clef_G2", ".", 60.0), PlacedToken("note_4", "G4", 285.0),
            PlacedToken("barline", ".", 430.0), PlacedToken("note_2", "B4", 590.0),
            PlacedToken("rest_4", "_", 700.0), PlacedToken("barline", ".", 820.0))
        val places = SymbolPlacement.place(m, width, height, lines, 50, 850, tokens)
        val bar = places[2]!!
        assertTrue(bar.snapped)
        assertEquals(450.5, bar.x, 1.0)
        assertEquals(topAt(450), bar.lines!![0], 1.5)
        val g4 = places[1]!!
        assertTrue("G4 ${g4}", g4.snapped)
        assertEquals(300.0, g4.x, 2.0)
        assertEquals(topAt(300) + 3 * sp, g4.y!!, 2.0)
        val b4 = places[3]!!
        assertTrue("B4 ${b4}", b4.snapped)
        assertEquals(600.0, b4.x, 2.0)
        assertFalse(places[4]!!.snapped)
        // No vertical line at the last barline: kept at the attention x, unconfirmed.
        assertFalse(places[5]!!.snapped)
        assertEquals(0.0, places[5]!!.confidence, 1e-9)
        assertNotNull(places[0]!!.lines)
    }

    @Test fun repeatedNotesTakeTheirOwnHeads() {
        // Two G4 heads at 300 and 340; the decoder's x for both lies between them.
        // The second used to snap to the first head (two notes on one head).
        val m = ByteArray(width * height)
        staff(m, 100.0)
        head(m, 300.0, 100.0 + 3 * sp)
        head(m, 340.0, 100.0 + 3 * sp)
        val lines = (0..4).map { 100.0 + it * sp }
        val places = SymbolPlacement.place(m, width, height, lines, 50, 850, listOf(
            PlacedToken("clef_G2", ".", 60.0), PlacedToken("note_4", "G4", 312.0), PlacedToken("note_4", "G4", 322.0)))
        assertTrue(places[1]!!.snapped && places[2]!!.snapped)
        assertEquals(300.0, places[1]!!.x, 2.0)
        assertEquals(340.0, places[2]!!.x, 2.0)
    }

    @Test fun aChordsHeadsShareTheirStart() {
        // G4 and B4 of one chord at 300 ("chord" token between them), then G4 at 340.
        val m = ByteArray(width * height)
        staff(m, 100.0)
        head(m, 300.0, 100.0 + 3 * sp)
        head(m, 300.0, 100.0 + 2 * sp)
        head(m, 340.0, 100.0 + 3 * sp)
        val lines = (0..4).map { 100.0 + it * sp }
        val places = SymbolPlacement.place(m, width, height, lines, 50, 850, listOf(
            PlacedToken("clef_G2", ".", 60.0), PlacedToken("note_4", "G4", 305.0), PlacedToken("chord", ".", null),
            PlacedToken("note_4", "B4", 305.0), PlacedToken("note_4", "G4", 318.0)))
        assertEquals(300.0, places[1]!!.x, 2.0)
        assertEquals(300.0, places[3]!!.x, 2.0)
        assertEquals(340.0, places[4]!!.x, 2.0)
    }

    @Test fun noteWithoutAHeadAtItsPitchIsNotSnapped() {
        val m = ByteArray(width * height)
        staff(m, 100.0)
        head(m, 300.0, 100.0 + 3 * sp)  // a G4 head, but the token says D5
        val lines = (0..4).map { 100.0 + it * sp }
        val places = SymbolPlacement.place(m, width, height, lines, 50, 850,
            listOf(PlacedToken("clef_G2", ".", 60.0), PlacedToken("note_4", "D5", 300.0)))
        assertFalse(places[1]!!.snapped)
        assertTrue(places[1]!!.confidence < 0.5)
    }

    @Test fun backwardJumpingAttentionSnapsToTrueHead() {
        // Two G4 heads at 300 and 380; the second attention jumps back before
        // the first note. Layout v4 clamped it to previous + 0.6 sp instead of
        // reaching the printed head.
        val m = ByteArray(width * height)
        staff(m, 100.0)
        head(m, 300.0, 100.0 + 3 * sp)
        head(m, 380.0, 100.0 + 3 * sp)
        val lines = (0..4).map { 100.0 + it * sp }
        val places = SymbolPlacement.place(m, width, height, lines, 50, 850, listOf(
            PlacedToken("clef_G2", ".", 60.0),
            PlacedToken("note_4", "G4", 300.0),
            PlacedToken("note_4", "G4", 280.0)))
        val first = places[1]!!
        val second = places[2]!!
        assertTrue("first $first", first.snapped)
        assertEquals(300.0, first.x, 2.0)
        assertTrue("second $second", second.snapped)
        assertEquals(380.0, second.x, 2.0)
        assertTrue(second.x - first.x >= 1.15 * sp - 0.01)
        assertTrue(abs(second.x - (first.x + 0.6 * sp)) > 2.0)
    }

    @Test fun unsnappedNoteBetweenSnappedNotesIsPlacedByBeatWithoutOverlap() {
        // G4 heads at 300 and 340, a missing-pitch/absent C3 between them.
        val m = ByteArray(width * height)
        staff(m, 100.0)
        head(m, 300.0, 100.0 + 3 * sp)
        head(m, 340.0, 100.0 + 3 * sp)
        val lines = (0..4).map { 100.0 + it * sp }
        val places = SymbolPlacement.place(m, width, height, lines, 50, 850, listOf(
            PlacedToken("clef_G2", ".", 60.0),
            PlacedToken("note_4", "G4", 300.0),
            PlacedToken("note_4", "C3", 330.0),
            PlacedToken("note_4", "G4", 340.0)))
        val left = places[1]!!
        val mid = places[2]!!
        val right = places[3]!!
        assertTrue("left $left", left.snapped)
        assertTrue("right $right", right.snapped)
        assertFalse("mid $mid", mid.snapped)
        assertEquals(320.0, mid.x, 2.0)
        assertTrue(mid.x - left.x >= 1.15 * sp - 0.01)
        assertTrue(right.x - mid.x >= 1.15 * sp - 0.01)
    }

    @Test fun beamBaselineDoesNotRejectRealHeadInNarrowSpace() {
        // A thick beam segment sits over the narrow window around the head;
        // the full-bar background median must not halve the head's confidence.
        val m = ByteArray(width * height)
        staff(m, 100.0)
        head(m, 300.0, 100.0 + 3 * sp)
        for (y in 134..138) for (x in 270 until 331) m[y * width + x] = 1
        val lines = (0..4).map { 100.0 + it * sp }
        val places = SymbolPlacement.place(m, width, height, lines, 50, 850,
            listOf(PlacedToken("clef_G2", ".", 60.0), PlacedToken("note_4", "G4", 300.0)))
        val g4 = places[1]!!
        assertTrue("G4 $g4", g4.snapped)
        assertEquals(300.0, g4.x, 2.0)
        assertTrue("confidence ${g4.confidence}", g4.confidence >= 0.8)
    }

    @Test fun chordKeepsHeadsAlignedIncludingWrongPitchMember() {
        // G4 + B4 heads at 300; G5 is a wrong-pitch chord member with no head.
        val m = ByteArray(width * height)
        staff(m, 100.0)
        head(m, 300.0, 100.0 + 3 * sp)  // G4
        head(m, 300.0, 100.0 + 2 * sp)  // B4
        val lines = (0..4).map { 100.0 + it * sp }
        val places = SymbolPlacement.place(m, width, height, lines, 50, 850, listOf(
            PlacedToken("clef_G2", ".", 60.0),
            PlacedToken("note_4", "G4", 300.0), PlacedToken("chord", ".", null),
            PlacedToken("note_4", "G5", 300.0), PlacedToken("chord", ".", null),
            PlacedToken("note_4", "B4", 300.0)))
        val g4 = places[1]!!
        val wrong = places[3]!!
        val b4 = places[5]!!
        assertTrue("G4 $g4", g4.snapped)
        assertTrue("B4 $b4", b4.snapped)
        assertFalse("wrong $wrong", wrong.snapped)
        assertTrue("wrong conf ${wrong.confidence}", wrong.confidence < 0.5)
        assertEquals(300.0, g4.x, 2.0)
        assertEquals(300.0, b4.x, 2.0)
        assertEquals(g4.x, wrong.x, 0.01)
        assertEquals(94.0, wrong.y!!, 2.0)  // G5 height: 148 - 9 * sp / 2
    }

    @Test fun finalBarlineHitOnStemPrefersRightEdge() {
        // A stem-like vertical line at 700 near the attention; the printed
        // final barline stands at the staff's right edge (~846).
        val m = ByteArray(width * height)
        staff(m, 100.0)
        head(m, 300.0, 100.0 + 3 * sp)
        vertical(m, 700, 100, 148)
        vertical(m, 846, 100, 148)
        val lines = (0..4).map { 100.0 + it * sp }
        val places = SymbolPlacement.place(m, width, height, lines, 50, 850, listOf(
            PlacedToken("clef_G2", ".", 60.0),
            PlacedToken("note_4", "G4", 300.0),
            PlacedToken("barline", ".", 690.0)))
        val last = places[2]!!
        assertTrue("final $last", last.snapped)
        assertEquals(846.5, last.x, 2.0)
        assertTrue(last.x > 800.0)
    }

    /**
     * Debug harness for real pages (skipped unless PLACEMENT_INPUT is set):
     * reads masks and tokens written by work/parity-exp/placement/dump.py and
     * writes the places next to them.
     */
    @Test fun realPagesFromDump() {
        val dir = System.getenv("PLACEMENT_INPUT")?.let(::File) ?: return
        for (file in dir.listFiles { f -> f.name.endsWith(".tokens.txt") }!!.sorted()) {
            val lines = file.readLines()
            val (w, h) = lines[0].split(" ").map { it.toInt() }
            val mask = File(file.path.removeSuffix(".tokens.txt") + ".mask").readBytes()
            val out = StringBuilder()
            var i = 1
            var staffIndex = 0
            while (i < lines.size) {
                val head = lines[i++].split(" ")
                val left = head[1].toInt(); val right = head[2].toInt()
                val staffLines = head.subList(3, 8).map { it.toDouble() }
                val n = head[8].toInt()
                val tokens = (0 until n).map {
                    val p = lines[i++].split("\t")
                    PlacedToken(p[0], p[1], p[2].toDoubleOrNull())
                }
                val places = SymbolPlacement.place(mask, w, h, staffLines, left, right, tokens)
                places.forEachIndexed { j, p ->
                    if (p != null) out.append("$staffIndex $j ${p.toList().joinToString(" ") { it?.toString() ?: "null" }}\n")
                }
                staffIndex++
            }
            File(file.path.removeSuffix(".tokens.txt") + ".places.txt").writeText(out.toString())
        }
    }
}
