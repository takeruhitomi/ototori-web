package jp.choiromr.mobile.omr

import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sqrt

/** One recognised token of a staff: model strings plus the attention x in page pixels. */
data class PlacedToken(val rhythm: String, val pitch: String, val x: Double?)

/**
 * Position of a token on the page (1920-wide page pixels).
 * [confidence] 0..1 says how well the image confirms it; [snapped] is true
 * when x (and y for notes) was moved onto the barline / notehead found in the
 * image, false when it is only the decoder's attention estimate.
 * [lines] (top to bottom) are the staff line heights measured at [x]; given
 * for barlines and for the start of the staff.
 */
data class TokenPlace(val x: Double, val y: Double?, val confidence: Double, val snapped: Boolean,
                      val lines: List<Double>? = null) {
    fun toList(): List<Any?> = listOf(r1(x), y?.let { r1(it) }, Math.round(confidence * 100) / 100.0,
        snapped) + (lines?.map { r1(it) } ?: emptyList())
    private fun r1(v: Double) = Math.round(v * 10) / 10.0
}

private val BARLINES = setOf("barline", "doublebarline", "bolddoublebarline", "repeatStart", "repeatEnd", "repeatEndStart")
private val NOTE_REGEX = Regex("^note_")
private val DURATION_REGEX = Regex("^(\\d+)(G?)(\\.{0,2})$")

/** Constants matching omr-placement.js (layout version 5). */
private object PlacementDefaults {
    const val minGap = 1.15       // space between consecutive non-grace chords
    const val graceGap = 0.8      // space when either neighbour is a grace chord
    const val edgeGap = 0.4       // reserve from barline to nearest chord / boundary sentinel
    const val scanMargin = 0.45   // bar search excludes a strip next to the barline
    val dyFactors = doubleArrayOf(0.0, -0.08, 0.08)
    const val profileStep = 2     // scan spacing (px) for the fast head profile
    val profileDy = doubleArrayOf(0.0) // vertical offsets used for candidate detection
    const val secondOffset = 0.95 // space offset allowed for a printed second in a chord
    const val secondSearch = 1.3  // per-member search half-width around the chord x (sp)
    const val candidateCut = 0.42 // minimum fast combined head score for a peak
    const val maxCandidates = 10
    const val beamRatio = 0.7     // background > ratio * chosen => beam/staff line, not a head
    const val visWeight = 1.0
    const val attWeight = 0.22
    const val attCap = 2.0        // cap attention distance (sp)
    const val beatWeight = 0.12
    const val beatCap = 3.0
    const val spaceWeight = 0.035
    const val spaceCap = 2.0
    const val unsnappedCost = 0.22
    const val beatPadLeft = 1.0
    const val beatPadRight = 0.8
    const val attNudge = 0.35
}

private fun isNote(rhythm: String) = rhythm.startsWith("note_")
private fun isRest(rhythm: String) = rhythm.startsWith("rest_")

private fun hollow(rhythm: String): Boolean {
    val code = rhythm.removePrefix("note_").replace("G", "").trimEnd('.')
    return code == "1" || code == "2" || code == "0"
}

/** Duration of a note/rest rhythm in quarter beats (grace notes are 0). */
private fun durationBeats(rhythm: String): Double {
    val rest = rhythm.substring(rhythm.indexOf('_') + 1)
    val m = DURATION_REGEX.find(rest) ?: return 0.0
    if (m.groupValues[2] == "G") return 0.0
    val base = m.groupValues[1].toInt()
    var dur = 4.0 / (if (base == 0) 1 else base)
    var inc = dur
    repeat(m.groupValues[3].length) { inc /= 2.0; dur += inc }
    return dur
}

/* ------------------------------------------------------------------ */
/* Fast head scorer: precomputed ellipse row spans over the mask.       */
/* ------------------------------------------------------------------ */

private class FastRow(val dy: Int, val outerHalf: Int, val coreHalf: Int)
private class FastTable(val rows: List<FastRow>, val isHollow: Boolean)

private fun makeFastTable(sp: Double, isHollow: Boolean): FastTable {
    val rx = 0.6 * sp
    val ry = 0.48 * sp
    val r = ceil(ry).toInt()
    val rows = mutableListOf<FastRow>()
    for (dy in -r..r) {
        val dyN = dy.toDouble() / ry
        if (abs(dyN) > 1) continue
        val outerHalf = floor(rx * sqrt(max(0.0, 1 - dyN * dyN)) + 1e-9).toInt()
        if (outerHalf < 0) continue
        var coreHalf = -1
        if (abs(dyN) <= 0.72) {
            coreHalf = floor(0.75 * rx * sqrt(max(0.0, 1 - (dyN / 0.72) * (dyN / 0.72))) + 1e-9).toInt()
        }
        rows.add(FastRow(dy, outerHalf, coreHalf))
    }
    return FastTable(rows, isHollow)
}

/**
 * Ink inside a notehead-sized ellipse (filled core) or in its rim (hollow),
 * the weaker of the left and right halves: a head is inked on both sides,
 * while a stem, barline or accidental beside it fills only one.
 */
private fun fastHeadScore(mask: ByteArray, width: Int, height: Int, cx: Double, cy: Double,
                          table: FastTable): Double {
    val ci = cx.roundToInt()
    val cyi = cy.roundToInt()
    var inkL = 0
    var totL = 0
    var inkR = 0
    var totR = 0
    if (!table.isHollow) {
        for (row in table.rows) {
            val ch = row.coreHalf
            if (ch < 0) continue
            val yy = cyi + row.dy
            if (yy < 0 || yy >= height) continue
            val yb = yy * width
            var a = ci - ch
            var b = ci - 1
            if (b >= 0 && a < width) {
                if (a < 0) a = 0
                if (b >= width) b = width - 1
                if (b >= a) {
                    totL += b - a + 1
                    var p = yb + a
                    val e = yb + b
                    while (p <= e) { if (mask[p].toInt() != 0) inkL++; p++ }
                }
            }
            a = ci
            b = ci + ch
            if (b >= 0 && a < width) {
                if (a < 0) a = 0
                if (b >= width) b = width - 1
                if (b >= a) {
                    totR += b - a + 1
                    var p = yb + a
                    val e = yb + b
                    while (p <= e) { if (mask[p].toInt() != 0) inkR++; p++ }
                }
            }
        }
    } else {
        for (row in table.rows) {
            val oh = row.outerHalf
            val ch = row.coreHalf
            val yy = cyi + row.dy
            if (yy < 0 || yy >= height) continue
            val yb = yy * width
            val lx0: Int
            val lx1: Int
            val rx0: Int
            val rx1: Int
            if (ch >= 0) {
                lx0 = ci - oh; lx1 = ci - ch - 1; rx0 = ci + ch + 1; rx1 = ci + oh
            } else {
                lx0 = ci - oh; lx1 = ci - 1; rx0 = ci; rx1 = ci + oh
            }
            if (lx1 >= lx0 && lx1 >= 0 && lx0 < width) {
                var a = lx0
                var b = lx1
                if (a < 0) a = 0
                if (b >= width) b = width - 1
                if (b >= a) {
                    totL += b - a + 1
                    var p = yb + a
                    val e = yb + b
                    while (p <= e) { if (mask[p].toInt() != 0) inkL++; p++ }
                }
            }
            if (rx1 >= rx0 && rx1 >= 0 && rx0 < width) {
                var a = rx0
                var b = rx1
                if (a < 0) a = 0
                if (b >= width) b = width - 1
                if (b >= a) {
                    totR += b - a + 1
                    var p = yb + a
                    val e = yb + b
                    while (p <= e) { if (mask[p].toInt() != 0) inkR++; p++ }
                }
            }
        }
    }
    if (totL == 0 || totR == 0) return 0.0
    val fL = inkL.toDouble() / totL
    val fR = inkR.toDouble() / totR
    return if (fL < fR) fL else fR
}

