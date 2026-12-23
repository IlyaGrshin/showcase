import CoreImage
import Foundation

/// A touch designed in After Effects: a ring (ellipse 1 minus ellipse 2) of frosted glass, the screen blurred inside
/// it, a light tint of 16–36% on top. Sizes are diameters in points; times are ticks (120 a second), eased as After Effects eases a key with zero speed: the segment from key a
/// to key b is cubic-bezier(a.out, 0, 1 − b.in, 1), influences as fractions.
enum TouchPreset {
    struct Key { var t: Double; var v: Double; var i: Double; var o: Double }

    /// A tap: in from a circle (ellipse 1 grows past ellipse 2), wide ring, pressed down to a small one by tick
    /// 80 — the moment of the touch —, then both edges run out to 160 pt while the tint fades: the ring thins away.
    static let tapOuter = [Key(t: 0, v: 53, i: 1 / 3, o: 1 / 3), Key(t: 40, v: 160, i: 1, o: 1 / 3), Key(t: 50, v: 160, i: 1, o: 1 / 3),
                           Key(t: 80, v: 99, i: 1, o: 1 / 3), Key(t: 140, v: 160, i: 1, o: 1 / 3)]
    static let tapInner = [Key(t: 0, v: 88, i: 1 / 3, o: 1 / 3), Key(t: 40, v: 104, i: 1, o: 1 / 3), Key(t: 50, v: 104, i: 1, o: 1 / 3),
                           Key(t: 80, v: 64, i: 1, o: 1 / 3), Key(t: 140, v: 160, i: 1, o: 1 / 3)]
    static let tapOpacity = [Key(t: -14, v: 16, i: 1 / 6, o: 1 / 6), Key(t: 42, v: 24, i: 1 / 6, o: 1 / 6),
                             Key(t: 80.5, v: 36, i: 1 / 6, o: 1), Key(t: 140, v: 0, i: 1 / 3, o: 1 / 6)]
    static let tapTouch = 80.0

    /// A softer tap (in the same ticks): the same entrance, pressed deeper (80/47 pt), then a small ring that grows a little
    /// (to 120/98 pt) and melts away instead of running out to 160 pt. `touches.preset: "renders"`.
    static let rendersOuter = [Key(t: 0, v: 53, i: 1 / 3, o: 1 / 3), Key(t: 40, v: 160, i: 1, o: 1 / 3), Key(t: 50, v: 160, i: 1, o: 1 / 3),
                               Key(t: 80, v: 80, i: 1, o: 1 / 3), Key(t: 88, v: 80, i: 1, o: 0.5), Key(t: 152, v: 120, i: 0.3, o: 1 / 3)]
    static let rendersInner = [Key(t: 0, v: 88, i: 1 / 3, o: 1 / 3), Key(t: 40, v: 92, i: 1, o: 1 / 3), Key(t: 50, v: 92, i: 1, o: 1 / 3),
                               Key(t: 80, v: 47, i: 1, o: 1 / 3), Key(t: 88, v: 47, i: 1, o: 0.5), Key(t: 152, v: 98, i: 0.3, o: 1 / 3)]
    static let rendersOpacity = [Key(t: -14, v: 16, i: 1 / 6, o: 1 / 6), Key(t: 42, v: 24, i: 1 / 6, o: 1 / 6), Key(t: 80.5, v: 36, i: 1 / 6, o: 1),
                                 Key(t: 94, v: 36, i: 1 / 6, o: 0.6), Key(t: 152, v: 0, i: 0.2, o: 1 / 6)]

