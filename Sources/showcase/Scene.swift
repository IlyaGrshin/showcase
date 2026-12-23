import Foundation

/// One demo: how to reach the starting state, what the finger does, and how the video looks.
/// Points are the simulator's screen points (402 x 874 on an iPhone 18 Pro), in the app's own orientation.
struct Scene: Codable {
    var name: String
    /// The look and pace the scene starts from (Style.swift): a name in `styles/` ("house" when omitted, "neutral") or a
    /// path to a JSON file.
    var style: String?
    var device: Device = Device()
    var app: App
    var touches: Touches = Touches()
    var steps: [Step]
    var video: Video = Video()
    /// The same take in other conditions (appearance, language, launch arguments); each is recorded and
    /// rendered as `<name>-<variant>`. Empty: one take as the scene says.
    var variants: [Variant] = []

    struct Device: Codable {
        /// UDID or a device name ("iPhone 18 Pro"); the booted one when omitted.
        var simulator: String?
        /// `simctl status_bar override` arguments, e.g. ["--time", "9:41"]. Default: 9:41, full battery (not charging) and bars.
        var statusBar: [String]?
        /// "framebuffer" (the simulator's screen read directly: exact colors, 80 Mbit/s; simctl if it can't be read),
        /// or `simctl io recordVideo` with "hevc" (the hardware encoder; its takes froze less than H.264's) or "h264".
        var capture: String = "framebuffer"
        /// Records with the app's time running this many times slower (Touches/ShowcaseTime.m: its clock, display
        /// links, timers and Core Animation all slowed together) and plays the capture back as many times faster,
        /// so the simulator has that much longer for every frame: motion it draws at 30–40 Hz comes out at 60.
        /// The scene's timings stay as written (they are stretched for the recording). 1: off.
        var slowdown: Double = 1
        /// How the device is held, set before the app launches: "portrait", "portraitUpsideDown", "landscapeLeft",
        /// "landscapeRight". Left as it is when omitted.
        var orientation: String?
        static let orientations = ["portrait", "portraitUpsideDown", "landscapeLeft", "landscapeRight"]
        /// A physical iPhone (UDID) to record on instead of a simulator, and the `.xctestrun` of the app's runner,
        /// the UI test bundle that plays the touches there (see Device.swift).
        var iphone: String?
        var runner: String?
    }

    struct App: Codable {
        var bundleId: String
        var arguments: [String] = []
        var environment: [String: String] = [:]
        /// Seconds to let the app settle after launch.
        var settle: Double = 2.5
        /// Steps run before recording (warming a first-time cost, e.g. opening and closing a menu once).
        var prepare: [Step] = []
        /// The state the app starts every take in (Setup.swift).
        var setup: Setup = Setup()
    }

    struct Setup: Codable {
        /// "keep": the app's data stays as the last take left it. "restore": every launch starts from the data the app
        /// had when showcase began. "clean": every launch starts with no data. With the last two the app's own
        /// data is put back at the end.
        var state: String = "keep"
        /// `simctl privacy` by service, e.g. { "photos": "grant", "location": "grant" }.
        var permissions: [String: String] = [:]
        /// Shell commands run before every launch (SIMULATOR_UDID and BUNDLE_ID in their environment).
        var before: [String] = []
        /// A deep link opened right after the launch.
        var openURL: String?
    }

    /// How touches look. "glass" (default) is a touch designed in After Effects, drawn by the renderer:
    /// a ring of blurred screen under a tint that grows in ahead of the touch, presses down onto it and thins
    /// away after it. "app" draws a plain disc live in the app (the capture then carries it).
    struct Touches: Codable {
        var show: Bool = true
        var style: String = "glass"
        /// Glass: the tint over the blur (white when omitted); app: the disc's color.
        var color: String?
        /// Glass: the ring's size (1: 160 pt at its widest), the tint's opacity (1: 16–36%), the blur (pt),
        /// and the speed (1 plays the After Effects keys in their own time, 1.17 s a tap).
        var scale: Double = 1
        var opacity: Double = 1
        var blur: Double = 17
        var speed: Double = 2
        /// Glass: "spring" follows the keys with a spring (smoother, velocity kept across keys; `damping` 0.82
        /// overshoots the press a little), "ease" plays After Effects' own eases exactly.
        var curve: String = "spring"
        /// Glass: "project" (the ring runs out to 160 pt on release) or "renders" (pressed deeper, a small ring melting away).
        var preset: String = "project"
        var damping: Double = 0.82
        /// App: the disc's opacity and diameter (pt).
        var alpha: Double = 0.5
        var size: Double = 44
    }