/* ------------------------------------------------------------------ */
/* Staff line model (unchanged from v4).                               */
/* ------------------------------------------------------------------ */

/** Staff lines measured at several x, interpolated in straight lines between them. */
private class LineModel(val mask: ByteArray, val width: Int, val height: Int, val base: List<Double>,
                        val left: Int, val right: Int) {
    val sp = (base[4] - base[0]) / 4
    private val points = sortedMapOf<Double, List<Double>>()

    fun reset() = points.clear()

    fun at(x: Double): List<Double> {
        if (points.isEmpty()) return base
        val lower = points.headMap(x + 1e-9).let { if (it.isEmpty()) null else it.lastKey() }
        val upper = points.tailMap(x).let { if (it.isEmpty()) null else it.firstKey() }
        if (lower == null) return points.getValue(upper!!)
        if (upper == null || upper == lower) return points.getValue(lower)
        val t = (x - lower) / (upper - lower)
        val a = points.getValue(lower); val b = points.getValue(upper)
        return a.indices.map { a[it] + t * (b[it] - a[it]) }
    }

    /** Measure at [xs], each guessed from the nearest measured point (tilt allowance grows with distance). */
    fun measureAll(xs: List<Double>) {
        val pending = xs.filter { it >= left && it <= right }.toMutableList()
        while (pending.isNotEmpty()) {
            val next = if (points.isEmpty()) pending.minBy { abs(it - (left + right) / 2.0) }
                else pending.minBy { x -> points.keys.minOf { abs(it - x) } }
            pending.remove(next)
            measure(next)
        }
    }

    fun measure(x: Double) {
        val nearest = points.keys.minByOrNull { abs(it - x) }
        val guess = if (nearest == null) base else points.getValue(nearest)
        val range = if (nearest == null) 2.0 * sp else min(2.5 * sp, 0.4 * sp + 0.07 * abs(x - nearest))
        points[x] = fit(x, guess, range) ?: return
    }

    /** Best vertical shift of the five lines in a narrow window, then each line refined. */
    private fun fit(x: Double, guess: List<Double>, range: Double): List<Double>? {
        val half = (1.5 * sp).roundToInt().coerceAtLeast(3)
        val x0 = max(max(0, left), x.roundToInt() - half); val x1 = min(min(width, right), x.roundToInt() + half)
        if (x1 - x0 < 3) return null
        val yLo = max(0, (guess[0] - range - sp).toInt()); val yHi = min(height - 1, (guess[4] + range + sp).toInt() + 1)
        if (yHi <= yLo) return null
        val ink = DoubleArray(yHi - yLo + 1)
        for (y in yLo..yHi) {
            var c = 0
            for (xx in x0 until x1) if (mask[y * width + xx].toInt() != 0) c++
            ink[y - yLo] = c.toDouble() / (x1 - x0)
        }
        fun rowInk(y: Int) = if (y < yLo || y > yHi) 0.0 else ink[y - yLo]
        fun near(y: Double) = max(rowInk(y.roundToInt() - 1), max(rowInk(y.roundToInt()), rowInk(y.roundToInt() + 1)))
        var bestD = 0; var best = -1.0
        val r = range.roundToInt()
        for (d in -r..r) {
            val s = guess.sumOf { near(it + d) } - 0.002 * abs(d)
            if (s > best) { best = s; bestD = d }
        }
        if (best / 5 < 0.4) return null  // no staff lines here (text, a gap)
        return guess.map { g ->
            val c = g + bestD
            val lo = (c - 0.3 * sp).roundToInt(); val hi = (c + 0.3 * sp).roundToInt()
            val peak = (lo..hi).maxOf { rowInk(it) }
            var sw = 0.0; var sy = 0.0
            for (y in lo..hi) { val v = rowInk(y); if (v >= 0.6 * peak) { sw += v; sy += v * y } }
            if (sw > 0) sy / sw else c
        }
    }
}

/** Nearest full-height vertical line to [x]: (x or null, confidence). */
private fun snapBarline(mask: ByteArray, width: Int, height: Int, lines: List<Double>, x: Double, sp: Double,
                        left: Int, right: Int): Pair<Double?, Double> {
    val top = max(0, lines[0].roundToInt()); val bottom = min(height - 1, lines[4].roundToInt())
    if (bottom <= top) return null to 0.0
    val c0 = max(max(0, left - 1), (x - 2.5 * sp).toInt()); val c1 = min(min(width - 1, right + 1), (x + 3.5 * sp).toInt())
    val fill = DoubleArray(max(0, c1 - c0 + 1)) { k ->
        val c = c0 + k
        var n = 0
        for (y in top..bottom) {
            // Tolerate a pixel of skew: ink in this or a neighbouring column.
            if (mask[y * width + c].toInt() != 0 || (c > 0 && mask[y * width + c - 1].toInt() != 0) ||
                (c + 1 < width && mask[y * width + c + 1].toInt() != 0)) n++
        }
        n.toDouble() / (bottom - top + 1)
    }
    val runs = mutableListOf<Pair<Int, Int>>()
    var k = 0
    while (k < fill.size) {
        if (fill[k] < 0.92) { k++; continue }
        val s = k
        while (k < fill.size && fill[k] >= 0.92) k++
        if (k - s <= 1.2 * sp + 2) runs.add(s to k - 1)
    }
    if (runs.isEmpty()) return null to 0.0
    val centers = runs.map { (s, e) -> c0 + (s + e) / 2.0 }
    val best = centers.minBy { abs(it - x) }
    val strong = runs[centers.indexOf(best)].let { (s, e) -> (s..e).maxOf { fill[it] } >= 0.97 }
    val conf = when {
        centers.count { abs(it - best) > 0.8 * sp } > 0 -> 0.6  // several lines within reach
        strong -> 1.0
        else -> 0.8
    }
    return best to conf
}