    /// A press, drag or swipe: the same entrance, then down to a solid 28 pt dot by tick 128 — the
    /// touch —, breathing 28 → 32 → 24 → 32 while held, and released into the same thinning ring from tick 1116.
    static let holdOuter = [Key(t: 0, v: 53, i: 1 / 3, o: 1 / 3), Key(t: 40, v: 160, i: 1, o: 1 / 3), Key(t: 50, v: 160, i: 1, o: 1 / 3),
                            Key(t: 128, v: 28, i: 1, o: 1 / 3), Key(t: 188, v: 32, i: 1, o: 0.4496), Key(t: 336, v: 24, i: 0.238, o: 0.1686),
                            Key(t: 1116, v: 32, i: 0.9555, o: 1 / 3), Key(t: 1192, v: 160, i: 1, o: 1 / 6)]
    static let holdInner = [Key(t: 0, v: 88, i: 1 / 3, o: 1 / 3), Key(t: 40, v: 104, i: 1, o: 1 / 3), Key(t: 50, v: 104, i: 1, o: 1 / 3),
                            Key(t: 128, v: 0, i: 1, o: 1 / 3), Key(t: 1116, v: 0, i: 1, o: 1 / 3), Key(t: 1192, v: 160, i: 1, o: 1 / 6)]
    static let holdOpacity = [Key(t: -14, v: 16, i: 1 / 6, o: 1 / 6), Key(t: 42, v: 24, i: 1 / 6, o: 1 / 6), Key(t: 128.5, v: 36, i: 1 / 6, o: 1),
                              Key(t: 1116.5, v: 36, i: 1 / 6, o: 1), Key(t: 1192, v: 0, i: 1 / 3, o: 1 / 6)]
    static let holdTouch = 128.0
    static let holdRelease = 1116.0
    /// The held part's own motion (28 → 32 → 24) takes 208 ticks; a longer hold stretches only what follows.
    static let holdBreath = 208.0
    static let ticksPerSecond = 120.0

    /// cubic-bezier(x1, 0, x2, 1) at x.
    static func ease(_ x: Double, _ x1: Double, _ x2: Double) -> Double {
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }
        func bx(_ s: Double) -> Double { 3 * (1 - s) * (1 - s) * s * x1 + 3 * (1 - s) * s * s * x2 + s * s * s }
        func by(_ s: Double) -> Double { 3 * (1 - s) * s * s + s * s * s }
        var lo = 0.0, hi = 1.0, s = x
        for _ in 0..<40 {
            s = (lo + hi) / 2
            if bx(s) < x { lo = s } else { hi = s }
        }
        return by(s)
    }

    static func value(_ keys: [Key], at t: Double) -> Double {
        guard let first = keys.first, let last = keys.last else { return 0 }
        if t <= first.t { return first.v }
        if t >= last.t { return last.v }
        let b = keys.firstIndex { $0.t > t }!
        let (k0, k1) = (keys[b - 1], keys[b])
        return k0.v + (k1.v - k0.v) * ease((t - k0.t) / (k1.t - k0.t), k0.o, 1 - k1.i)
    }

    /// The same keys followed by a spring instead of After Effects' eases: from each key the spring heads for the
    /// next one's value with a response of 0.9 of the segment (so it lands about when the key does), keeping its
    /// velocity across keys where the eases stop at every one. Sampled every quarter tick, once per track.
    final class Spring {
        let start: Double
        let samples: [Double]
        static let step = 0.25

        init(_ keys: [Key], damping: Double) {
            start = keys.first?.t ?? 0
            var x = keys.first?.v ?? 0, v = 0.0
            var samples = [x]
            guard keys.count > 1 else { self.samples = samples; return }
            let end = keys.last!.t + (keys.last!.t - keys[keys.count - 2].t)  // room to settle past the last key
            var t = start, segment = 0
            while t < end {
                while segment < keys.count - 2 && t >= keys[segment + 1].t { segment += 1 }
                let target = t >= keys.last!.t ? keys.last!.v : keys[segment + 1].v
                let length = keys[segment + 1].t - keys[segment].t
                let omega = 2 * Double.pi / max(1, length * 0.9)
                for _ in 0..<4 {  // substeps: a stiff spring over a quarter tick
                    let h = Spring.step / 4
                    v += (omega * omega * (target - x) - 2 * damping * omega * v) * h
                    x += v * h
                }
                t += Spring.step
                samples.append(x)
            }
            self.samples = samples
        }

        func value(at t: Double) -> Double {
            let f = (t - start) / Spring.step
            if f <= 0 { return samples[0] }
            let i = Int(f)
            if i >= samples.count - 1 { return samples[samples.count - 1] }
            return samples[i] + (samples[i + 1] - samples[i]) * (f - Double(i))
        }
    }
}