    struct Variant: Codable {
        var name: String
        /// "light" or "dark" (`simctl ui appearance`).
        var appearance: String?
        /// A language, e.g. "ru" or "pt-BR": passed as -AppleLanguages / -AppleLocale.
        var language: String?
        /// Launch arguments and environment added to the app's.
        var arguments: [String] = []
        var environment: [String: String] = [:]
    }

    /// A point on screen: `[x, y]`, or an element of the UI hierarchy by its label (`"More"`) or
    /// identifier (`"#sparkles"`), resolved by a rehearsal before the first take and cached.
    enum Target: Codable, Hashable {
        case point(Double, Double)
        case element(String)

        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let v = try? c.decode([Double].self), v.count == 2 { self = .point(v[0], v[1]); return }
            self = .element(try c.decode(String.self))
        }

        func encode(to encoder: Swift.Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .point(let x, let y): try c.encode([x, y])
            case .element(let name): try c.encode(name)
            }
        }
    }

    /// One gesture, text entry, tilt, button or pause: exactly one of the actions is set (`SceneCheck`).
    struct Step: Codable {
        var id: String?
        var tap: Target?
        /// Seconds the finger stays down on a tap.
        var hold: Double?
        /// A long press: point and seconds.
        var press: Press?
        /// A held drag (scrubbing, moving): down, hold, move, rest, up.
        var drag: Drag?
        /// A flick (scroll).
        var swipe: Swipe?
        var doubleTap: Target?
        /// Two fingers around a point, moving together or apart, and turning.
        var pinch: Pinch?
        /// A hardware button: "home", "lock", "volumeUp", "volumeDown".
        var button: String?
        /// Holds the take until an element is on screen ("Send", "#send"), or gone ("!Loading"), for at most
        /// `timeout` seconds (15); the still part of the wait is cut like any other.
        var waitFor: String?
        var timeout: Double?
        /// What must be on screen (or gone, with "!") once this step and the waits after it are over. All are checked
        /// in the rehearsal, those of the scene's last actions after every take too.
        var expect: Names?
        /// The touch lands outside the app (a system alert, the share sheet, the Home screen), so the app can't log it:
        /// its times are worked out from the command's. Found by itself for elements of another app.
        var system: Bool?
        /// Text typed into the focused field, character by character, with the caret hidden meanwhile
        /// (the keyboard shows no key presses). `cps`: characters per second.
        var type: String?
        var cps: Double?
        /// The phone turned in the hand: the app's CoreMotion reads it (faked by the injected dylib) and a 3D
        /// phone (`video.model`) turns with it in the video.
        var tilt: Tilt?
        var wait: Double?

        /// `to`: [pitch, roll] in degrees from the phone held facing the camera (pitch tips its top toward the
        /// viewer, roll turns it about its long axis); the step lasts `duration` seconds.
        /// `response`: the critically damped spring the pose follows its target on (seconds, 0.5 by default;
        /// kept for the following tilts), so tilts in a row flow into each other.
        struct Tilt: Codable { var to: [Double]; var duration: Double?; var response: Double? }

        static let buttons = ["home": "h", "lock": "p", "volumeUp": "u", "volumeDown": "d"]

        struct Press: Codable { var at: Target; var duration: Double }
        /// `from` → `to`: the fingers' distance in points; `angle`: the line through them in degrees (0: side by side),
        /// turned by `rotate` degrees on the way.
        struct Pinch: Codable {
            var at: Target; var from: Double; var to: Double
            var angle: Double = 45; var rotate: Double = 0
            var hold: Double = 0.1; var duration: Double = 0.8; var rest: Double = 0.15
        }
        /// One name or a list of them.
        struct Names: Codable {
            var names: [String]
            init(from decoder: Decoder) throws {
                let c = try decoder.singleValueContainer()
                names = try (try? c.decode(String.self)).map { [$0] } ?? c.decode([String].self)
            }
            func encode(to encoder: Swift.Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(names) }
        }
        struct Drag: Codable {
            var from: Target; var to: Target
            // The house pace: a quick press, one second across, a short rest.
            var hold: Double = 0.15; var duration: Double = 1.0; var rest: Double = 0.15
            /// Extra points the finger passes through, in order.
            var via: [Target]?
        }
        struct Swipe: Codable { var from: Target; var to: Target; var duration: Double = 0.5 }
    }

    struct Video: Codable {
        var size: [Int] = [1920, 1920]
        var fps: Int = 60
        /// A name ("walt", a linear gradient; "miniapp", "voice", "sharing", 4-Color
        /// Gradients; or the softer "vivid", "pastel", "sage", "warm", "graphite", "telegram"), a hex color,
        /// `{ "points": [{ "at": [x, y], "color": "hex" } ×4], "power": 2 }` with points in fractions of the canvas, or a
        /// linear gradient `{ "stops": [{ "at": 0.05, "color": "hex" }, …], "from", "to", "saturation" }`.
        var background: BackgroundSpec = .named("graphite")
        /// A PNG of a phone with a transparent screen opening, "drawn" (a plain dark one made for the device's screen) or
        /// "none" (the screen alone, its corners rounded). When omitted: the picture in `assets/frames` for screens of its shape,
        /// a drawn one for others.
        var frame: String?
        /// A USDZ phone (a path, or "iphone-18-pro", apple.com's AR model put in `assets/models`) drawn in 3D in
        /// place of the frame PNG, turned by the scene's `tilt` steps.
        var model: String?
        /// One of the model's own variants, e.g. "Black" (apple.com's iPhone carries Black, Burgundy, Glacier, Silver).
        var modelVariant: String?
        /// The 3D phone's body repainted (hex) when the model has no such variant; the model's own when nil.
        var modelColor: String?
        var shadow: Bool = true
        /// How much the frame takes on the background's hue behind it (0: the PNG's own color, 1: fully the
        /// background's hue at the metal's own lightness).
        var frameTint: Double = 0
        /// Seconds kept before the first touch and after the last one ends.
        var lead: Double = 0.5
        var tail: Double = 1.4
        /// Static stretches longer than this are shortened to it (nothing moves on screen there).
        var maxIdle: Double = 0.6
        var camera: [Shot] = [Shot(framing: "full")]
        /// Seconds the end dissolves into the opening frame, for a seamless loop (0: off).
        var loopCrossfade: Double = 0
        /// Moves the end (within ±0.4 s) to the frame closest to the opening one, so the loop has less to hide.
        var loopMatch: Bool = false
        /// Stretches played at another speed: 0.5 is a true 2× slow motion of the 120 Hz capture.
        var speed: [Speed] = []
        /// Takes recorded again when the capture stutters during motion; the best take is kept.
        var stutterRetakes: Int = 2
        /// The shortest stutter or freeze (output ms) worth another take; shorter ones are only reported.
        var stutterThreshold: Double = 80
        /// Motion the app drew slower than the video's rate (a sheet's list scrolling at ~40 Hz in the simulator)
        /// gets in-between frames from VideoToolbox in final renders, so it plays at a steady 60.
        var smooth: Bool = true
        var encoder: Encoder = Encoder()
        /// "p3" (default): Display P3, the capture's own gamut — saturated blues and greens the sRGB conversion clips
        /// stay (a card's blue stored (22, 141, 254) in sRGB, its blue channel at the ceiling, and looked paler
        /// than on the phone); a player ignoring the file's color tags shows it duller.
        /// "srgb": plays the same everywhere.
        var color: String = "p3"
        /// Motion blur on fast rigid motion (a flicked list), 1–100 (0: off), from VideoToolbox; final renders only.
        var motionBlur: Int = 0
        /// Camera zoom-ins past 1.5× get the visible part upscaled by VideoToolbox's super resolution (final renders).
        var superResolution: Bool = true
        /// More videos from the same take in the same pass, e.g. a 9:16 one: each overrides the look
        /// (size, camera, background, frame, shadow, loop crossfade, encoder) and is written as `<name>-<output>`.
        var outputs: [Output] = []
    }

    enum BackgroundSpec: Codable {
        case named(String)
        case mesh(Mesh)
        case gradient(Gradient)

        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let name = try? c.decode(String.self) { self = .named(name) }
            else if let gradient = try? c.decode(Gradient.self) { self = .gradient(gradient) }
            else { self = .mesh(try c.decode(Mesh.self)) }
        }

        func encode(to encoder: Swift.Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .named(let name): try c.encode(name)
            case .mesh(let mesh): try c.encode(mesh)
            case .gradient(let gradient): try c.encode(gradient)
            }
        }
    }

    /// A linear gradient as Figma writes one: stops at fractions of the way `from` → `to` (points in fractions of the
    /// canvas, top-left origin; top to bottom by default), interpolated in sRGB, then `saturation` (1: as given).
    struct Gradient: Codable {
        struct Stop: Codable { var at: Double; var color: String }
        var stops: [Stop]
        var from: [Double] = [0.5, 0]
        var to: [Double] = [0.5, 1]
        var saturation: Double = 1

        init(stops: [Stop], from: [Double] = [0.5, 0], to: [Double] = [0.5, 1], saturation: Double = 1) {
            (self.stops, self.from, self.to, self.saturation) = (stops, from, to, saturation)
        }

        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            stops = try c.decode([Stop].self, forKey: .stops)
            from = try c.decodeIfPresent([Double].self, forKey: .from) ?? [0.5, 0]
            to = try c.decodeIfPresent([Double].self, forKey: .to) ?? [0.5, 1]
            saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 1
        }
    }

    struct Mesh: Codable {
        struct Point: Codable { var at: [Double]; var color: String }
        var points: [Point]
        var power: Double = 2
    }

    struct Output: Codable {
        var name: String
        var size: [Int]?
        var camera: [Shot]?
        var background: BackgroundSpec?
        var frame: String?
        var shadow: Bool?
        var frameTint: Double?
        var loopCrossfade: Double?
        var encoder: Encoder?
    }

    /// `rate` from the anchor (`at` + `offset`, as for the camera) for `duration` seconds of the capture,
    /// easing in and out over `ramp` seconds. Slowed content the app drew at a lower rate than the capture
    /// (60 Hz sheets) gets in-between frames from VideoToolbox's frame rate conversion (`interpolate`).
    struct Speed: Codable {
        var at: String
        var offset: Double = 0
        var duration: Double
        var rate: Double
        var ramp: Double = 0.15
        var interpolate: Bool = true
    }

    /// A camera framing, held from its moment until the next shot, reached by a move.
    /// `framing`: "full" (whole phone), "top" / "bottom" (phone large, cropped by the canvas), or "custom".
    /// `at` is "start", "<step id>" (its touch-down), or "<step id>.end" (its touch-up); `offset` shifts it.
    struct Shot: Codable {
        var framing: String
        var at: String = "start"
        var offset: Double = 0
        /// Seconds the move into this framing takes; it ends at the anchor (plus offset).
        var move: Double = 0.6
        /// For "custom": phone width as a fraction of the canvas width, and the phone point at the canvas center
        /// (`[x, y]`, or `"touch"` to follow the finger).
        var scale: Double?
        var focus: [Double]?
        var followsTouch = false
    }

    /// Encoding. "x264" is (x264, Main, preset fast, RF 22) at constant 60 fps;
    /// "videotoolbox" uses the hardware H.264 encoder for quick previews.
    struct Encoder: Codable {
        var kind: String = "x264"
        var crf: Int = 22
        var preset: String = "fast"
        var profile: String = "main"
        var level: String = "5.1"
        var bitrateMbps: Double = 40
    }
}