private class VLine(val x: Double, val width: Int, val peak: Double)

/** Staff-wide vertical-line candidates (columns filled across the staff lines). */
private fun verticalLineCandidates(mask: ByteArray, width: Int, height: Int, model: LineModel,
                                   left: Int, right: Int): List<VLine> {
    val x0 = max(0, floor(left.toDouble()).toInt())
    val x1 = min(width - 1, ceil(right.toDouble()).toInt())
    val n = max(0, x1 - x0 + 1)
    if (n <= 0) return emptyList()
    val fill = FloatArray(n)
    for (j in 0 until n) {
        val x = x0 + j
        val l = model.at(x.toDouble())
        val top = max(0, l[0].roundToInt())
        val bottom = min(height - 1, l[4].roundToInt())
        if (bottom <= top) continue
        var count = 0
        for (y in top..bottom) {
            val o = y * width + x
            if (mask[o].toInt() != 0 || (x > 0 && mask[o - 1].toInt() != 0) ||
                (x + 1 < width && mask[o + 1].toInt() != 0)) count++
        }
        fill[j] = (count.toDouble() / (bottom - top + 1)).toFloat()
    }
    val runs = mutableListOf<VLine>()
    var j = 0
    val maxW = 1.2 * model.sp + 2
    while (j < n) {
        if (fill[j].toDouble() < 0.92) { j++; continue }
        val s = j
        var peak = 0.0
        while (j < n && fill[j].toDouble() >= 0.92) {
            if (fill[j].toDouble() > peak) peak = fill[j].toDouble()
            j++
        }
        val e = j - 1
        if (e - s + 1 <= maxW) runs.add(VLine(x0 + (s + e) / 2.0, e - s + 1, peak))
    }
    return runs
}

/* ------------------------------------------------------------------ */
/* Bar alignment helpers                                               */
/* ------------------------------------------------------------------ */

private class PlacementGeometry(val x0: Int, val x1: Int, val n: Int, val line4: FloatArray, val sp: FloatArray)
private class YPos(val y: Double, val sp: Double)

private fun buildPlacementGeometry(model: LineModel, left: Int, right: Int, width: Int): PlacementGeometry {
    val x0 = max(0, left)
    val x1 = min(width - 1, right)
    val n = max(1, x1 - x0 + 1)
    val line4 = FloatArray(n)
    val sp = FloatArray(n)
    for (j in 0 until n) {
        val l = model.at((x0 + j).toDouble())
        line4[j] = l[4].toFloat()
        sp[j] = ((l[4] - l[0]) / 4.0).toFloat()
    }
    return PlacementGeometry(x0, x1, n, line4, sp)
}

private class StaffState(val mask: ByteArray, val width: Int, val height: Int, val geom: PlacementGeometry,
                         spBase: Double) {
    private val profileCache = HashMap<String, FloatArray>()
    private val tables = mapOf(
        "fn" to makeFastTable(spBase, false),
        "hn" to makeFastTable(spBase, true),
        "fg" to makeFastTable(spBase * 0.7, false),
        "hg" to makeFastTable(spBase * 0.7, true),
    )

    fun profileKey(step: Int, hol: Boolean, grace: Boolean): String =
        "$step|${if (hol) 'h' else 'f'}|${if (grace) 'g' else 'n'}"

    fun tableFor(hol: Boolean, grace: Boolean): FastTable =
        tables.getValue((if (hol) "h" else "f") + (if (grace) "g" else "n"))

    fun getProfile(step: Int, hol: Boolean, grace: Boolean): FloatArray {
        val key = profileKey(step, hol, grace)
        profileCache[key]?.let { return it }
        val pStep = PlacementDefaults.profileStep
        val pN = (geom.n + pStep - 1) / pStep
        val arr = FloatArray(pN)
        val table = tableFor(hol, grace)
        val profileDy = PlacementDefaults.profileDy
        for (i in 0 until pN) {
            val j = min(geom.n - 1, i * pStep)
            val sp = geom.sp[j].toDouble()
            val cy0 = geom.line4[j].toDouble() - step * sp / 2.0
            var best = 0.0
            for (d in profileDy.indices) {
                val s = fastHeadScore(mask, width, height, (geom.x0 + j).toDouble(), cy0 + profileDy[d] * sp, table)
                if (s > best) best = s
            }
            arr[i] = best.toFloat()
        }
        profileCache[key] = arr
        return arr
    }

    fun yOf(step: Int, x: Double): YPos {
        var j = (x - geom.x0).roundToInt()
        if (j < 0) j = 0 else if (j >= geom.n) j = geom.n - 1
        val s = geom.sp[j].toDouble()
        return YPos(geom.line4[j].toDouble() - step * s / 2.0, s)
    }

    fun scoreHead(x: Double, y: Double, hol: Boolean, grace: Boolean): Double =
        fastHeadScore(mask, width, height, x, y, tableFor(hol, grace))
}

private class Head(val tokenIdx: Int, val rhythm: String, val pitch: String, val att: Double?,
                   val step: Int?, val hollow: Boolean, val grace: Boolean, val valid: Boolean)

private class NoteEvent(val tokenIdx: MutableList<Int>) {
    var heads: List<Head> = emptyList()
    var validHeads: List<Head> = emptyList()
    var kind: String = "rest"
    var onset: Double = 0.0
    var duration: Double = 0.0
    var grace: Boolean = false
    var att: Double? = null
    var frac: Double = 0.0
}

private class HeadPlace(val tokenIdx: Int, val pitch: String, val step: Int, val hollow: Boolean,
                        val x: Double, val y: Double, val dy: Double, val xOffset: Double,
                        val raw: Double, val conf: Double, val snapped: Boolean, val beamHalved: Boolean)

private class Candidate(val x: Double, val heads: List<HeadPlace>, val quality: Double,
                        val snappedCount: Int, val snappedMemberFrac: Double)

private class AlignEvent(val ev: NoteEvent, val members: List<Head>, val cands: List<Candidate>,
                         val att: Double?, val frac: Double, val grace: Boolean) {
    var expX: Double = 0.0
}

private class DpState(val cost: Double, val prevK: Int, val prevCi: Int, val skipped: Int,
                      val x: Double, val cand: Candidate)

private class Peak(val x: Double, val score: Double)

private class BarSegment(val start: Int, val end: Int, val leftX: Double, val rightX: Double)

