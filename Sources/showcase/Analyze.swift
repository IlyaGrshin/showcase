import AVFoundation
import CoreVideo
import Foundation

/// A low-resolution luma copy of every captured frame: enough to find motion, touch onsets and static stretches.
struct Thumbnails {
    var times: [Double] = []
    var frames: [[UInt8]] = []
    var width = 0
    var height = 0
    var duration: Double = 0

    /// Decodes at full size (scaling in the decoder was the slow part) and samples the luma plane on a grid;
    /// the result is cached next to the capture, so re-renders skip it.
    static func load(_ url: URL, width: Int = 96) async throws -> Thumbnails {
        let cache = url.deletingPathExtension().appendingPathExtension("thumbs")
        if let cached = try? Data(contentsOf: cache), let result = Thumbnails(cached) { return result }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw ShellError(description: "\(url.path) has no video") }
        let size = try await track.load(.naturalSize)
        let height = Int((Double(width) * size.height / size.width).rounded())
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        reader.startReading()
        var result = Thumbnails(width: width, height: height)
        result.duration = try await asset.load(.duration).seconds
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let pw = CVPixelBufferGetWidthOfPlane(buffer, 0), ph = CVPixelBufferGetHeightOfPlane(buffer, 0)
            var luma = [UInt8](repeating: 0, count: width * height)
            for y in 0..<height {
                let row = base + min(ph - 1, y * ph / height) * stride
                for x in 0..<width { luma[y * width + x] = row[min(pw - 1, x * pw / width)] }
            }
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            result.times.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds)
            result.frames.append(luma)
        }
        guard reader.status == .completed, !result.times.isEmpty else {
            throw ShellError(description: "\(url.path) can't be read to its end (\(reader.error?.localizedDescription ?? "no frames"))")
        }
        try? result.serialized().write(to: cache)
        return result
    }

    private init?(_ data: Data) {
        guard data.count > 32 else { return nil }
        var offset = 0
        func read<T>(_: T.Type) -> T {
            defer { offset += MemoryLayout<T>.size }
            return data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) }
        }
        width = Int(read(Int64.self)); height = Int(read(Int64.self)); duration = read(Double.self)
        let count = Int(read(Int64.self))
        guard data.count == 32 + count * (8 + width * height) else { return nil }
        for _ in 0..<count {
            times.append(read(Double.self))
            frames.append([UInt8](data[offset..<offset + width * height]))
            offset += width * height
        }
    }

    init(width: Int, height: Int) { self.width = width; self.height = height }

    private func serialized() -> Data {
        var data = Data()
        func put<T>(_ v: T) { withUnsafeBytes(of: v) { data.append(contentsOf: $0) } }
        put(Int64(width)); put(Int64(height)); put(duration); put(Int64(times.count))
        for (t, f) in zip(times, frames) { put(t); data.append(contentsOf: f) }
        return data
    }

    /// The frames a screen refreshing every `interval` would have shown. A slowed take holds each change spread over many
    /// slight ones: judged one by one they all but vanish, so motion is looked for between these instead.
    func sampled(every interval: Double) -> Thumbnails {
        var result = Thumbnails(width: width, height: height)
        result.duration = duration
        for (t, frame) in zip(times, frames) where result.times.last.map({ t - $0 >= interval }) ?? true {
            result.times.append(t)
            result.frames.append(frame)
        }
        return result
    }

    /// The frame on screen at a time: the latest one at or before it (the capture only writes changes).
    func index(at time: Double) -> Int {
        var lo = 0, hi = times.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if times[mid] <= time { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// Mean absolute luma difference between two frames.
    func difference(_ i: Int, _ j: Int) -> Double {
        let a = frames[i], b = frames[j]
        var sum = 0
        for k in 0..<a.count { sum += abs(Int(a[k]) - Int(b[k])) }
        return Double(sum) / Double(max(1, a.count))
    }

    /// Whether frame j is frame i moved sideways or up and down (a scroll): the best shift within ±30 cells leaves
    /// less than a third of their difference. Frame rate conversion makes good in-between frames of such motion;
    /// of a menu closing over a morphing list it made smears.
    func isShift(_ i: Int, _ j: Int) -> Bool {
        let whole = difference(i, j)
        guard whole > 0.5 else { return true }
        let a = frames[i], b = frames[j]
        func residual(dx: Int, dy: Int) -> Double {
            var sum = 0, count = 0
            for y in max(0, -dy)..<min(height, height - dy) {
                for x in max(0, -dx)..<min(width, width - dx) {
                    sum += abs(Int(a[y * width + x]) - Int(b[(y + dy) * width + x + dx])); count += 1
                }
            }
            return Double(sum) / Double(max(1, count))
        }
        var best = whole
        for dy in -30...30 where dy != 0 { best = min(best, residual(dx: 0, dy: dy)) }
        for dx in -20...20 where dx != 0 { best = min(best, residual(dx: dx, dy: 0)) }
        return best < whole / 3
    }

    /// Mean absolute difference between frame i and i-1 inside a rect of normalized coordinates.
    func change(_ i: Int, in rect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> Double {
        guard i > 0 else { return 0 }
        let x0 = Int(rect.minX * Double(width)), x1 = max(x0 + 1, Int(rect.maxX * Double(width)))
        let y0 = Int(rect.minY * Double(height)), y1 = max(y0 + 1, Int(rect.maxY * Double(height)))
        let a = frames[i], b = frames[i - 1]
        var sum = 0
        for y in max(0, y0)..<min(height, y1) { for x in max(0, x0)..<min(width, x1) {
            sum += abs(Int(a[y * width + x]) - Int(b[y * width + x]))
        } }
        return Double(sum) / Double(max(1, (min(height, y1) - max(0, y0)) * (min(width, x1) - max(0, x0))))
    }
}

/// Maps the touch log (host uptime) onto the video and plans the cut.
struct Timeline {
    /// A kept stretch of the capture, played at `rate` (its output length is its source length / rate).
    struct Segment {
        var start: Double; var end: Double; var rate: Double = 1
        /// Slowed content drawn at a lower rate than the capture gets in-between frames (VideoToolbox).
        var interpolate = false
    }
    /// video time = uptime + offset
    var offset: Double
    var segments: [Segment]
    var duration: Double { segments.reduce(0) { $0 + ($1.end - $1.start) / $1.rate } }

    /// Output time of a source (video) time; nil past the end. A time in a removed stretch maps to where the cut is.
    func output(_ source: Double) -> Double? {
        var cursor = 0.0
        for s in segments {
            if source < s.start { return cursor }
            if source <= s.end { return cursor + (source - s.start) / s.rate }
            cursor += (s.end - s.start) / s.rate
        }
        return nil
    }

    func source(_ output: Double) -> Double {
        var cursor = 0.0
        for s in segments {
            let length = (s.end - s.start) / s.rate
            if output < cursor + length { return s.start + (output - cursor) * s.rate }
            cursor += length
        }
        return segments.last?.end ?? 0
    }

    /// Playback rate at a source time (1 outside the kept stretches).
    func rate(at source: Double) -> Double { segment(at: source)?.rate ?? 1 }

    func segment(at source: Double) -> Segment? { segments.first { source >= $0.start && source <= $0.end } }
}

struct TouchSpan {
    var start: Double
    var end: Double
    var point: (Double, Double)
    /// Worked out from the commands: the app didn't see it, so no marker shows in the capture.
    var isEstimated = false
}

/// Pairs each touch's began with its ended/cancelled, in host uptime.
func touchSpans(_ events: [TouchEvent]) -> [TouchSpan] {
    var open: [String: TouchEvent] = [:]
    var spans: [TouchSpan] = []
    for e in events {
        if e.phase == "began" { open[e.id] = e }
        else if e.phase == "ended" || e.phase == "cancelled", let b = open.removeValue(forKey: e.id) {
            spans.append(TouchSpan(start: b.t, end: e.t, point: (b.x, b.y), isEstimated: b.id.hasPrefix("estimated-")))
        }
    }
    return spans.sorted { $0.start < $1.start }
}

/// Moves the touches worked out from the commands (up to 0.3 s off: Xcode's calls start unevenly) to the screen's first
/// reaction near them, if it stood still before. `start`: the uptime of the capture's time zero.
func alignEstimated(_ events: inout [TouchEvent], _ motion: Thumbnails, start: Double) {
    let steps = Dictionary(grouping: events.indices.filter { events[$0].id.hasPrefix("estimated-") }) { events[$0].id.split(separator: "-")[1] }
    let changes = motion.times.indices.dropFirst().filter { motion.change($0) > 0.1 }.map { motion.times[$0] }
    for indices in steps.values {
        let planned = indices.map { events[$0].t }.min()! - start
        let reaction = changes.indices.first { i in
            abs(changes[i] - planned) < 0.35 && (i == 0 || changes[i] - changes[i - 1] > 0.15)
        }
        // An app answers a frame or two after the finger.
        guard let reaction else { continue }
        for i in indices { events[i].t += changes[reaction] - 0.03 - planned }
    }
    events.sort { $0.t < $1.t }
}

/// A frame the capture held too long while things were moving (the simulator dropped frames, or the app hitched).
struct Stutter: Codable {
    /// Output time and how long the frame stayed on screen in the output, in milliseconds.
    var at: Double
    var ms: Double
    /// The capture itself was smooth: a slow motion stretched content the app drew at a lower rate (e.g. 60 Hz),
    /// so frames repeat. Another take won't help.
    var slowMotion: Bool = false
}

/// Everything known about a take before rendering: shared by `record` (to judge a take) and `render`.
struct TakePlan {
    var take: TakeInfo
    var spans: [TouchSpan]
    /// The fingers' logged positions (down, moves, up), in host uptime.
    var events: [TouchEvent]
    var thumbs: Thumbnails
    /// `thumbs` at the display's rate in the app's time: what stutters and still stretches are looked for in.
    var motion: Thumbnails
    /// The app's screen in points, in its own orientation; `turn` brings the captured frames to it.
    var screenPoints: CGSize
    var turn: Turn = .none
    /// The capture in pixels, turned.
    var screenPixels: CGSize = .zero
    var timeline: Timeline
    var touchSteps: [Scene.Step]
    var typingSteps: [Scene.Step]
    /// Each typing step's first and last character, in host uptime.
    var typeSpans: [(start: Double, end: Double)]
    var tiltSteps: [Scene.Step] = []
    /// Each tilt step's start and end, in host uptime.
    var tiltSpans: [(start: Double, end: Double)] = []
    /// The phone's pose as the fake CoreMotion reported it (host uptime, pitch and roll in degrees), for the 3D phone.
    var poses: [(t: Double, pitch: Double, roll: Double)] = []
    var stutters: [Stutter]
    /// Mean luma difference between the last output frame and the first (what the loop crossfade hides).
    var loopDifference: Double
    /// Each captured frame's time with the simulator's jitter taken out (see `dejitter`); frames are picked by it.
    var frameTimes: [Double] = []
    /// Frames that bring new content on the screen's main cadence (what a smoothed frame is made between).
    var cadence: [Bool] = []

    /// Host seconds of the capture for one of the plan's.
    var slowdown: Double { take.slowdown ?? 1 }

    static func make(scene: Scene, take directory: URL) async throws -> TakePlan {
        let capture = directory.appendingPathComponent("capture.mp4")
        var take = try JSONDecoder().decode(TakeInfo.self, from: Data(contentsOf: directory.appendingPathComponent("take.json")))
        var events = loadTouches(directory.appendingPathComponent("touches.jsonl")).filter {
            // Only this take's touches: the app may outlive the recording and log more.
            $0.t >= take.recordingStartedUptime - 0.5 && $0.t <= take.synthesizeEndUptime + 0.5
        }.sorted { $0.t < $1.t }
        var thumbs = try await Thumbnails.load(capture)
        // A take recorded with the app's time slowed (`device.slowdown`) is read in the app's time from here on: the
        // capture's and the touches' host times divided by the slowdown, so the timeline, the touches, the stutter
        // checks and the smoothing all see the motion at the speed it will play.
        let slowdown = take.slowdown ?? 1
        if slowdown > 1 {
            take.recordingStartedUptime /= slowdown
            take.synthesizeStartUptime /= slowdown
            take.synthesizeEndUptime /= slowdown
            events = events.map { var e = $0; e.t /= slowdown; return e }
            thumbs.times = thumbs.times.map { $0 / slowdown }
            thumbs.duration /= slowdown
        }
        guard let track = try await AVURLAsset(url: capture).loadTracks(withMediaType: .video).first else { throw ShellError(description: "\(capture.path) has no video") }
        let size = try await track.load(.naturalSize)
        // Older takes don't say: a 3x portrait phone's.
        let points = take.screenPoints ?? [(size.width / 3).rounded(), (size.height / 3).rounded()]
        let screenPoints = CGSize(width: points[0], height: points[1])
        let turn = Turn(orientation: take.orientation, points: screenPoints, capture: size)
        let motion = slowdown > 1 ? thumbs.sampled(every: 1.0 / 65) : thumbs
        if take.capture == "framebuffer" { alignEstimated(&events, motion, start: take.recordingStartedUptime) }
        let spans = touchSpans(events)
        let typeStarts = events.filter { $0.phase == "type-began" }.map(\.t)
        let typeEnds = events.filter { $0.phase == "type-ended" }.map(\.t)
        let typeSpans = zip(typeStarts, typeEnds).map { (start: $0, end: $1) }
        var plan = TakePlan(take: take, spans: spans, events: events.filter { ["began", "moved", "ended", "cancelled"].contains($0.phase) }, thumbs: thumbs, motion: motion, screenPoints: screenPoints, turn: turn, screenPixels: turn.size(size),
                            timeline: Timeline(offset: 0, segments: []), touchSteps: scene.steps.flatMap { Array(repeating: $0, count: $0.touchCount) },
                            typingSteps: scene.steps.filter(\.isTyping), typeSpans: typeSpans, stutters: [], loopDifference: 0)
        plan.tiltSteps = scene.steps.filter(\.isTilting)
        plan.tiltSpans = zip(events.filter { $0.phase == "tilt-began" }.map(\.t), events.filter { $0.phase == "tilt-ended" }.map(\.t))
            .map { (start: $0, end: $1) }
        plan.poses = events.filter { $0.phase == "pose" }.map { (t: $0.t, pitch: $0.x, roll: $0.y) }
        plan.timeline = planTimeline(take: take, spans: spans, thumbs: thumbs, motion: motion, screenPoints: screenPoints, turn: turn, video: scene.video,
                                     holds: plan.tiltSpans, action: actionSpan(scene.steps, take: take, timed: spans.map { ($0.start, $0.end) } + typeSpans.map { ($0.start, $0.end) } + plan.tiltSpans.map { ($0.start, $0.end) }))
        plan.applySpeed(scene.video.speed)
        plan.stutters = (plan.findStutters() + plan.findFreezes() + plan.findInputStalls()).sorted { $0.at < $1.at }
        // A slowed take keeps the capture's own times: their jitter is already divided by the slowdown, and the
        // fit, whose window and ±20 ms limit are in the app's time (8× wider in the host's at 8×), glued frames
        // of a wave animation together — measured with a marker animated beside it, the wave stood still for its
        // first ~5 output frames and stepped ±11% a frame instead of ±5% (raw, at 8×).
        if slowdown > 1 {
            (plan.frameTimes, plan.cadence) = (thumbs.times, thumbs.times.map { _ in true })
        } else {
            (plan.frameTimes, plan.cadence) = dejitter(thumbs)
        }
        let last = thumbs.index(at: plan.timeline.segments.last!.end), first = thumbs.index(at: plan.timeline.segments[0].start)
        plan.loopDifference = thumbs.difference(last, first)
        if scene.video.loopCrossfade > 0, plan.loopDifference > Self.loopTolerance {
            log("Note: the scene ends on another screen than it starts on (\(plan.loopDifference.fixed(0))/255 apart), so the loop's crossfade will show: bring it back with a last step, or set loopCrossfade to 0")
        }
        return plan
    }

    /// Mean luma difference (of 255) the loop's crossfade hides well.
    static let loopTolerance = 12.0

    /// The phone's pose (degrees) at a host uptime: the logged samples linearly in between, at rest before the first.
    func pose(at t: Double) -> (pitch: Double, roll: Double) {
        guard let first = poses.first else { return (0, 0) }
        if t <= first.t { return (first.pitch, first.roll) }
        guard let next = poses.firstIndex(where: { $0.t > t }) else { return (poses.last!.pitch, poses.last!.roll) }
        let a = poses[next - 1], b = poses[next]
        let f = (t - a.t) / max(b.t - a.t, 1e-6)
        return (a.pitch + (b.pitch - a.pitch) * f, a.roll + (b.roll - a.roll) * f)
    }

    /// Host uptime of a step anchor: "<id>" is its (first) touch-down, "<id>.end" its last touch-up.
    func anchorUptime(_ at: String) -> Double? {
        let isEnd = at.hasSuffix(".end")
        let id = isEnd ? String(at.dropLast(4)) : at
        if let first = touchSteps.firstIndex(where: { $0.id == id }), let last = touchSteps.lastIndex(where: { $0.id == id }), last < spans.count {
            return isEnd ? spans[first...last].map(\.end).max() : spans[first].start
        }
        if let index = typingSteps.firstIndex(where: { $0.id == id }), index < typeSpans.count {
            return isEnd ? typeSpans[index].end : typeSpans[index].start
        }
        if let index = tiltSteps.firstIndex(where: { $0.id == id }), index < tiltSpans.count {
            return isEnd ? tiltSpans[index].end : tiltSpans[index].start
        }
        return nil
    }

    /// Output time of an anchor: "start", "end", or a step's.
    func anchorOutput(_ at: String) -> Double? {
        if at == "start" { return 0 }
        if at == "end" { return timeline.duration }
        guard let uptimeValue = anchorUptime(at) else { return nil }
        return outputTime(uptimeValue)
    }

    func outputTime(_ uptimeValue: Double) -> Double {
        let source = uptimeValue + timeline.offset
        return timeline.output(source) ?? (source < timeline.segments[0].start ? 0 : timeline.duration)
    }

    /// Splits the kept stretches where a speed applies. Ramps are approximated by eight steps each, eased in
    /// log rate, so a slow motion settles in instead of switching.
    mutating func applySpeed(_ speeds: [Scene.Speed]) {
        struct Range { var start: Double; var end: Double; var rate: Double; var ramp: Double; var interpolate: Bool }
        let ranges: [Range] = speeds.compactMap { speed in
            guard speed.rate > 0, speed.duration > 0 else { return nil }
            let at: Double
            if speed.at == "start" { at = timeline.segments[0].start }
            else if let u = anchorUptime(speed.at) { at = u + timeline.offset }
            else { log("Warning: speed anchor \(speed.at) matches no touch step"); return nil }
            return Range(start: at + speed.offset, end: at + speed.offset + speed.duration, rate: speed.rate,
                         ramp: min(speed.ramp, speed.duration / 2), interpolate: speed.interpolate && speed.rate < 1)
        }
        guard !ranges.isEmpty else { return }
        func rate(_ t: Double) -> Double {
            var r = 1.0
            for range in ranges where t > range.start && t < range.end {
                let edge = min(t - range.start, range.end - t)
                let e = range.ramp > 0 ? smootherstep(edge / range.ramp) : 1
                r *= exp(log(range.rate) * e)
            }
            return r
        }
        var cuts: [Double] = []
        for range in ranges {
            cuts += [range.start, range.end]
            if range.ramp > 0 {
                for k in 1..<8 {
                    cuts += [range.start + range.ramp * Double(k) / 8, range.end - range.ramp * Double(k) / 8]
                }
            }
        }
        var result: [Timeline.Segment] = []
        for segment in timeline.segments {
            let inner = cuts.filter { $0 > segment.start && $0 < segment.end }.sorted()
            var bounds = [segment.start] + inner + [segment.end]
            bounds = bounds.enumerated().filter { $0.offset == 0 || $0.element > bounds[$0.offset - 1] }.map(\.element)
            for (a, b) in zip(bounds, bounds.dropFirst()) {
                let rawRate = rate((a + b) / 2)
                let r = abs(rawRate - 1) < 0.005 ? 1 : rawRate
                let mid = (a + b) / 2
                let interpolate = r < 1 && ranges.contains { $0.interpolate && mid > $0.start && mid < $0.end }
                if var previous = result.last, previous.end == a, abs(previous.rate - r) < 0.005, previous.interpolate == interpolate {
                    previous.end = b; result[result.count - 1] = previous
                } else {
                    result.append(.init(start: a, end: b, rate: r, interpolate: interpolate))
                }
            }
        }
        timeline.segments = result
    }

    /// The screen standing still for 40–500 ms in the middle of motion: the frames that changed it came within
    /// 30 ms of each other before and after the hole (looser than `findStutters`, whose 20 ms the simulator's
    /// jitter of 8/25 ms broke: a 205 ms freeze after a swipe's release went through as smooth).
    func findFreezes() -> [Stutter] {
        let thumbs = motion
        let t = thumbs.times
        let changed = t.indices.filter { $0 > 0 && thumbs.change($0) > 0.3 }
        guard changed.count > 3 else { return [] }
        // A freeze is a chain of holes (a 205 ms one came as 85 + 120 ms) with motion right before and after it.
        let gaps = (0..<(changed.count - 1)).map { t[changed[$0 + 1]] - t[changed[$0]] }
        var result: [Stutter] = []
        var k = 1
        while k < gaps.count - 1 {
            guard gaps[k] > 0.04, gaps[k] < 0.5 else { k += 1; continue }
            var end = k
            while end + 1 < gaps.count && gaps[end + 1] > 0.04 && gaps[end + 1] < 0.5 { end += 1 }
            let (from, to) = (changed[k], changed[end + 1])
            // Frozen means the motion itself stood still: where the frames around the hole moved (their busiest
            // tenth of the screen), nothing changes inside it. A Metal view animating elsewhere doesn't count; a
            // scrub's crosshair gliding a few points a frame does (it is that motion, just slight).
            let before = changed[k - 1], after = changed[end + 2 < changed.count ? end + 2 : end + 1]
            let cells = thumbs.width * thumbs.height
            let activity = (0..<cells).map { c in
                abs(Int(thumbs.frames[from][c]) - Int(thumbs.frames[before][c])) + abs(Int(thumbs.frames[after][c]) - Int(thumbs.frames[to][c]))
            }
            let cutoff = max(1, activity.sorted()[cells * 9 / 10])
            let mask = (0..<cells).filter { activity[$0] >= cutoff }
            let inside = (k...end).flatMap { j in (changed[j] + 1)..<changed[j + 1] }  // the holes, not the frames between them
            let still = !inside.contains { i in
                let moved = mask.reduce(0) { $0 + abs(Int(thumbs.frames[i][$1]) - Int(thumbs.frames[i - 1][$1])) }
                return Double(moved) / Double(max(1, mask.count)) > 0.5
            }
            if still, gaps[k - 1] < 0.03, end + 1 < gaps.count, gaps[end + 1] < 0.03, let out = timeline.output(t[from]),
               timeline.segments.contains(where: { t[from] >= $0.start && t[to] <= $0.end }) {
                result.append(Stutter(at: out, ms: (t[to] - t[from]) / timeline.rate(at: t[from]) * 1000))
            }
            k = end + 1
        }
        return result
    }

    /// Touches the app got late: two events of one moving finger more than 80 ms apart (the synthesized finger
    /// moves every 8–17 ms). The screen then stood still and jumped (a swipe once froze for a second), which the
    /// frame check can't see: nothing moved before the jump.
    func findInputStalls() -> [Stutter] {
        var last: [String: TouchEvent] = [:]
        var result: [Stutter] = []
        for e in events.sorted(by: { $0.t < $1.t }) {
            if e.phase != "began", let previous = last[e.id], e.t - previous.t > 0.08,
               hypot(e.x - previous.x, e.y - previous.y) > 10 {  // a held finger starting to move covers a few points
                result.append(Stutter(at: outputTime(previous.t), ms: (e.t - previous.t) * 1000))
            }
            last[e.id] = e.phase == "ended" || e.phase == "cancelled" ? nil : e
        }
        return result
    }

    /// Frames held for more than ~1.5 output frames in the middle of motion: the frames around the hole came at the
    /// display's cadence and changed the screen, so the screen was moving and the capture (or the app) missed frames.
    func findStutters() -> [Stutter] {
        let thumbs = motion
        let t = thumbs.times
        guard t.count > 3 else { return [] }
        var result: [Stutter] = []
        for i in 2..<(t.count - 1) {
            guard let out = timeline.output(t[i - 1]), t[i] <= timeline.segments.last!.end,
                  timeline.segments.contains(where: { t[i - 1] >= $0.start && t[i] <= $0.end }) else { continue }
            let sourceGap = t[i] - t[i - 1]
            // Interpolated slow motion fills the frames the app didn't draw.
            if sourceGap <= 0.026, timeline.segment(at: t[i - 1])?.interpolate == true { continue }
            let gap = sourceGap / timeline.rate(at: t[i - 1])
            guard gap > 0.026, t[i - 1] - t[i - 2] < 0.02, t[i + 1] - t[i] < 0.02,
                  // Small thresholds: a chart rising in one card changes little of the whole screen.
                  thumbs.change(i) > 0.1, thumbs.change(i - 1) > 0.05 else { continue }
            result.append(Stutter(at: out, ms: gap * 1000, slowMotion: sourceGap <= 0.026))
        }
        return result
    }
}

/// The simulator stamps captured frames unevenly: a scroll the app draws at a steady ~60 Hz, 12 px a frame, arrives
/// 2 ms and then 25 ms apart, and picking frames by those stamps made smooth motion judder. Within each run of
/// frames that change the screen (none more than 50 ms apart), every frame's time is replaced by a local linear
/// fit of time against its place in the run (±4 frames): the app's cadence stays, the jitter goes, and no frame
/// moves by more than 20 ms. Frames that change nothing ride with the frame before them.
func dejitter(_ thumbs: Thumbnails) -> (times: [Double], cadence: [Bool]) {
    let t = thumbs.times
    guard t.count > 2 else { return (t, t.map { _ in true }) }
    var result = t
    let content = t.indices.filter { $0 == 0 || thumbs.change($0) > 0.03 }
    var runs: [[Int]] = []
    for i in content {
        if let last = runs.last?.last, t[i] - t[last] < 0.05 { runs[runs.count - 1].append(i) } else { runs.append([i]) }
    }
    let cells = thumbs.width * thumbs.height
    var cadenceFrames = Set<Int>()
    for index in runs.indices where runs[index].count >= 5 {
        // Two things can move at once (a scroll and a Metal view with its own clock): the run's cadence is taken
        // from the frames that change where it moves most, so the other's frames don't scramble the fit.
        let run = runs[index]
        var activity = [Int](repeating: 0, count: cells)
        for i in run where i > 0 {
            let a = thumbs.frames[i], b = thumbs.frames[i - 1]
            for c in 0..<cells { activity[c] += abs(Int(a[c]) - Int(b[c])) }
        }
        let cutoff = activity.sorted()[cells * 9 / 10]
        let mask = (0..<cells).filter { activity[$0] >= max(1, cutoff) }
        let changes = run.map { i -> Double in
            guard i > 0 else { return 0 }
            let a = thumbs.frames[i], b = thumbs.frames[i - 1]
            return Double(mask.reduce(0) { $0 + abs(Int(a[$1]) - Int(b[$1])) }) / Double(max(1, mask.count))
        }
        let moving = changes.filter { $0 > 0.5 }.sorted()
        let typical = moving.isEmpty ? 0 : moving[moving.count / 2]
        let kept = zip(run, changes).filter { $0.1 > typical * 0.3 && $0.1 > 0.5 }.map(\.0)
        if kept.count >= 5 { runs[index] = kept; cadenceFrames.formUnion(kept) } else { cadenceFrames.formUnion(run) }
    }
    for run in runs where run.count >= 5 {
        var fitted: [Double] = []
        for k in run.indices {
            let lo = max(0, k - 4), hi = min(run.count - 1, k + 4)
            let n = Double(hi - lo + 1)
            var sx = 0.0, sy = 0.0, sxx = 0.0, sxy = 0.0
            for j in lo...hi {
                let x = Double(j), y = t[run[j]]
                sx += x; sy += y; sxx += x * x; sxy += x * y
            }
            let slope = (n * sxy - sx * sy) / max(1e-12, n * sxx - sx * sx)
            let value = (sy - slope * sx) / n + slope * Double(k)
            fitted.append(min(t[run[k]] + 0.02, max(t[run[k]] - 0.02, value)))
        }
        for k in fitted.indices.dropFirst() where fitted[k] <= fitted[k - 1] { fitted[k] = fitted[k - 1] + 0.0005 }
        for (k, i) in run.enumerated() { result[i] = fitted[k] }
    }
    // Unchanged frames (and, in a run, frames off its cadence) keep their order just after the frame before them.
    // A small change outside the runs keeps its own time: a Metal view turning on its own while nothing else moves
    // (a card's 3D stone, ~0.005 of the thumbnail a frame) was glued to the last big change, so the video
    // held that frame and the stone froze for up to a second between steps.
    var cadence = [Bool](repeating: false, count: t.count)
    cadence[0] = true
    var previous = result[0]
    let inRun = { (i: Int) in runs.contains { $0.count >= 5 && $0.first! <= i && i <= $0.last! } }
    let isContent = Set(content.filter { i in !inRun(i) || cadenceFrames.contains(i) })
    for i in 1..<t.count {
        if isContent.contains(i) {
            cadence[i] = true
            result[i] = max(result[i], previous + 0.0001)
        } else if thumbs.change(i) > 0, !inRun(i) {
            cadence[i] = true
            result[i] = max(t[i], previous + 0.0001)
        } else {
            result[i] = previous + 0.0001
        }
        previous = result[i]
    }
    return (result, cadence)
}

/// How the captured frames, always the device's portrait, are turned to the app's orientation.
enum Turn {
    case none, left, right, half

    init(orientation: String?, points: CGSize, capture: CGSize) {
        let sideways = (points.width > points.height) != (capture.width > capture.height)
        switch orientation {
        case "Landscape Right" where sideways: self = .left
        case "Landscape Left" where sideways: self = .right
        case "Portrait Upside Down": self = .half
        default: self = .none
        }
    }

    var image: CGImagePropertyOrientation {
        switch self { case .none: .up; case .left: .left; case .right: .right; case .half: .down }
    }

    func size(_ size: CGSize) -> CGSize { self == .left || self == .right ? CGSize(width: size.height, height: size.width) : size }

    /// Where a point of the app's screen (fractions from its top-left) is in the captured frame.
    func captured(_ x: Double, _ y: Double) -> (Double, Double) {
        switch self { case .none: (x, y); case .left: (1 - y, x); case .right: (y, 1 - x); case .half: (1 - x, 1 - y) }
    }

    /// A rect of an upright image (top-left origin) of the given size, once the image is turned.
    func turned(_ r: CGRect, in size: CGSize) -> CGRect {
        switch self {
        case .none: r
        case .left: CGRect(x: r.minY, y: size.width - r.maxX, width: r.height, height: r.width)
        case .right: CGRect(x: size.height - r.maxY, y: r.minX, width: r.height, height: r.width)
        case .half: CGRect(x: size.width - r.maxX, y: size.height - r.maxY, width: r.width, height: r.height)
        }
    }
}

/// The stretches left of start…end once still ones are cut to `maxIdle`: those with no `activity` in them and outside the
/// `kept` intervals.
func trimIdle(from start: Double, to end: Double, activity: [Double], kept: [(Double, Double)], maxIdle: Double) -> [Timeline.Segment] {
    var segments: [Timeline.Segment] = []
    var cursor = start
    func cut(_ a: Double, _ b: Double) {
        guard b - a > maxIdle else { return }
        segments.append(.init(start: cursor, end: a + maxIdle / 2))
        cursor = b - maxIdle / 2
    }
    let kept = kept.sorted { $0.0 < $1.0 }
    var previous = start
    for t in activity.filter({ $0 > start && $0 < end }).sorted() + [end] {
        var from = previous
        for (a, b) in kept where b > previous && a < t {
            cut(from, a)
            from = max(from, b)
        }
        cut(from, t)
        previous = t
    }
    segments.append(.init(start: cursor, end: end))
    return segments
}

/// When the take's action begins and ends, in host uptime: its touches, texts and tilts, and where buttons or awaited
/// elements come before or after them, whose times nothing logs, the whole command there.
func actionSpan(_ steps: [Scene.Step], take: TakeInfo, timed: [(Double, Double)]) -> (start: Double, end: Double) {
    func isUntimed(_ step: Scene.Step) -> Bool { step.button != nil || step.waitFor != nil }
    guard let start = timed.map(\.0).min(), let end = timed.map(\.1).max(),
          let first = steps.firstIndex(where: \.isAnchor), let last = steps.lastIndex(where: \.isAnchor) else {
        return (take.synthesizeStartUptime, take.synthesizeEndUptime)
    }
    return (steps[..<first].contains(where: isUntimed) ? take.synthesizeStartUptime : start,
            steps[last...].contains(where: isUntimed) ? max(end, take.synthesizeEndUptime) : end)
}

func planTimeline(take: TakeInfo, spans: [TouchSpan], thumbs: Thumbnails, motion: Thumbnails, screenPoints: CGSize, turn: Turn = .none, video: Scene.Video,
                  holds: [(start: Double, end: Double)] = [], action: (start: Double, end: Double)) -> Timeline {
    // Align: the first touch shows in the capture (the app's indicator at its point, or the marker the app
    // flashes at the top-left pixel); find that onset near simctl's own start marker.
    var offset = -take.recordingStartedUptime
    // The framebuffer's frames carry the log's own clock: only the marker's way to the screen is left to find, and a
    // wider search would take the app's own changes in that corner for it.
    let reach = take.capture == "framebuffer" ? 0.15 : 1.5
    if let first = spans.first(where: { !$0.isEstimated }), !take.touchesInCapture {
        let guess = first.start + offset
        let (cx, cy) = turn.captured(0, 0)
        let corner = Int(cy) * (thumbs.height - 1) * thumbs.width + Int(cx) * (thumbs.width - 1)
        for i in thumbs.times.indices.dropFirst() where thumbs.times[i] - guess > (take.capture == "framebuffer" ? -0.02 : -reach) && thumbs.times[i] - guess < reach {
            if abs(Int(thumbs.frames[i][corner]) - Int(thumbs.frames[i - 1][corner])) > 30 { offset = thumbs.times[i] - first.start; break }
        }
    } else if take.touchesInCapture, let first = spans.first(where: { !$0.isEstimated }) {
        let guess = first.start + offset
        let r = 28.0
        let a = turn.captured((first.point.0 - r) / screenPoints.width, (first.point.1 - r) / screenPoints.height)
        let b = turn.captured((first.point.0 + r) / screenPoints.width, (first.point.1 + r) / screenPoints.height)
        let rect = CGRect(x: min(a.0, b.0), y: min(a.1, b.1), width: abs(b.0 - a.0), height: abs(b.1 - a.1))
        var onset: Double?
        for i in thumbs.times.indices.dropFirst() where abs(thumbs.times[i] - guess) < 1.5 {
            if thumbs.change(i, in: rect) > 2.0 { onset = thumbs.times[i]; break }
        }
        if let onset { offset = onset - first.start }
    }
    let firstTouch = action.start + offset
    let lastTouch = action.end + offset
    let start = max(0, firstTouch - video.lead)
    var end = min(thumbs.duration, lastTouch + video.tail)
    if video.loopMatch {
        // The end frame closest to the opening one, near the planned end; kept only if clearly closer.
        let opening = thumbs.index(at: start)
        let planned = thumbs.difference(thumbs.index(at: end), opening)
        var best = (end, planned)
        for i in thumbs.times.indices where abs(thumbs.times[i] - end) <= 0.4 && thumbs.times[i] > lastTouch + 0.5 {
            let d = thumbs.difference(i, opening)
            if d < best.1 { best = (min(thumbs.duration, thumbs.times[i] + 0.05), d) }
        }
        if best.1 < planned * 0.8 { end = best.0 }
    }

    // Static stretches: no frame (VFR capture only writes frames when the screen changes) or identical frames.
    var activity: [Double] = []  // times of frames that changed something
    // An iPhone's capture sends every frame, and its encoding alone changes a still screen now and then, by up to 0.13.
    let still = take.physical == true ? 0.15 : 0.02
    for i in motion.times.indices.dropFirst() where motion.change(i) > still { activity.append(motion.times[i]) }
    // Never cut while a finger is down or within half a second of a touch, nor while the phone turns: the 3D phone moves
    // even when the screen doesn't.
    let kept = spans.map { ($0.start + offset - 0.5, $0.end + offset + 0.5) } + holds.map { ($0.start + offset - 0.3, $0.end + offset + 0.3) }
    let segments = trimIdle(from: start, to: end, activity: activity, kept: kept, maxIdle: video.maxIdle)
    return Timeline(offset: offset, segments: segments)
}