extension Scene {
    static func load(_ path: String) throws -> Scene {
        let url = URL(fileURLWithPath: path)
        guard let written = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw ShellError(description: "\(path) isn't a scene")
        }
        return try decode(written, name: path, at: url)
    }

    /// Checked, laid over its style and decoded.
    static func decode(_ written: [String: Any], name path: String, at url: URL) throws -> Scene {
        func check(_ problems: [String]) throws {
            if !problems.isEmpty { throw ShellError(description: "\(path):\n  " + problems.joined(separator: "\n  ")) }
        }
        try check(SceneCheck.problems(written, SceneCheck.scene))
        let style = try Style.load(written["style"] as? String ?? Style.fallback, scene: url)
        let data = try JSONSerialization.data(withJSONObject: Style.apply(style, to: written))
        let scene: Scene
        do { scene = try JSONDecoder().decode(Scene.self, from: data) } catch let error as DecodingError { throw ShellError(description: "\(path): \(describe(error))") }
        try check(SceneCheck.problems(in: scene))
        return scene
    }

    private static func describe(_ error: DecodingError) -> String {
        func place(_ path: [CodingKey]) -> String {
            path.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined().trimmingCharacters(in: ["."])
        }
        switch error {
        case .keyNotFound(let key, let c): return "\(place(c.codingPath + [key])): missing"
        case .typeMismatch(_, let c), .valueNotFound(_, let c), .dataCorrupted(let c): return "\(place(c.codingPath)): \(c.debugDescription)"
        @unknown default: return "\(error)"
        }
    }

    /// The scene as one variant records it: its launch arguments and environment added.
    func applying(_ variant: Variant?) -> Scene {
        guard let variant else { return self }
        var scene = self
        scene.app.arguments += variant.arguments
        if let language = variant.language {
            scene.app.arguments += ["-AppleLanguages", "(\(language))", "-AppleLocale", language.replacingOccurrences(of: "-", with: "_")]
        }
        scene.app.environment.merge(variant.environment) { $1 }
        return scene
    }

    /// The look of one output: the scene's video with that output's overrides.
    func video(for output: Output?) -> Video {
        guard let output else { return video }
        var v = video
        if let size = output.size { v.size = size }
        if let camera = output.camera { v.camera = camera }
        if let background = output.background { v.background = background }
        if let frame = output.frame { v.frame = frame }
        if let shadow = output.shadow { v.shadow = shadow }
        if let frameTint = output.frameTint { v.frameTint = frameTint }
        if let loopCrossfade = output.loopCrossfade { v.loopCrossfade = loopCrossfade }
        if let encoder = output.encoder { v.encoder = encoder }
        return v
    }
}