private class AlignContext(val barLeft: Double, val beatLeft: Double, val barRight: Double,
                           val noteEvs: List<NoteEvent>, val model: LineModel, val mask: ByteArray,
                           val width: Int, val height: Int, val geom: PlacementGeometry, val state: StaffState,
                           val spBase: Double, val out: Array<TokenPlace?>, val tokens: List<PlacedToken>)

private fun medianOfRange(arr: FloatArray, j0: Int, j1: Int, excludeLo: Int = -1, excludeHi: Int = -1): Double {
    val vals = ArrayList<Double>()
    for (j in j0..j1) {
        if (j >= excludeLo && j <= excludeHi) continue
        vals.add(arr[j].toDouble())
    }
    if (vals.isEmpty()) return 0.0
    vals.sort()
    return vals[vals.size shr 1]
}

private fun confFromScore(raw: Double, hol: Boolean): Double {
    val low = if (hol) 0.3 else 0.4
    val high = if (hol) 0.65 else 0.85
    return ((raw - low) / (high - low)).coerceIn(0.0, 1.0)
}

private fun hasSecond(members: List<Head>): Boolean {
    for (i in members.indices) {
        for (j in i + 1 until members.size) {
            if (abs(members[i].step!! - members[j].step!!) == 1) return true
        }
    }
    return false
}

private fun localMaxima(prof: FloatArray, cut: Double): MutableList<Peak> {
    val out = mutableListOf<Peak>()
    val n = prof.size
    var i = 0
    while (i < n) {
        val v = prof[i].toDouble()
        var b = i
        while (b + 1 < n && prof[b + 1].toDouble() == v) b++
        if (v >= cut) {
            val leftOk = i == 0 || prof[i - 1].toDouble() < v
            val rightOk = b == n - 1 || prof[b + 1].toDouble() < v
            if (leftOk && rightOk && (i == 0 || prof[i - 1].toDouble() <= v) &&
                (b == n - 1 || prof[b + 1].toDouble() <= v)) {
                out.add(Peak((i + b) / 2.0, v))
            }
        }
        i = b + 1
    }
    return out
}

/**
 * Snaps recognised tokens onto the page image (layout version 5).
 *
 * - Staff lines are measured at the start of the staff and at every barline
 *   (heights of the five lines there), so a tilted or slightly bent staff is
 *   followed bar by bar; between two barlines the lines are interpolated in
 *   a straight line.
 * - Barlines snap to the nearest full-height vertical line. The final barline
 *   prefers the staff's right edge (a chord stem can look like a barline),
 *   and suspicious internal/final barlines are refined against staff-wide
 *   vertical-line candidates.
 * - Each bar is split into timed events (chords and rests); durations give
 *   the expected beat fraction of every event.
 * - For every note chord, the whole bar is scanned for printed noteheads at
 *   each member's pitch. Local maxima become candidate chord positions;
 *   each candidate is scored by the fast head scorer, decoder attention
 *   (capped penalty), expected beat position and the bar's background ink.
 * - A monotone DP chooses one candidate or UNSNAPPED per chord with hard
 *   minimum spacing. Unsnapped runs are placed afterwards by beat
 *   interpolation between their snapped neighbours, so they never overlap.
 *
 * [mask] is 1 for ink. Pure Kotlin for JVM tests.
 */