/// The rings over the screen at a moment of the take, from the touch log.
struct TouchOverlay {
    struct Ring { var center: CGPoint; var outer: Double; var inner: Double; var tint: Double }
    private struct Touch {
        var hold: Bool
        var down: Double, up: Double
        var path: [(t: Double, x: Double, y: Double)]
    }

    private let touches: [Touch]
    private let style: Scene.Touches
    private let tapSprings: (TouchPreset.Spring, TouchPreset.Spring, TouchPreset.Spring)
    private let tapKeys: ([TouchPreset.Key], [TouchPreset.Key], [TouchPreset.Key])
    private let holdSprings: (TouchPreset.Spring, TouchPreset.Spring, TouchPreset.Spring)

    init(plan: TakePlan, scene: Scene) {
        style = scene.touches
        let d = scene.touches.damping
        // Opacity critically damped: a tint overshooting reads as a flicker.
        let renders = scene.touches.preset == "renders"
        tapKeys = renders ? (TouchPreset.rendersOuter, TouchPreset.rendersInner, TouchPreset.rendersOpacity)
                          : (TouchPreset.tapOuter, TouchPreset.tapInner, TouchPreset.tapOpacity)
        tapSprings = (.init(tapKeys.0, damping: d), .init(tapKeys.1, damping: d), .init(tapKeys.2, damping: 1))
        holdSprings = (.init(TouchPreset.holdOuter, damping: d), .init(TouchPreset.holdInner, damping: d), .init(TouchPreset.holdOpacity, damping: 1))
        // One touch per began…ended run of a touch id: UIKit reuses a UITouch's address for later touches.
        var open: [String: [TouchEvent]] = [:]
        var spans: [Touch] = []
        for e in plan.events.sorted(by: { $0.t < $1.t }) {
            if e.phase == "began" { open[e.id] = [e]; continue }
            guard open[e.id] != nil else { continue }
            open[e.id]!.append(e)
            if e.phase == "ended" || e.phase == "cancelled", let events = open.removeValue(forKey: e.id) {
                spans.append(Touch(hold: false, down: events[0].t, up: e.t, path: events.map { ($0.t, $0.x, $0.y) }))
            }
        }
        spans.sort { $0.down < $1.down }
        // A tap step gets the tap; presses, drags and swipes the hold. Without a matching step (a scene edited
        // after the take), a touch that lasted or moved is a hold.
        touches = spans.enumerated().map { i, touch in
            var touch = touch
            if spans.count == plan.touchSteps.count {
                touch.hold = plan.touchSteps[i].tap == nil
            } else {
                let moved = touch.path.map { hypot($0.x - touch.path[0].x, $0.y - touch.path[0].y) }.max() ?? 0
                touch.hold = touch.up - touch.down > 0.45 || moved > 10
            }
            return touch
        }
    }

    private func position(_ touch: Touch, at u: Double) -> CGPoint {
        guard let first = touch.path.first else { return .zero }
        if u <= first.t { return CGPoint(x: first.x, y: first.y) }
        guard let after = touch.path.firstIndex(where: { $0.t > u }) else {
            return CGPoint(x: touch.path.last!.x, y: touch.path.last!.y)
        }
        let (a, b) = (touch.path[after - 1], touch.path[after])
        let f = (u - a.t) / max(1e-6, b.t - a.t)
        return CGPoint(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)
    }