/// The left-edge touch the injected dylib takes as "type the next text" and keeps from the app and the recording (200 pt
/// down: on screen however the device is held).
let typingSignal = "t 1.0 200.0 0.030"

/// One finger's part of a gesture: seconds from the gesture's start and points.
struct PlannedTouch {
    var began: Double
    var path: [(t: Double, x: Double, y: Double)]
    var ended: Double { path.last?.t ?? began }
}

extension Scene.Step {
    /// The names of the actions set (one, in a checked scene).
    var actions: [String] {
        [("tap", tap != nil), ("doubleTap", doubleTap != nil), ("press", press != nil), ("drag", drag != nil), ("swipe", swipe != nil),
         ("pinch", pinch != nil), ("type", type != nil), ("tilt", tilt != nil), ("button", button != nil), ("wait", wait != nil),
         ("waitFor", waitFor != nil)].filter(\.1).map(\.0)
    }
    var isTouch: Bool { touchCount > 0 }
    /// How many touches the gesture is: a double tap comes as two, one after the other, a pinch as two at once.
    var touchCount: Int {
        if doubleTap != nil || pinch != nil { return 2 }
        return tap != nil || press != nil || drag != nil || swipe != nil ? 1 : 0
    }
    var isTyping: Bool { type != nil }
    var isTilting: Bool { tilt != nil }
    /// Steps the camera and speeds can be tied to: their times are in the touch log.
    var isAnchor: Bool { isTouch || isTyping || isTilting }
    /// Steps sent as the left-edge signal touch: the dylib runs the next job (typing or a tilt) when it lifts.
    var isSignal: Bool { type != nil || tilt != nil }
    var tiltDuration: Double { tilt?.duration ?? 1.2 }
    var waitTimeout: Double { timeout ?? 15 }