object SymbolPlacement {
    fun place(mask: ByteArray, width: Int, height: Int, lines: List<Double>, left: Int, right: Int,
              tokens: List<PlacedToken>): List<TokenPlace?> {
        require(mask.size == width * height)
        if (lines.size != 5 || tokens.isEmpty()) return tokens.map { null }
        val model = LineModel(mask, width, height, lines, left, right)
        val sp = model.sp

        // 1. Staff lines at the start and at each barline (attention x first).
        // Measuring starts near the middle of the staff and walks outwards, so
        // a tilt accumulates gradually.
        val start = left + model.sp
        val end = right - model.sp
        val bars = tokens.indices.filter { tokens[it].rhythm in BARLINES && tokens[it].x != null }
        model.measureAll(listOf(start, end) + bars.map { tokens[it].x!! })

        // 2. Barlines snap to the vertical line; re-measure the lines there.
        val out = arrayOfNulls<TokenPlace>(tokens.size)
        val snappedBars = DoubleArray(bars.size)
        for ((bi, i) in bars.withIndex()) {
            val x = tokens[i].x!!
            var bx: Double?
            var conf: Double
            val res = snapBarline(mask, width, height, model.at(x), x, model.sp, left, right)
            bx = res.first; conf = res.second
            if (bi == bars.size - 1) {
                // The final barline sits at the staff's right edge, but the
                // decoder's attention often lands on the last chord (or
                // earlier). A chord stem can look like a full-height vertical
                // line, so prefer a strong line near the right edge when the
                // nearest-line snap landed elsewhere.
                val ex = snapBarline(mask, width, height, model.at(right.toDouble()), right - 1.0,
                    model.sp, left, right)
                val exX = ex.first
                if (exX != null && abs(exX - right) <= 4.0 * model.sp &&
                    (bx == null || abs(bx - right) > abs(exX - right) + 0.3 * model.sp)) {
                    bx = exX; conf = ex.second
                }
            }
            val snappedX = bx ?: x
            snappedBars[bi] = snappedX
            out[i] = TokenPlace(snappedX, null, conf, bx != null)
        }

        // 2b. Refine suspicious barlines (unsnapped, or left of the bar's last note).
        // The decoder's barline attention is biased left and can miss by many
        // spaces; search the gap between the last note of this bar and the
        // first note of the next bar for a vertical line.
        run {
            val prevAtt = arrayOfNulls<Double>(tokens.size)
            val nextAtt = arrayOfNulls<Double>(tokens.size)
            var lastNote: Double? = null
            for (i in tokens.indices) {
                val t = tokens[i]
                if (t.rhythm in BARLINES) { prevAtt[i] = lastNote; lastNote = null }
                else if ((isNote(t.rhythm) || isRest(t.rhythm)) && t.x != null) lastNote = t.x
            }
            var nextNote: Double? = null
            for (i in tokens.indices.reversed()) {
                val t = tokens[i]
                if (t.rhythm in BARLINES) { nextAtt[i] = nextNote; nextNote = null }
                else if ((isNote(t.rhythm) || isRest(t.rhythm)) && t.x != null) nextNote = t.x
            }
            val suspect = mutableListOf<Triple<Int, Int, Boolean>>()
            for (bi in bars.indices) {
                val i = bars[bi]
                val p = out[i]!!
                val isLast = bi == bars.size - 1
                var need = !p.snapped
                val pa = prevAtt[i]
                if (!need && pa != null && pa > p.x + 0.5 * model.sp) need = true
                if (!need && isLast && abs(right - p.x) > 4.0 * model.sp) need = true
                if (need) suspect.add(Triple(bi, i, isLast))
            }
            if (suspect.isNotEmpty()) {
                val candidates = verticalLineCandidates(mask, width, height, model, left, right)
                for ((sbi, i, isLast) in suspect) {
                    val prev = prevAtt[i]
                    val next = nextAtt[i]
                    val lo: Double
                    val hi: Double
                    val prior: Double
                    if (isLast) {
                        lo = max(if (prev != null) prev + 0.7 * model.sp else left.toDouble(),
                            right - 7.0 * model.sp)
                        hi = right + 0.5 * model.sp
                        prior = right.toDouble()
                    } else {
                        lo = if (prev != null) prev + 0.7 * model.sp else left + 0.5 * model.sp
                        hi = if (next != null) next + 1.5 * model.sp else right.toDouble()
                        prior = if (next != null) next - 2.2 * model.sp else out[i]!!.x + 1.5 * model.sp
                    }
                    if (hi < lo) continue
                    var best: VLine? = null
                    var bestScore = Double.POSITIVE_INFINITY
                    for (c in candidates) {
                        if (c.x < lo || c.x > hi) continue
                        val d = abs(c.x - prior) / model.sp
                        val score = d + (if (c.peak < 0.97) 0.6 else 0.0) +
                            (if (isLast) (right - c.x) / (7 * model.sp) else 0.0)
                        if (score < bestScore) { bestScore = score; best = c }
                    }
                    if (best != null) {
                        snappedBars[sbi] = best.x
                        out[i] = TokenPlace(best.x, null, if (best.peak >= 0.97) 1.0 else 0.8, true)
                    }
                }
            }
        }
        model.reset()
        model.measureAll(listOf(start, end) + snappedBars.toList())
        for (i in bars) {
            val p = out[i]!!
            out[i] = p.copy(lines = model.at(p.x))
        }

        // Lazy staff geometry / head profiles shared by all bars of the staff.
        val geom = buildPlacementGeometry(model, left, right, width)
        val state = StaffState(mask, width, height, geom, sp)

        // 3. Process bar segments in token order.
        var bottomLine = diatonic("E4")!!
        var startGiven = false
        val tokenBottom = IntArray(tokens.size)
        val segPlan = mutableListOf<BarSegment>()
        var segStart = 0
        var segLeft = left.toDouble()
        for (b in bars) {
            val bx = out[b]!!.x
            segPlan.add(BarSegment(segStart, b - 1, segLeft, bx))
            segStart = b + 1
            segLeft = bx
        }
        if (segStart < tokens.size) segPlan.add(BarSegment(segStart, tokens.size - 1, segLeft, right.toDouble()))

        for (seg in segPlan) {
            if (seg.end < seg.start) continue
            val events = mutableListOf<NoteEvent>()
            var pendingChord = false
            var cursor = 0.0
            var headerAtt: Double? = null
            var seenTimed = false
            for (i in seg.start..seg.end) {
                val t = tokens[i]
                val r = t.rhythm
                if (r == "chord") { pendingChord = true; out[i] = null; continue }
                if (r.startsWith("clef_")) {
                    clefBottom(r)?.let { bottomLine = it }
                    if (!seenTimed && t.x != null && (headerAtt == null || t.x > headerAtt)) headerAtt = t.x
                    // The first clef stands for the start of the staff (its left edge).
                    if (!startGiven) {
                        out[i] = TokenPlace(left.toDouble(), null, 1.0, true, model.at(start))
                        startGiven = true
                    }
                    pendingChord = false
                    continue
                }
                if (r.startsWith("keySignature_") || r.startsWith("timeSignature/")) {
                    if (!seenTimed && t.x != null && (headerAtt == null || t.x > headerAtt)) headerAtt = t.x
                    pendingChord = false
                    continue
                }
                if (isNote(r) || isRest(r)) {
                    seenTimed = true
                    tokenBottom[i] = bottomLine
                    if (pendingChord && events.isNotEmpty()) {
                        events.last().tokenIdx.add(i)
                        pendingChord = false
                    } else {
                        events.add(NoteEvent(mutableListOf(i)))
                        pendingChord = false
                    }
                    continue
                }
                if (r in BARLINES) {
                    // Null-attention barline: not a segment boundary.
                    out[i] = null
                    pendingChord = false
                    continue
                }
                // key signature / time signature / other header tokens stay null
            }
            // Finalize events: chord heads, durations, onset and beat fraction.
            for (ev in events) {
                val heads = mutableListOf<Head>()
                var firstAtt: Double? = null
                for (ti in ev.tokenIdx) {
                    val t = tokens[ti]
                    if (t.x != null && firstAtt == null) firstAtt = t.x
                    if (!isNote(t.rhythm)) continue
                    val d = diatonic(t.pitch)
                    heads.add(Head(ti, t.rhythm, t.pitch, t.x,
                        if (d == null) null else d - tokenBottom[ti],
                        hollow(t.rhythm), t.rhythm.removePrefix("note_").contains('G'), d != null))
                }
                val validHeads = heads.filter { it.valid }
                val durs = ev.tokenIdx.map { durationBeats(tokens[it].rhythm) }.filter { it > 0 }
                val duration = if (durs.isNotEmpty()) durs.min() else 0.0
                val grace = duration == 0.0 && heads.isNotEmpty() && heads.all { it.grace }
                ev.heads = heads
                ev.validHeads = validHeads
                ev.kind = if (heads.isNotEmpty()) "note" else "rest"
                ev.onset = cursor
                ev.duration = duration
                ev.grace = grace
                val atts = validHeads.mapNotNull { it.att }.filter { it.isFinite() }.sorted()
                ev.att = if (atts.isNotEmpty()) atts[atts.size shr 1] else firstAtt
                if (duration > 0) cursor += duration
            }
            val totalBeats = if (cursor > 0) cursor else 1.0
            for (ev in events) ev.frac = (ev.onset / totalBeats).coerceIn(0.0, 1.0)

            val noteEvs = events.filter { it.validHeads.isNotEmpty() }
            // Rest tokens and note tokens without a usable pitch keep the v4 behaviour.
            for (ev in events) {
                for (ti in ev.tokenIdx) {
                    val t = tokens[ti]
                    if (isRest(t.rhythm)) {
                        if (t.x != null) out[ti] = TokenPlace(t.x, null, 0.0, false)
                    } else if (isNote(t.rhythm) && diatonic(t.pitch) == null) {
                        if (t.x != null) out[ti] = TokenPlace(t.x, null, 0.0, false)
                    }
                }
            }
            if (noteEvs.isEmpty()) continue
            val contentLeft = if (headerAtt != null) max(seg.leftX, headerAtt) else seg.leftX
            alignBar(AlignContext(seg.leftX, contentLeft, seg.rightX, noteEvs, model, mask, width, height,
                geom, state, sp, out, tokens))
        }
        return out.toList()
    }

