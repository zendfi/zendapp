import Foundation

/// Which frames are good enough to read a palm from. The same rule and numbers as
/// `lib/src/palm_gate.dart` (read that for the reasons) and `PalmGate.kt`; change all three
/// together. Points are MediaPipe's 21 landmarks in pixels of the mirrored analysis frame.
enum PalmGate {
    static let viewAspect = 0.78
    static let windowInner = 0.7
    static let minOpenFingers = 3
    static let fingerReach = 1.1
    static let flatMin = 0.45
    static let flatMax = 1.5
    static let maxSpeed = 1.0
    static let settleUs: Int64 = 300_000
    static let gapUs: Int64 = 150_000
    static let palmSideGraceEnrolUs: Int64 = 6_000_000
    static let palmSideGracePayUs: Int64 = 1_500_000

    static func centre(_ p: [ImageMath.P]) -> ImageMath.P {
        var x = 0.0, y = 0.0
        for i in [0, 5, 9, 13, 17] { x += p[i].x; y += p[i].y }
        return ImageMath.P(x: x / 5, y: y / 5)
    }

    static func palmWidth(_ p: [ImageMath.P]) -> Double { d(p[5], p[17]) }

    /// Centre x, centre y, width, height of the scanner's window in frame pixels.
    static func window(_ w: Int, _ h: Int) -> (Double, Double, Double, Double) {
        var vx = 0.0, vy = 0.0, vw = Double(w), vh = Double(h)
        if Double(w) / Double(h) > viewAspect { vw = Double(h) * viewAspect; vx = (Double(w) - vw) / 2 } else { vh = Double(w) / viewAspect; vy = (Double(h) - vh) / 2 }
        var ww = min(vw * 0.72, vh * 0.58)
        var wh = ww / 0.8
        if wh > vh * 0.72 { wh = vh * 0.72; ww = wh * 0.8 }
        return (vx + vw / 2, vy + vh * 0.46, ww, wh)
    }

    /// `center_palm`, `open_hand`, `flat_palm`, or nil when the hand's shape is fine.
    static func shape(_ p: [ImageMath.P], _ w: Int, _ h: Int) -> String? {
        let c = centre(p)
        let (wx, wy, ww, wh) = window(w, h)
        if abs(c.x - wx) > ww * windowInner / 2 || abs(c.y - wy) > wh * windowInner / 2 { return "center_palm" }
        var open = 0
        for f in [5, 9, 13, 17] where d(p[0], p[f + 3]) > d(p[0], p[f + 1]) * fingerReach { open += 1 }
        if open < minOpenFingers { return "open_hand" }
        let len = d(p[0], p[9])
        if len <= 0 { return "flat_palm" }
        let r = palmWidth(p) / len
        if r < flatMin || r > flatMax { return "flat_palm" }
        return nil
    }

    /// The palm side of `hand` ("left"/"right") faces the camera, in a mirrored frame.
    static func palmSide(_ p: [ImageMath.P], _ hand: String) -> Bool {
        let cross = (p[5].x - p[0].x) * (p[17].y - p[0].y) - (p[5].y - p[0].y) * (p[17].x - p[0].x)
        return hand == "left" ? cross < 0 : cross > 0
    }

    private static func d(_ a: ImageMath.P, _ b: ImageMath.P) -> Double { hypot(a.x - b.x, a.y - b.y) }
}

/// Held still, the palm-side grace and the gap between kept frames, per capture.
final class PalmPace {
    private var last: ImageMath.P?
    private var lastUs: Int64 = 0
    private var steadySinceUs: Int64 = 0
    private var keptUs: Int64 = Int64.min / 2
    private var sideFirstUs: Int64?
    private var sideOff = false

    func resetHand() { last = nil; keptUs = Int64.min / 2; sideFirstUs = nil; sideOff = false }
    func lost() { last = nil }

    func steady(_ p: [ImageMath.P], _ tUs: Int64) -> Bool {
        let c = PalmGate.centre(p)
        let width = PalmGate.palmWidth(p)
        let dt = tUs - lastUs
        if let prev = last, dt > 0, width > 0 {
            let speed = hypot(c.x - prev.x, c.y - prev.y) / width / (Double(dt) / 1e6)
            if speed > PalmGate.maxSpeed { steadySinceUs = tUs }
        } else {
            steadySinceUs = tUs
        }
        last = c
        lastUs = tUs
        return tUs - steadySinceUs >= PalmGate.settleUs
    }

    func palmSide(_ p: [ImageMath.P], _ hand: String, _ tUs: Int64, enrol: Bool) -> Bool {
        if sideOff || hand.isEmpty || PalmGate.palmSide(p, hand) { sideFirstUs = nil; return true }
        let first = sideFirstUs ?? tUs
        sideFirstUs = first
        if tUs - first > (enrol ? PalmGate.palmSideGraceEnrolUs : PalmGate.palmSideGracePayUs) { sideOff = true; return true }
        return false
    }

    func due(_ tUs: Int64) -> Bool { tUs - keptUs >= PalmGate.gapUs }
    func keep(_ tUs: Int64) { keptUs = tUs }
}