    var targets: [Scene.Target] {
        if let tap { return [tap] }
        if let doubleTap { return [doubleTap] }
        if let press { return [press.at] }
        if let pinch { return [pinch.at] }
        if let drag { return [drag.from] + (drag.via ?? []) + [drag.to] }
        if let swipe { return [swipe.from, swipe.to] }
        return []
    }

    /// Seconds the typing takes: characters at `cps`, plus a beat for the caret to come back.
    var typingDuration: Double { Double((type ?? "").count) / (cps ?? 12) + 0.15 }

    /// Seconds the step takes to play.
    var duration: Double {
        if let wait { return wait }
        if type != nil { return typingDuration }
        if tilt != nil { return tiltDuration }
        if tap != nil { return hold ?? 0.06 }
        if doubleTap != nil { return 0.25 }
        if button != nil { return 0.1 }
        if let press { return press.duration }
        if let swipe { return swipe.duration }
        if let drag { return drag.hold + drag.duration + drag.rest }
        if let pinch { return pinch.hold + pinch.duration + pinch.rest }
        return 0
    }

    /// The Xcode device-interaction command for this step (nil when there's nothing to send), with elements resolved to
    /// points. `slowdown` stretches every duration for an app whose time runs that much slower.
    func command(slowdown: Double = 1, _ resolve: (Scene.Target) throws -> [Double]) throws -> String? {
        func p(_ t: Scene.Target) throws -> String { let v = try resolve(t); return "\(v[0].fixed(1)) \(v[1].fixed(1))" }
        func s(_ seconds: Double) -> String { (seconds * slowdown).fixed(3) }
        if let wait { return "w \(s(wait))" }
        if type != nil { return "\(typingSignal) w \(s(typingDuration))" }
        if tilt != nil { return "\(typingSignal) w \(s(tiltDuration))" }
        if let tap { return "t \(try p(tap)) \(s(hold ?? 0.06))" }
        if let doubleTap { return "d \(try p(doubleTap))" }
        if let button { return Self.buttons[button].map { "b \($0)" } }
        if let press { return "t \(try p(press.at)) \(s(press.duration))" }
        if let swipe { return "t \(try p(swipe.from)) f \(try p(swipe.to)) \(s(swipe.duration))" }
        // mt keyframes: the duration after a block is the travel to the next one; after the last, the hold before lifting.
        if let drag {
            let points = [drag.from, drag.from] + (drag.via ?? []) + [drag.to]
            let legs = (drag.via ?? []).count + 1
            var parts = ["[\(try p(points[0]))] \(s(drag.hold))"]
            for (i, point) in points.dropFirst().enumerated() {
                let last = i == points.count - 2
                parts.append("[\(try p(point))] \(last ? s(drag.rest) : s(drag.duration / Double(legs)))")
            }
            return "mt " + parts.joined(separator: " ")
        }
        if let pinch {
            let center = try resolve(pinch.at)
            let frames = pinch.keyframes(center: (center[0], center[1]))
            return "mt " + frames.enumerated().map { i, frame in
                let next = i + 1 < frames.count ? frames[i + 1].t - frame.t : pinch.rest
                return "[" + frame.fingers.map { "\($0.0.fixed(1)) \($0.1.fixed(1))" }.joined(separator: ", ") + "] \(s(next))"
            }.joined(separator: " ")
        }
        return nil
    }