    private fun alignBar(ctx: AlignContext) {
        val barLeft = ctx.barLeft
        val beatLeft = ctx.beatLeft
        val barRight = ctx.barRight
        val noteEvs = ctx.noteEvs
        val geom = ctx.geom
        val state = ctx.state
        val sp = ctx.spBase
        val out = ctx.out
        val width = ctx.width
        val K = noteEvs.size
        if (K == 0) return
        val pStep = PlacementDefaults.profileStep

        // Bar search column range (staff geometry indices).
        val xLo = max(geom.x0, ceil(barLeft + PlacementDefaults.scanMargin * sp).toInt())
        val xHi = min(geom.x1, floor(barRight - PlacementDefaults.scanMargin * sp).toInt())
        if (xHi < xLo) {
            placeAllUnsnapped(ctx)
            return
        }
        val jLo = xLo - geom.x0
        val jHi = xHi - geom.x0
        val pLo = ceil(jLo.toDouble() / pStep).toInt()
        val pHi = floor(jHi.toDouble() / pStep).toInt()
        if (pHi < pLo) {
            placeAllUnsnapped(ctx)
            return
        }
        val baselineCache = HashMap<String, Double>()

        // Candidate list per event.
        val alignEvents = mutableListOf<AlignEvent>()
        for (k in 0 until K) {
            val ev = noteEvs[k]
            val members = ev.validHeads.toList()
            // A chord containing a printed second may be engraved in two
            // columns (the displaced group can include several heads), so
            // every member may use the +/- second offset when the chord has
            // an adjacent-step pair.
            val second = hasSecond(members)
            val offsetCols = max(1, (PlacementDefaults.secondOffset * sp / pStep).roundToInt())
            // Combined fast profile over the bar range.
            val arrs = members.map { state.getProfile(it.step!!, it.hollow, it.grace) }
            val baselines = members.mapIndexed { mi, m ->
                val key = state.profileKey(m.step!!, m.hollow, m.grace)
                baselineCache.getOrPut(key) { medianOfRange(arrs[mi], pLo, pHi) }
            }
            val prof = FloatArray(pHi - pLo + 1)
            for (j in pLo..pHi) {
                var sum = 0.0
                for (mi in members.indices) {
                    val a = arrs[mi]
                    var v = a[j].toDouble()
                    if (second) {
                        if (j - offsetCols >= 0) v = max(v, a[j - offsetCols].toDouble())
                        if (j + offsetCols < a.size) v = max(v, a[j + offsetCols].toDouble())
                    }
                    sum += v
                }
                prof[j - pLo] = (sum / members.size).toFloat()
            }
            val peaks = localMaxima(prof, PlacementDefaults.candidateCut)
            peaks.sortByDescending { it.score }
            val trimmedPeaks = if (peaks.size > PlacementDefaults.maxCandidates)
                peaks.take(PlacementDefaults.maxCandidates).toMutableList() else peaks
            trimmedPeaks.sortBy { it.x }

            // Candidate refinement list.
            val cands = mutableListOf<Candidate>()
            for (pk in trimmedPeaks) {
                val baseX = geom.x0 + (pLo + pk.x) * pStep
                if (baseX < barLeft + PlacementDefaults.scanMargin * sp - 1.5 - pStep ||
                    baseX > barRight - PlacementDefaults.scanMargin * sp + 1.5 + pStep) continue
                val headPlaces = mutableListOf<HeadPlace>()
                var snappedCount = 0
                var qualitySum = 0.0
                for (mi in members.indices) {
                    val m = members[mi]
                    val step = m.step!!
                    val hol = m.hollow
                    val barBaseline = baselines[mi]
                    // Evaluate baseX, plus (for a printed second) the member's
                    // own profile peaks within a small window either side.
                    val evalXs = mutableListOf(baseX)
                    if (second) {
                        val maxDx = PlacementDefaults.secondSearch * sp
                        val baseIdx = ((baseX - geom.x0) / pStep).roundToInt()
                        val half = ceil(maxDx / pStep).toInt()
                        val arr = arrs[mi]
                        val i0 = max(1, baseIdx - half)
                        val i1 = min(arr.size - 2, baseIdx + half)
                        var jj = i0
                        while (jj <= i1) {
                            val v = arr[jj].toDouble()
                            if (v < PlacementDefaults.candidateCut ||
                                arr[jj - 1].toDouble() > v || arr[jj + 1].toDouble() > v) {
                                jj++
                                continue
                            }
                            var b = jj
                            while (b + 1 <= i1 + 1 && arr[b + 1].toDouble() == v) b++
                            val x = geom.x0 + (jj + b) * 0.5 * pStep
                            if (abs(x - baseX) <= maxDx) evalXs.add(x)
                            jj = b + 1
                        }
                        for (off in doubleArrayOf(-PlacementDefaults.secondOffset * sp,
                            PlacementDefaults.secondOffset * sp)) {
                            val x = baseX + off
                            if (abs(off) <= maxDx) evalXs.add(x)
                        }
                    }
                    var best: HeadPlace? = null
                    for (x in evalXs) {
                        if (x < barLeft + PlacementDefaults.scanMargin * sp - 1.0 ||
                            x > barRight - PlacementDefaults.scanMargin * sp + 1.0) continue
                        if (x < 0 || x >= width) continue
                        var rawBest = -1.0
                        var dyBest = 0.0
                        for (dyF in PlacementDefaults.dyFactors) {
                            val yInfo = state.yOf(step, x)
                            val raw = state.scoreHead(x, yInfo.y + dyF * yInfo.sp, hol, m.grace)
                            if (raw > rawBest || (raw == rawBest && abs(dyF) < abs(dyBest))) {
                                rawBest = raw; dyBest = dyF
                            }
                        }
                        if (rawBest < 0) continue
                        // Background baseline from this member's fast profile over the whole bar.
                        var conf = confFromScore(rawBest, hol)
                        val beamHalved = barBaseline > PlacementDefaults.beamRatio * rawBest
                        if (beamHalved) conf *= 0.5
                        val snapped = conf >= 0.5
                        val cur = best
                        if (cur == null || (snapped && !cur.snapped) || (snapped == cur.snapped && conf > cur.conf)) {
                            val yInfo = state.yOf(step, x)
                            best = HeadPlace(m.tokenIdx, m.pitch, step, hol, x, yInfo.y + dyBest * yInfo.sp,
                                dyBest, x - baseX, rawBest, conf, snapped, beamHalved)
                        }
                    }
                    if (best == null) {
                        val yInfo = state.yOf(step, baseX)
                        best = HeadPlace(m.tokenIdx, m.pitch, step, hol, baseX, yInfo.y, 0.0, 0.0,
                            0.0, 0.0, false, false)
                    }
                    headPlaces.add(best)
                    if (best.snapped) { snappedCount++; qualitySum += best.conf }
                }
                if (snappedCount == 0) continue
                val quality = qualitySum / members.size
                cands.add(Candidate(baseX, headPlaces.toList(), quality, snappedCount,
                    snappedCount.toDouble() / members.size))
            }
            // Dedupe nearby candidates.
            cands.sortBy { it.x }
            val dedup = mutableListOf<Candidate>()
            for (c in cands) {
                val last = dedup.lastOrNull()
                if (last != null && c.x - last.x < 0.45 * sp) {
                    if (c.quality > last.quality) dedup[dedup.size - 1] = c
                } else dedup.add(c)
            }
            alignEvents.add(AlignEvent(ev, members, dedup, ev.att, ev.frac, ev.grace))
        }

        // Expected x from beat fraction (start after any clef/key/time header).
        val interiorLeft = beatLeft + PlacementDefaults.beatPadLeft * sp
        val interiorRight = barRight - PlacementDefaults.beatPadRight * sp
        val interiorW = interiorRight - interiorLeft
        for (e in alignEvents) {
            val f = e.frac
            e.expX = if (abs(interiorW) > 1) interiorLeft + interiorW * f else (barLeft + barRight) / 2.0
        }

        // Hard spacing between consecutive chords, including room reserved for
        // skipped (unsnapped) events that are placed afterwards by interpolation.
        fun gapBetween(a: NoteEvent, b: NoteEvent): Double =
            (if (a.grace || b.grace) PlacementDefaults.graceGap else PlacementDefaults.minGap) * sp
        val edgeGap = PlacementDefaults.edgeGap * sp
        val cumLeft = DoubleArray(K)
        for (k in 0 until K) {
            cumLeft[k] = if (k == 0) edgeGap
                else cumLeft[k - 1] + gapBetween(alignEvents[k - 1].ev, alignEvents[k].ev)
        }
        val cumRight = DoubleArray(K)
        for (k in K - 1 downTo 0) {
            cumRight[k] = if (k == K - 1) edgeGap
                else cumRight[k + 1] + gapBetween(alignEvents[k].ev, alignEvents[k + 1].ev)
        }

        // DP over candidate nodes per event.
        val dp = Array(K) { emptyList<DpState?>() }
        for (k in 0 until K) {
            val e = alignEvents[k]
            val list = mutableListOf<DpState?>()
            for (ci in e.cands.indices) {
                val c = e.cands[ci]
                var nc = -PlacementDefaults.visWeight * c.quality
                val att = e.att
                if (att != null && att.isFinite()) {
                    val d = abs(c.x - att) / sp
                    nc += PlacementDefaults.attWeight * min(d, PlacementDefaults.attCap)
                }
                val db = abs(c.x - e.expX) / sp
                nc += PlacementDefaults.beatWeight * min(db, PlacementDefaults.beatCap)

                var bestCost = Double.POSITIVE_INFINITY
                var bestPrevK = -1
                var bestPrevCi = -1
                var bestSkipped = k
                // From sentinel left (events 0..k-1 skipped).
                if (c.x - barLeft >= cumLeft[k] - 1e-6) {
                    val cost = nc + k * PlacementDefaults.unsnappedCost
                    if (cost < bestCost) {
                        bestCost = cost; bestPrevK = -1; bestPrevCi = -1; bestSkipped = k
                    }
                }
                // From earlier snapped event j.
                for (j in k - 1 downTo 0) {
                    val prevList = dp[j]
                    val req = cumLeft[k] - cumLeft[j]
                    for (pj in prevList.indices) {
                        val prev = prevList[pj] ?: continue
                        if (c.x - prev.x < req - 1e-6) continue
                        val skipped = k - j - 1
                        var cost = prev.cost + nc + skipped * PlacementDefaults.unsnappedCost
                        // Soft expected spacing bonus.
                        val expDiff = (e.expX - alignEvents[j].expX) / sp
                        val actDiff = (c.x - prev.x) / sp
                        cost += PlacementDefaults.spaceWeight * min(abs(actDiff - expDiff), PlacementDefaults.spaceCap)
                        if (cost < bestCost) {
                            bestCost = cost; bestPrevK = j; bestPrevCi = pj; bestSkipped = skipped
                        }
                    }
                }
                list.add(if (bestCost < Double.POSITIVE_INFINITY)
                    DpState(bestCost, bestPrevK, bestPrevCi, bestSkipped, c.x, c) else null)
            }
            dp[k] = list
        }

        // Choose best end: trailing unsnapped costs + right edge requirement.
        var endCost = Double.POSITIVE_INFINITY
        var endK = -1
        var endCi = -1
        for (k in 0 until K) {
            val list = dp[k]
            for (ci in list.indices) {
                val st = list[ci] ?: continue
                val remaining = K - 1 - k
                var cost = st.cost + remaining * PlacementDefaults.unsnappedCost
                if (barRight - st.x < cumRight[k] - 1e-6) cost = Double.POSITIVE_INFINITY
                if (cost < endCost) { endCost = cost; endK = k; endCi = ci }
            }
        }
        // Compare with all-unsnapped path.
        val allUnsnappedCost = K * PlacementDefaults.unsnappedCost
        val chosen = arrayOfNulls<Candidate>(K)
        if (endCost < allUnsnappedCost) {
            var kk = endK
            var cci = endCi
            while (kk >= 0) {
                val st = dp[kk][cci]!!
                val cand = alignEvents[kk].cands[cci]
                chosen[kk] = cand
                val pk = st.prevK
                val pci = st.prevCi
                kk = pk; cci = pci
            }
        }

        // Write places for snapped events.
        val eventBaseX = arrayOfNulls<Double>(K)
        for (k in 0 until K) {
            val ev = noteEvs[k]
            val cand = chosen[k] ?: continue
            eventBaseX[k] = cand.x
            val byToken = HashMap<Int, HeadPlace>()
            for (h in cand.heads) byToken[h.tokenIdx] = h
            for (h in ev.heads) {
                if (!h.valid) continue
                val hc = byToken[h.tokenIdx] ?: continue
                if (hc.snapped) {
                    out[h.tokenIdx] = TokenPlace(hc.x, hc.y, hc.conf, true)
                } else {
                    // Wrong pitch inside a snapped chord: same chord x, own pitch height, unsnapped.
                    val info = state.yOf(h.step!!, cand.x)
                    var rawBest = 0.0
                    for (dyF in PlacementDefaults.dyFactors) {
                        val r = state.scoreHead(cand.x, info.y + dyF * info.sp, h.hollow, h.grace)
                        if (r > rawBest) rawBest = r
                    }
                    out[h.tokenIdx] = TokenPlace(cand.x, info.y,
                        min(confFromScore(rawBest, h.hollow), 0.49), false)
                }
            }
        }

        // Post-placement for runs of unsnapped events: proportional beat
        // interpolation between the snapped neighbours, clamped to the
        // feasible minimum-gap range (never the old 0.6-sp overlap clamp).
        var k = 0
        while (k < K) {
            if (chosen[k] != null) { k++; continue }
            val runStart = k
            while (k < K && chosen[k] == null) k++
            val runEnd = k - 1
            val L = runStart - 1
            val R = k
            val hasL = L >= 0
            val hasR = R < K
            val leftSnapX: Double? = if (hasL) eventBaseX[L] else null
            val rightSnapX: Double? = if (hasR) eventBaseX[R] else null
            // Feasible lower/upper bounds from the snapped neighbours or bar edges.
            val m = runEnd - runStart + 1
            val lo = DoubleArray(m)
            val hi = DoubleArray(m)
            lo[0] = if (hasL) leftSnapX!! + gapBetween(noteEvs[L], noteEvs[runStart]) else barLeft + edgeGap
            for (idx in 1 until m) {
                lo[idx] = lo[idx - 1] + gapBetween(noteEvs[runStart + idx - 1], noteEvs[runStart + idx])
            }
            val rightGap = if (hasR) gapBetween(noteEvs[runEnd], noteEvs[R]) else edgeGap
            hi[m - 1] = if (hasR) rightSnapX!! - rightGap else barRight - edgeGap
            for (idx in m - 2 downTo 0) {
                hi[idx] = hi[idx + 1] - gapBetween(noteEvs[runStart + idx], noteEvs[runStart + idx + 1])
            }

            // Reference span for proportional beat interpolation.
            val leftRef = if (hasL) leftSnapX!! else beatLeft + PlacementDefaults.beatPadLeft * sp
            val rightRef = if (hasR) rightSnapX!! else barRight - PlacementDefaults.beatPadRight * sp
            val fL = if (hasL) noteEvs[L].frac else 0.0
            val fR = if (hasR) noteEvs[R].frac else 1.0
            val targets = DoubleArray(m)
            for (idx in 0 until m) {
                val t = runStart + idx
                val e = noteEvs[t]
                val fracT = if (fR > fL + 1e-9) ((e.frac - fL) / (fR - fL)).coerceIn(0.0, 1.0)
                    else if (m == 1) 0.5 else (idx + 1).toDouble() / (m + 1)
                val beatX = leftRef + (rightRef - leftRef) * fracT
                var target = beatX
                // Nudge toward attention only when it sits strictly inside the safe range.
                val att = e.att
                if (att != null && att.isFinite() &&
                    att > lo[idx] && att < hi[idx] &&
                    abs(att - beatX) <= 2.5 * sp) {
                    target = beatX + PlacementDefaults.attNudge * (att - beatX)
                }
                targets[idx] = target
            }
            val ys = DoubleArray(m)
            if (lo[m - 1] > hi[m - 1] + 1e-5) {
                // Not enough room for all minimum gaps (overfull/spurious tokens):
                // distribute evenly between the fixed neighbours.
                val startX = if (hasL) leftSnapX!! else lo[0]
                val endX = if (hasR) rightSnapX!! else hi[m - 1]
                for (idx in 0 until m) ys[idx] = startX + (endX - startX) * (idx + 1).toDouble() / (m + 1)
            } else {
                for (idx in 0 until m) {
                    var v = targets[idx].coerceIn(lo[idx], hi[idx])
                    if (idx > 0) {
                        v = max(v, ys[idx - 1] +
                            gapBetween(noteEvs[runStart + idx - 1], noteEvs[runStart + idx]))
                    }
                    ys[idx] = min(v, hi[idx])
                }
            }
            // Write unsnapped event places.
            for (idx in 0 until m) {
                val t = runStart + idx
                val ev = noteEvs[t]
                val x = ys[idx]
                for (h in ev.heads) {
                    if (h.valid) {
                        val info = state.yOf(h.step!!, x)
                        var rawBest = 0.0
                        for (dyF in PlacementDefaults.dyFactors) {
                            val r = state.scoreHead(x, info.y + dyF * info.sp, h.hollow, h.grace)
                            if (r > rawBest) rawBest = r
                        }
                        val conf = min(confFromScore(rawBest, h.hollow), 0.49)
                        out[h.tokenIdx] = TokenPlace(x, info.y, conf, false)
                    }
                }
            }
        }
    }