    /// Rings at host uptime u, in screen points.
    func rings(at u: Double) -> [Ring] {
        let rate = TouchPreset.ticksPerSecond * style.speed
        var result: [Ring] = []
        for touch in touches {
            let tick: Double
            let (outer, inner, opacity): ([TouchPreset.Key], [TouchPreset.Key], [TouchPreset.Key])
            if touch.hold {
                (outer, inner, opacity) = (TouchPreset.holdOuter, TouchPreset.holdInner, TouchPreset.holdOpacity)
                let held = (touch.up - touch.down) * rate
                if u < touch.down {
                    tick = TouchPreset.holdTouch + (u - touch.down) * rate
                } else if u < touch.up {
                    // The breath plays in its own time; a hold longer than it stretches the rest, a shorter one
                    // squeezes the whole held stretch.
                    let since = (u - touch.down) * rate
                    let span = TouchPreset.holdRelease - TouchPreset.holdTouch
                    if held <= TouchPreset.holdBreath {
                        tick = TouchPreset.holdTouch + since / held * span
                    } else if since < TouchPreset.holdBreath {
                        tick = TouchPreset.holdTouch + since
                    } else {
                        let rest = (since - TouchPreset.holdBreath) / (held - TouchPreset.holdBreath)
                        tick = TouchPreset.holdTouch + TouchPreset.holdBreath + rest * (span - TouchPreset.holdBreath)
                    }
                } else {
                    tick = TouchPreset.holdRelease + (u - touch.up) * rate
                }
            } else {
                (outer, inner, opacity) = tapKeys
                // Pressed while the finger is down (a menu item needs ~0.3 s to show its highlight), released
                // when it lifts.
                if u < touch.down {
                    tick = TouchPreset.tapTouch + (u - touch.down) * rate
                } else if u < touch.up {
                    tick = TouchPreset.tapTouch
                } else {
                    tick = TouchPreset.tapTouch + (u - touch.up) * rate
                }
            }
            guard tick >= 0, tick <= (outer.last?.t ?? 0) + (style.curve == "spring" ? 30 : 0) else { continue }
            let o: Double, i: Double, a: Double
            if style.curve == "spring" {
                let springs = touch.hold ? holdSprings : tapSprings
                (o, i, a) = (springs.0.value(at: tick), springs.1.value(at: tick), springs.2.value(at: tick))
            } else {
                (o, i, a) = (TouchPreset.value(outer, at: tick), TouchPreset.value(inner, at: tick), TouchPreset.value(opacity, at: tick))
            }
            guard o > i + 0.05, a > 0.1 else { continue }
            result.append(Ring(center: position(touch, at: u), outer: o * style.scale, inner: max(0, i) * style.scale,
                               tint: min(1, a / 100 * style.opacity)))
        }
        return result
    }

    /// The composed frame with the rings drawn over everything (the phone's frame and the background too, where a
    /// ring reaches past the screen): inside each, what's under it blurred under the tint. `place` maps a screen point
    /// to the frame's coordinates (bottom-left origin), `pointScale` is the frame's pixels per screen point.
    func apply(to image: CIImage, at u: Double, place: (CGPoint) -> CGPoint, pointScale k: Double) -> CIImage {
        let rings = rings(at: u)
        guard !rings.isEmpty else { return image }
        let extent = image.extent
        let tint = Self.color(style.color ?? "FFFFFF")
        // Core Image only blurs what the rings' boxes need.
        let blurred = image.clampedToExtent().applyingGaussianBlur(sigma: style.blur * k)
        var result = image
        for ring in rings {
            let p = place(ring.center)
            let center = CIVector(x: p.x, y: p.y)
            let ro = ring.outer / 2 * k, ri = ring.inner / 2 * k
            // Antialiased edges: one pixel of falloff on either side of each circle.
            let outerDisc = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": center, "inputRadius0": max(0, ro - 0.5), "inputRadius1": ro + 0.5,
                "inputColor0": CIColor.white, "inputColor1": CIColor.clear])!.outputImage!
            let innerHole = CIFilter(name: "CIRadialGradient", parameters: [
                "inputCenter": center, "inputRadius0": max(0, ri - 0.5), "inputRadius1": ri + 0.5,
                "inputColor0": CIColor.clear, "inputColor1": CIColor.white])!.outputImage!
            let box = CGRect(x: p.x - ro - 2, y: p.y - ro - 2, width: 2 * ro + 4, height: 2 * ro + 4).intersection(extent)
            guard !box.isEmpty else { continue }
            let mask = (ri > 0 ? outerDisc.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: innerHole]) : outerDisc)
                .cropped(to: box)
            let glass = CIImage(color: CIColor(red: tint.red, green: tint.green, blue: tint.blue, alpha: ring.tint)).cropped(to: box)
                .composited(over: blurred.cropped(to: box))
            result = glass.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: result, kCIInputMaskImageKey: mask])
        }
        return result.cropped(to: extent)
    }

    static func color(_ hex: String) -> CIColor {
        var value: UInt64 = 0
        Scanner(string: hex.replacingOccurrences(of: "#", with: "")).scanHexInt64(&value)
        return CIColor(red: Double((value >> 16) & 0xFF) / 255, green: Double((value >> 8) & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}