    /// Where the fingers are over the gesture, for touches the app can't log (`system`).
    func planned(_ resolve: (Scene.Target) throws -> [Double]) throws -> [PlannedTouch] {
        func still(_ p: [Double], _ from: Double, _ to: Double) -> PlannedTouch { PlannedTouch(began: from, path: [(from, p[0], p[1]), (to, p[0], p[1])]) }
        if let tap { return [still(try resolve(tap), 0, duration)] }
        if let press { return [still(try resolve(press.at), 0, duration)] }
        if let doubleTap { let p = try resolve(doubleTap); return [still(p, 0, 0.06), still(p, 0.18, 0.24)] }
        if let swipe {
            let a = try resolve(swipe.from), b = try resolve(swipe.to)
            return [PlannedTouch(began: 0, path: [(0, a[0], a[1]), (swipe.duration, b[0], b[1])])]
        }
        if let drag {
            let points = try ([drag.from] + (drag.via ?? []) + [drag.to]).map(resolve)
            var path = [(t: 0.0, x: points[0][0], y: points[0][1])]
            for (i, p) in points.enumerated() { path.append((drag.hold + drag.duration * Double(i) / Double(points.count - 1), p[0], p[1])) }
            path.append((duration, points.last![0], points.last![1]))
            return [PlannedTouch(began: 0, path: path)]
        }
        if let pinch {
            let center = try resolve(pinch.at)
            let frames = pinch.keyframes(center: (center[0], center[1]))
            return (0..<2).map { f in
                let path = frames.map { (t: $0.t, x: $0.fingers[f].0, y: $0.fingers[f].1) }
                return PlannedTouch(began: 0, path: path + [(duration, path.last!.x, path.last!.y)])
            }
        }
        return []
    }
}