    private fun placeAllUnsnapped(ctx: AlignContext) {
        val noteEvs = ctx.noteEvs
        val model = ctx.model
        val out = ctx.out
        val tokens = ctx.tokens
        val K = noteEvs.size
        val sp = model.sp
        val x0 = ctx.barLeft + 0.8 * sp
        val x1 = ctx.barRight - 0.8 * sp
        for (idx in 0 until K) {
            val ev = noteEvs[idx]
            val x = x0 + (x1 - x0) * (if (K == 1) 0.5 else (idx + 1).toDouble() / (K + 1))
            for (h in ev.heads) {
                if (h.valid) {
                    val l = model.at(x)
                    val s = (l[4] - l[0]) / 4
                    out[h.tokenIdx] = TokenPlace(x, l[4] - h.step!! * s / 2, 0.0, false)
                } else if (out[h.tokenIdx] == null && tokens[h.tokenIdx].x != null) {
                    out[h.tokenIdx] = TokenPlace(tokens[h.tokenIdx].x!!, null, 0.0, false)
                }
            }
        }
    }

    private const val LETTERS = "CDEFGAB"

    /** Diatonic step number of "C5" etc. */
    fun diatonic(pitch: String): Int? {
        val m = Regex("^([A-G])(\\d)$").find(pitch) ?: return null
        return m.groupValues[2].toInt() * 7 + LETTERS.indexOf(m.groupValues[1][0])
    }

    /** Diatonic step of the bottom staff line for a clef token (clef_G2, clef_F4, clef_C3, ...). */
    fun clefBottom(rhythm: String): Int? {
        val m = Regex("^clef_([GFC])(\\d)").find(rhythm) ?: return null
        val line = m.groupValues[2].toInt()
        val clefPitch = when (m.groupValues[1]) { "G" -> diatonic("G4")!!; "F" -> diatonic("F3")!!; else -> diatonic("C4")!! }
        return clefPitch - 2 * (line - 1)
    }
}
