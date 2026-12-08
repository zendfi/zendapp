package com.zend.ziro_vision

import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.min

/**
 * Which frames are good enough to read a palm from. The same rule and numbers as
 * `lib/src/palm_gate.dart` (read that for the reasons) and `PalmGate.swift`; change all three
 * together. Points are MediaPipe's 21 landmarks in pixels of the mirrored analysis frame.
 */
object PalmGate {
    const val VIEW_ASPECT = 0.78
    const val WINDOW_INNER = 0.7
    const val MIN_OPEN_FINGERS = 3
    const val FINGER_REACH = 1.1
    const val FLAT_MIN = 0.45
    const val FLAT_MAX = 1.5
    const val MAX_SPEED = 1.0
    const val SETTLE_US = 300_000L
    const val GAP_US = 150_000L
    const val PALM_SIDE_GRACE_ENROL_US = 6_000_000L
    const val PALM_SIDE_GRACE_PAY_US = 1_500_000L

    fun centre(p: List<ImageMath.P>): ImageMath.P {
        var x = 0.0; var y = 0.0
        for (i in intArrayOf(0, 5, 9, 13, 17)) { x += p[i].x; y += p[i].y }
        return ImageMath.P(x / 5, y / 5)
    }

    fun palmWidth(p: List<ImageMath.P>) = d(p[5], p[17])

    /** Centre x, centre y, width, height of the scanner's window in frame pixels. */
    fun window(w: Int, h: Int): DoubleArray {
        var vx = 0.0; var vy = 0.0; var vw = w.toDouble(); var vh = h.toDouble()
        if (w.toDouble() / h > VIEW_ASPECT) { vw = h * VIEW_ASPECT; vx = (w - vw) / 2 } else { vh = w / VIEW_ASPECT; vy = (h - vh) / 2 }
        var ww = min(vw * 0.72, vh * 0.58)
        var wh = ww / 0.8
        if (wh > vh * 0.72) { wh = vh * 0.72; ww = wh * 0.8 }
        return doubleArrayOf(vx + vw / 2, vy + vh * 0.46, ww, wh)
    }

    /** `center_palm`, `open_hand`, `flat_palm`, or null when the hand's shape is fine. */
    fun shape(p: List<ImageMath.P>, w: Int, h: Int): String? {
        val c = centre(p)
        val win = window(w, h)
        if (abs(c.x - win[0]) > win[2] * WINDOW_INNER / 2 || abs(c.y - win[1]) > win[3] * WINDOW_INNER / 2) return "center_palm"
        var open = 0
        for (f in intArrayOf(5, 9, 13, 17)) if (d(p[0], p[f + 3]) > d(p[0], p[f + 1]) * FINGER_REACH) open++
        if (open < MIN_OPEN_FINGERS) return "open_hand"
        val len = d(p[0], p[9])
        if (len <= 0) return "flat_palm"
        val r = palmWidth(p) / len
        if (r < FLAT_MIN || r > FLAT_MAX) return "flat_palm"
        return null
    }

    /** The palm side of [hand] ("left"/"right") faces the camera, in a mirrored frame. */
    fun palmSide(p: List<ImageMath.P>, hand: String): Boolean {
        val cross = (p[5].x - p[0].x) * (p[17].y - p[0].y) - (p[5].y - p[0].y) * (p[17].x - p[0].x)
        return if (hand == "left") cross < 0 else cross > 0
    }

    private fun d(a: ImageMath.P, b: ImageMath.P) = hypot(a.x - b.x, a.y - b.y)
}

/** Held still, the palm-side grace and the gap between kept frames, per capture. */
class PalmPace {
    private var last: ImageMath.P? = null
    private var lastUs = 0L
    private var steadySinceUs = 0L
    private var keptUs = Long.MIN_VALUE / 2
    private var sideFirstUs: Long? = null
    private var sideOff = false

    fun resetHand() { last = null; keptUs = Long.MIN_VALUE / 2; sideFirstUs = null; sideOff = false }
    fun lost() { last = null }

    fun steady(p: List<ImageMath.P>, tUs: Long): Boolean {
        val c = PalmGate.centre(p)
        val width = PalmGate.palmWidth(p)
        val prev = last
        val dt = tUs - lastUs
        if (prev == null || dt <= 0 || width <= 0) {
            steadySinceUs = tUs
        } else {
            val speed = hypot(c.x - prev.x, c.y - prev.y) / width / (dt / 1e6)
            if (speed > PalmGate.MAX_SPEED) steadySinceUs = tUs
        }
        last = c
        lastUs = tUs
        return tUs - steadySinceUs >= PalmGate.SETTLE_US
    }

    fun palmSide(p: List<ImageMath.P>, hand: String, tUs: Long, enrol: Boolean): Boolean {
        if (sideOff || hand.isEmpty() || PalmGate.palmSide(p, hand)) { sideFirstUs = null; return true }
        val first = sideFirstUs ?: tUs.also { sideFirstUs = it }
        if (tUs - first > if (enrol) PalmGate.PALM_SIDE_GRACE_ENROL_US else PalmGate.PALM_SIDE_GRACE_PAY_US) { sideOff = true; return true }
        return false
    }

    fun due(tUs: Long) = tUs - keptUs >= PalmGate.GAP_US
    fun keep(tUs: Long) { keptUs = tUs }
}