extension Scene.Step.Pinch {
    /// The two fingers at the gesture's keyframes; a turn is an arc of short straight legs.
    func keyframes(center: (Double, Double)) -> [(t: Double, fingers: [(Double, Double)])] {
        func fingers(_ e: Double) -> [(Double, Double)] {
            let radius = (from + (to - from) * e) / 2, a = (angle + rotate * e) * .pi / 180
            return [(center.0 - radius * cos(a), center.1 - radius * sin(a)), (center.0 + radius * cos(a), center.1 + radius * sin(a))]
        }
        let legs = rotate == 0 ? 1 : max(2, Int((abs(rotate) / 15).rounded(.up)))
        return [(0, fingers(0))] + (0...legs).map { (hold + duration * Double($0) / Double(legs), fingers(Double($0) / Double(legs))) }
    }
}

// Synthesized Codable ignores property defaults; these initializers keep every field optional in the JSON.
extension KeyedDecodingContainer {
    func v<T: Decodable>(_ key: Key, _ fallback: T) throws -> T { try decodeIfPresent(T.self, forKey: key) ?? fallback }
}

extension Scene {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        style = try c.decodeIfPresent(String.self, forKey: .style)
        device = try c.v(.device, Device())
        app = try c.decode(App.self, forKey: .app)
        touches = try c.v(.touches, Touches())
        steps = try c.decode([Step].self, forKey: .steps)
        video = try c.v(.video, Video())
        variants = try c.v(.variants, [])
    }
}

extension Scene.Device {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        simulator = try c.decodeIfPresent(String.self, forKey: .simulator)
        statusBar = try c.decodeIfPresent([String].self, forKey: .statusBar)
        capture = try c.v(.capture, "framebuffer")
        slowdown = max(1, try c.v(.slowdown, 1))
        orientation = try c.decodeIfPresent(String.self, forKey: .orientation)
        iphone = try c.decodeIfPresent(String.self, forKey: .iphone)
        runner = try c.decodeIfPresent(String.self, forKey: .runner)
    }
}

extension Scene.App {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        bundleId = try c.decode(String.self, forKey: .bundleId)
        arguments = try c.v(.arguments, [])
        environment = try c.v(.environment, [:])
        settle = try c.v(.settle, 2.5)
        prepare = try c.v(.prepare, [])
        setup = try c.v(.setup, Scene.Setup())
    }
}

extension Scene.Setup {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        state = try c.v(.state, "keep"); permissions = try c.v(.permissions, [:])
        before = try c.v(.before, []); openURL = try c.decodeIfPresent(String.self, forKey: .openURL)
    }
}

extension Scene.Step.Pinch {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        at = try c.decode(Scene.Target.self, forKey: .at)
        from = try c.decode(Double.self, forKey: .from); to = try c.decode(Double.self, forKey: .to)
        angle = try c.v(.angle, 45); rotate = try c.v(.rotate, 0)
        hold = try c.v(.hold, 0.1); duration = try c.v(.duration, 0.8); rest = try c.v(.rest, 0.15)
    }
}

extension Scene.Variant {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        appearance = try c.decodeIfPresent(String.self, forKey: .appearance)
        language = try c.decodeIfPresent(String.self, forKey: .language)
        arguments = try c.v(.arguments, []); environment = try c.v(.environment, [:])
    }
}

extension Scene.Touches {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let base = Scene.Touches()
        show = try c.v(.show, base.show); style = try c.v(.style, base.style)
        color = try c.decodeIfPresent(String.self, forKey: .color)
        scale = try c.v(.scale, base.scale); opacity = try c.v(.opacity, base.opacity)
        blur = try c.v(.blur, base.blur); speed = try c.v(.speed, base.speed)
        curve = try c.v(.curve, base.curve); damping = try c.v(.damping, base.damping); preset = try c.v(.preset, base.preset)
        alpha = try c.v(.alpha, base.alpha); size = try c.v(.size, base.size)
    }
}

extension Scene.Step.Drag {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        from = try c.decode(Scene.Target.self, forKey: .from); to = try c.decode(Scene.Target.self, forKey: .to)
        hold = try c.v(.hold, 0.15); duration = try c.v(.duration, 1.0); rest = try c.v(.rest, 0.15)
        via = try c.decodeIfPresent([Scene.Target].self, forKey: .via)
    }
}

extension Scene.Step.Swipe {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        from = try c.decode(Scene.Target.self, forKey: .from); to = try c.decode(Scene.Target.self, forKey: .to)
        duration = try c.v(.duration, 0.5)
    }
}

extension Scene.Video {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let b = Scene.Video()
        size = try c.v(.size, b.size); fps = try c.v(.fps, b.fps); background = try c.v(.background, b.background)
        frame = try c.decodeIfPresent(String.self, forKey: .frame); shadow = try c.v(.shadow, b.shadow)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        modelColor = try c.decodeIfPresent(String.self, forKey: .modelColor)
        modelVariant = try c.decodeIfPresent(String.self, forKey: .modelVariant)
        frameTint = try c.v(.frameTint, b.frameTint)
        lead = try c.v(.lead, b.lead); tail = try c.v(.tail, b.tail); maxIdle = try c.v(.maxIdle, b.maxIdle)
        camera = try c.v(.camera, b.camera); loopCrossfade = try c.v(.loopCrossfade, b.loopCrossfade)
        loopMatch = try c.v(.loopMatch, b.loopMatch); speed = try c.v(.speed, b.speed)
        stutterRetakes = try c.v(.stutterRetakes, b.stutterRetakes); encoder = try c.v(.encoder, b.encoder)
        color = try c.v(.color, b.color); motionBlur = try c.v(.motionBlur, b.motionBlur)
        superResolution = try c.v(.superResolution, b.superResolution)
        smooth = try c.v(.smooth, b.smooth); stutterThreshold = try c.v(.stutterThreshold, b.stutterThreshold)
        outputs = try c.v(.outputs, [])
    }
}

extension Scene.Speed {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        at = try c.decode(String.self, forKey: .at); offset = try c.v(.offset, 0)
        duration = try c.decode(Double.self, forKey: .duration); rate = try c.decode(Double.self, forKey: .rate)
        ramp = try c.v(.ramp, 0.15); interpolate = try c.v(.interpolate, true)
    }
}

extension Scene.Shot {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        framing = try c.decode(String.self, forKey: .framing)
        at = try c.v(.at, "start"); offset = try c.v(.offset, 0); move = try c.v(.move, 0.6)
        scale = try c.decodeIfPresent(Double.self, forKey: .scale)
        if let name = try? c.decode(String.self, forKey: .focus) {
            guard name == "touch" else {
                throw DecodingError.dataCorruptedError(forKey: .focus, in: c, debugDescription: "focus is [x, y] or \"touch\"")
            }
            followsTouch = true
        } else {
            focus = try c.decodeIfPresent([Double].self, forKey: .focus)
        }
    }
}

extension Scene.Encoder {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let b = Scene.Encoder()
        kind = try c.v(.kind, b.kind); crf = try c.v(.crf, b.crf); preset = try c.v(.preset, b.preset)
        profile = try c.v(.profile, b.profile); level = try c.v(.level, b.level); bitrateMbps = try c.v(.bitrateMbps, b.bitrateMbps)
    }
}
