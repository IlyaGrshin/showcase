import Foundation

/// What a recording leaves next to its video: enough to render it again without the simulator.
struct TakeInfo: Codable {
    var scene: String
    var variant: String?
    var simulator: String
    var deviceType: String
    var command: String
    /// Host uptime (CLOCK_UPTIME_RAW, the clock of CACurrentMediaTime in the simulator) of simctl's "Recording started".
    var recordingStartedUptime: Double
    var synthesizeStartUptime: Double
    var synthesizeEndUptime: Double
    /// Whether the app drew the touches into the capture (style "app", and every take before glass touches);
    /// otherwise the renderer draws them and the app flashed the alignment marker.
    var appTouches: Bool?
    /// How many times slower the app's time ran (`device.slowdown`); the capture plays back that much faster.
    var slowdown: Double?
    /// Recorded on a physical iPhone (`device.iphone`): its capture sends a frame every 1/60 s, unchanged screens too.
    var physical: Bool?
    /// The app's screen in points, in its own orientation, and that orientation ("Landscape Left"), from the hierarchy.
    /// Takes without them are a 3x portrait phone's.
    var screenPoints: [Double]?
    var orientation: String?
    /// What recorded the screen: the framebuffer's frames carry the touch log's own clock.
    var capture: String?

    var touchesInCapture: Bool { appTouches ?? true }
}

struct TouchEvent: Codable {
    var t: Double
    var id: String
    var phase: String
    var x: Double
    var y: Double
}

func loadTouches(_ url: URL) -> [TouchEvent] {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    let decoder = JSONDecoder()
    return text.split(separator: "\n").compactMap { try? decoder.decode(TouchEvent.self, from: Data($0.utf8)) }
}

enum Touches {
    static let source = repoRoot.appendingPathComponent("Touches/ShowcaseTouches.m")
    static let library = repoRoot.appendingPathComponent("build/ShowcaseTouches.dylib")

    static func ensureBuilt() throws -> URL { try buildSimulatorLibrary(source: source, library: library) }
}

/// The app's slow clock for `device.slowdown`.
enum TimeShim {
    static let source = repoRoot.appendingPathComponent("Touches/ShowcaseTime.m")
    static let library = repoRoot.appendingPathComponent("build/ShowcaseTime.dylib")

    static func ensureBuilt() throws -> URL { try buildSimulatorLibrary(source: source, library: library) }
}

/// Builds a simulator dylib when its source is newer than the binary.
func buildSimulatorLibrary(source: URL, library: URL) throws -> URL {
    let fm = FileManager.default
    let sourceDate = (try? fm.attributesOfItem(atPath: source.path)[.modificationDate] as? Date) ?? .distantFuture
    let libraryDate = (try? fm.attributesOfItem(atPath: library.path)[.modificationDate] as? Date) ?? .distantPast
    if libraryDate < sourceDate {
        try fm.createDirectory(at: library.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sdk = try xcrun(["--sdk", "iphonesimulator", "--show-sdk-path"]).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try xcrun(["--sdk", "iphonesimulator", "clang", "-target", "arm64-apple-ios17.0-simulator", "-isysroot", sdk,
                       "-fobjc-arc", "-O2", "-dynamiclib", "-framework", "Foundation", "-framework", "UIKit",
                       "-framework", "QuartzCore", "-framework", "CoreMotion", source.path, "-o", library.path])
    }
    return library
}

/// A launched app with Xcode connected, settled and prepared: where a take and a rehearsal start.
final class AppSession {
    let simulator: Simulator
    let bridge: XcodeBridge
    private(set) var session: String
    let touchLog: URL
    /// Whether the app carries the touch dylib. Some of Apple's own (Settings) hang with it: they run without, and all
    /// their touches' times are worked out from the commands.
    private(set) var logsTouches = true
    /// The UI hierarchy after the last command.
    private(set) var hierarchy = ""
    /// The app's screen in points, its orientation, and how that lies on the upright device.
    private(set) var screen: CGSize?
    private(set) var orientation: String?
    private(set) var turn = Turn.none
    private let t0 = uptime()
    nonisolated(unsafe) private static var withoutLibrary = Set<String>()

    func mark(_ what: String) { log("  [\((uptime() - t0).fixed(2)) s] \(what)") }

    /// `home`: the scene's folder, for the app's saved data; without it `app.setup` is left out.
    init(scene: Scene, variant: Scene.Variant?, touchLog: URL, home: URL?) throws {
        let fm = FileManager.default
        simulator = try Simulator.resolve(scene.device.simulator)
        log("Simulator: \(simulator.name) (\(simulator.deviceType)) \(simulator.udid)" + (variant.map { ", variant \($0.name)" } ?? ""))
        try simulator.overrideStatusBar(scene.device.statusBar)
        if let appearance = variant?.appearance { try simulator.setAppearance(appearance) }
        self.touchLog = touchLog
        if let orientation = scene.device.orientation { try Self.turn(simulator.udid, to: orientation) }
        try? fm.removeItem(at: touchLog)

        var environment = ["SHOWCASE_TOUCH_LOG": touchLog.path, "DYLD_INSERT_LIBRARIES": try Touches.ensureBuilt().path]
        let slowdown = scene.device.slowdown
        if slowdown > 1 {
            environment["DYLD_INSERT_LIBRARIES"]! += ":" + (try TimeShim.ensureBuilt().path)
            environment["SHOWCASE_TIME_SCALE"] = String(slowdown)
        }
        // Glass touches are drawn by the renderer; the app only logs them and flashes the alignment marker.
        if scene.touches.show && scene.touches.style == "app" {
            environment["SHOWCASE_TOUCH_DRAW"] = "1"
            environment["SHOWCASE_TOUCH_COLOR"] = scene.touches.color ?? "8E8E93"
            environment["SHOWCASE_TOUCH_ALPHA"] = String(scene.touches.alpha)
            environment["SHOWCASE_TOUCH_SIZE"] = String(scene.touches.size)
        }
        let jobs = (scene.app.prepare + scene.steps).filter(\.isSignal).map { step -> [String: Any] in
            if let tilt = step.tilt {
                var job: [String: Any] = ["tilt": tilt.to, "duration": step.tiltDuration]
                if let response = tilt.response { job["response"] = response }
                return job
            }
            return ["text": step.type!, "cps": step.cps ?? 12]
        }
        // A scene that tilts the phone gets a fake CoreMotion: the simulator has none.
        if scene.steps.contains(where: \.isTilting) { environment["SHOWCASE_MOTION"] = "1" }
        if !jobs.isEmpty {
            environment["SHOWCASE_TYPE_JOBS"] = String(decoding: try JSONSerialization.data(withJSONObject: jobs), as: UTF8.self)
        }
        if let home { try scene.app.setup.prepare(simulator: simulator, bundleId: scene.app.bundleId, home: home) }

        // Xcode's bridge and session come up while the app launches. A session's first command is slow (3–5 s
        // right after a launch) and lost its tap: a chained preparation then opened the menu it meant to close.
        // A no-op command takes that cost during the settle time instead (and gives the first hierarchy).
        var connection: Result<(XcodeBridge, String, String), Error>?
        let connected = DispatchSemaphore(value: 0)
        let sessionName = "Showcase \(scene.name) \(Int(Date().timeIntervalSince1970))"
        let udid = simulator.udid
        Thread.detachNewThread {
            connection = Result {
                let bridge = try XcodeBridge()
                let session = try bridge.startSession(device: udid, name: sessionName)
                let hierarchy = try bridge.synthesizeReading(session: session, command: "w 0.05")
                return (bridge, session, hierarchy)
            }
            connected.signal()
        }
        let needsLibrary = slowdown > 1 || !jobs.isEmpty || environment["SHOWCASE_TOUCH_DRAW"] != nil
        let sim = simulator
        func launch(library: Bool) throws {
            log("Launching \(scene.app.bundleId)…")
            try sim.launch(scene.app, environment: library ? environment : [:])
        }
        if Self.withoutLibrary.contains(scene.app.bundleId) || ProcessInfo.processInfo.environment["SHOWCASE_NO_LIBRARY"] != nil {
            logsTouches = false
            try launch(library: false)
        } else {
            try launch(library: true)
            // The dylib opens its log as it loads: 2–4.5 s after a launch.
            let deadline = uptime() + 12
            while !fm.fileExists(atPath: touchLog.path) && uptime() < deadline { usleep(50_000) }
            if !fm.fileExists(atPath: touchLog.path) {
                guard !needsLibrary else {
                    throw ShellError(description: "\(scene.app.bundleId) doesn't run with showcase's library: typing, tilts, slowdown and touches of style \"app\" need it")
                }
                log("\(scene.app.bundleId) doesn't run with showcase's library; without it the touches' times are estimated")
                Self.withoutLibrary.insert(scene.app.bundleId)
                logsTouches = false
                try launch(library: false)
            }
        }
        let launched = uptime()
        connected.wait()
        let (connectedBridge, connectedSession, firstHierarchy) = try connection!.get()
        bridge = connectedBridge
        session = connectedSession
        hierarchy = firstHierarchy
        mark("Xcode session ready")
        let settle = scene.app.settle * slowdown - (uptime() - launched)
        if settle > 0 { Thread.sleep(forTimeInterval: settle) }
        hierarchy = try bridge.synthesizeReading(session: session, command: "w 0.01")
        if let orientation = scene.device.orientation {
            // The app's window turns after the launch, and its elements' points with it: until it's done they're nonsense.
            let deadline = uptime() + 12
            while !isUpright(hierarchy) && uptime() < deadline { hierarchy = try bridge.synthesizeReading(session: session, command: "w 0.2") }
            if let points = screenLayout(hierarchy)?.points, orientation.hasPrefix("landscape") != (points[0] > points[1]) {
                log("Note: \(scene.app.bundleId) didn't turn to \(orientation); it may not support it")
            }
        }
        readLayout()
        if turn != .none {
            // A session takes points in the app's orientation once it has seen the app: one that came up before the launch,
            // or its first command, places them as on an upright device.
            bridge.endSession(session)
            session = try bridge.startSession(device: udid, name: "Showcase turned \(UUID().uuidString.prefix(8))")
            try run("w 0.05")
        }
        if let url = scene.app.setup.openURL {
            _ = try xcrun(["simctl", "openurl", udid, url])
            // iOS asks the first time: Open in "App"?
            for _ in 0..<3 {
                try run("w 0.7")
                guard let open = element("Open", in: hierarchy), open.bundleId == "com.apple.springboard" else { continue }
                try run("t \(open.point[0].fixed(1)) \(open.point[1].fixed(1)) 0.05 w \((1 * slowdown).fixed(1))")
                break
            }
        }

        if !scene.app.prepare.isEmpty {
            // One chained command (each call costs ~1.6 s for Xcode's screenshot and hierarchy), checked in the log;
            // a lost touch leaves the app in an unknown state, so the whole take is recorded again. Its elements
            // are found in the hierarchy before it.
            let before = loadTouches(touchLog)
            let screen = hierarchy
            let command = try scene.app.prepare.compactMap { try $0.command(slowdown: slowdown) { try resolve($0, in: screen) } } + ["w \((0.6 * slowdown).fixed(3))"]
            try run(command.joined(separator: " "))
            let after = loadTouches(touchLog)
            let expected = logsTouches ? scene.app.prepare.reduce(0) { $0 + $1.touchCount } : 0
            let received = after.filter { $0.phase == "began" }.count - before.filter { $0.phase == "began" }.count
            mark("prepared")
            if received != expected {
                throw TakeError(message: "preparation: the app received \(received) of \(expected) touches")
            }
        }
    }

    /// Holds the simulator another way, before the app launches and until showcase ends.
    private static func turn(_ udid: String, to orientation: String) throws {
        if held[udid] == orientation { return }
        func turn(_ orientation: String) throws {
            let bridge = try XcodeBridge()
            let session = try bridge.startSession(device: udid, name: "Showcase \(orientation) \(Int(Date().timeIntervalSince1970))")
            defer { bridge.endSession(session) }
            try bridge.synthesize(session: session, command: "orientation \(orientation) w 0.5")
        }
        try turn(orientation)
        held[udid] = orientation
        if orientation == "portrait" { return }
        Cleanup.add("orientation \(udid)") {
            do { try turn("portrait") } catch { log("The simulator wasn't turned back upright: \(error)") }
        }
    }
    nonisolated(unsafe) private static var held: [String: String] = [:]

    deinit {
        bridge.endSession(session)
    }

    private func readLayout() {
        guard let layout = screenLayout(hierarchy) else { return }
        let size = CGSize(width: layout.points[0], height: layout.points[1])
        screen = size
        orientation = layout.orientation
        turn = Turn(orientation: layout.orientation, points: size, capture: CGSize(width: min(size.width, size.height), height: max(size.width, size.height)))
    }

    /// Runs a command and keeps the hierarchy Xcode captured after it.
    func run(_ command: String) throws {
        hierarchy = try bridge.synthesizeReading(session: session, command: command)
        if ProcessInfo.processInfo.environment["SHOWCASE_DEBUG_COMMANDS"] != nil {
            log("\(command)\n  → \(turn), \(loadTouches(touchLog).filter { $0.phase == "began" }.suffix(2).map { "\($0.x.fixed(1)) \($0.y.fixed(1))" })")
        }
    }

    /// Reads the screen until the step's element is there (or gone); false when its time is up.
    func wait(for step: Scene.Step) throws -> Bool {
        guard let name = step.waitFor else { return true }
        let deadline = uptime() + step.waitTimeout
        while !isMet(name, in: hierarchy) {
            if uptime() > deadline { return false }
            try run("w 0.1")
        }
        return true
    }
}

/// Whether a scene's expectation holds: "Send" or "#send" is on screen, "!Loading" isn't.
func isMet(_ expectation: String, in hierarchy: String) -> Bool {
    expectation.hasPrefix("!") ? findElement(String(expectation.dropFirst()), in: hierarchy) == nil : findElement(expectation, in: hierarchy) != nil
}

/// Whether the app's window stands still at the screen's corner.
func isUpright(_ hierarchy: String) -> Bool {
    hierarchy.range(of: #"(?m)^\s*Window, \{\{-?0\.0, -?0\.0\}, \{\d+\.0, \d+\.0\}\}"#, options: .regularExpression) != nil
}

/// The app's screen as a hierarchy dump has it: the first app's window and orientation (the app under a system alert
/// isn't listed, but the alert's own window has the same).
func screenLayout(_ hierarchy: String) -> (points: [Double], orientation: String?)? {
    guard let size = numbers(#"(?m)^\s*Window, \{\{[-\d.]+, [-\d.]+\}, \{([-\d.]+), ([-\d.]+)\}\}"#, in: hierarchy), size.count == 2 else { return nil }
    let line = hierarchy.split(separator: "\n").first { $0.hasPrefix("Application UI orientation: ") }
    return (size, line.map { $0.dropFirst("Application UI orientation: ".count).trimmingCharacters(in: .whitespaces) })
}

/// One element of a hierarchy dump that a scene can target: it has a label or an identifier and a hitPoint on
/// screen.
struct ScreenElement {
    var type: String
    var label: String?
    var identifier: String?
    /// What a field, a switch or a slider holds.
    var value: String?
    var point: [Double]
    /// The app it belongs to: another one's (a system alert) takes touches the recorded app never sees.
    var bundleId: String?
}

func screenElements(_ hierarchy: String) -> [ScreenElement] {
    var screen = CGSize(width: 1e9, height: 1e9)
    var result: [ScreenElement] = []
    func quoted(_ field: String, _ text: String) -> String? {
        guard let start = text.range(of: field + ": '") else { return nil }
        // Up to the quote that ends the field: a label can have its own ("Don't Allow").
        let rest = text[start.upperBound...]
        guard let end = rest.range(of: #"'(?=$|, )"#, options: .regularExpression) else { return nil }
        return String(rest[..<end.lowerBound])
    }
    var bundleId: String?
    var orientation = ""
    for line in hierarchy.split(separator: "\n") {
        let text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("Application bundle identifier: ") { bundleId = String(text.dropFirst("Application bundle identifier: ".count)); continue }
        if text.hasPrefix("Application UI orientation: ") { orientation = String(text.dropFirst("Application UI orientation: ".count)); continue }
        if text.hasPrefix("Window, "), screen.width == 1e9,
           let size = numbers(#"\{\{[-\d.]+, [-\d.]+\}, \{([-\d.]+), ([-\d.]+)\}\}"#, in: text), size.count == 2 {
            screen = CGSize(width: size[0], height: size[1])
        }
        let label = quoted("label", text) ?? quoted("placeholderValue", text), identifier = quoted("identifier", text)
        let value = text.range(of: #"(?<=, value: ).*?(?=, hitPoint: |, Keyboard Focused|, Selected|, Disabled|$)"#, options: .regularExpression).map { String(text[$0]) }
        guard label != nil || identifier != nil else { continue }
        var point = numbers(#"hitPoint: \{([-\d.]+), ([-\d.]+)\}"#, in: text) ?? []
        // The system's alerts are listed upright inside a turned device: their frames are the upright device's, and their
        // hit points are cut off, or gone, by the turned window.
        if bundleId == "com.apple.springboard", orientation.hasPrefix("Landscape"),
           let f = numbers(#"\{\{([-\d.]+), ([-\d.]+)\}, \{([-\d.]+), ([-\d.]+)\}\}"#, in: text), f.count == 4 {
            let x = f[0] + f[2] / 2, y = f[1] + f[3] / 2
            point = orientation == "Landscape Right" ? [y, screen.height - x] : [screen.width - y, x]
        }
        guard point.count == 2 else { continue }
        guard point[0] >= 0, point[1] >= 0, point[0] <= screen.width, point[1] <= screen.height else { continue }
        result.append(ScreenElement(type: String(text.prefix { $0 != "," }), label: label, identifier: identifier, value: value, point: point, bundleId: bundleId))
    }
    return result
}

/// The point of an element by label (`"More"`) or identifier (`"#sparkles"`): an exact match first, then one
/// ignoring case, then one containing the name; buttons before other elements.
func findElement(_ name: String, in hierarchy: String) -> [Double]? { element(name, in: hierarchy)?.point }

func element(_ name: String, in hierarchy: String) -> ScreenElement? {
    // Typed and typographic quotes are one: the system's "Don’t Allow" is found by "Don't Allow".
    func plain(_ text: String) -> String { text.replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"") }
    let byIdentifier = name.hasPrefix("#")
    let key = plain(byIdentifier ? String(name.dropFirst()) : name)
    let elements = screenElements(hierarchy)
    func value(_ e: ScreenElement) -> String? { (byIdentifier ? e.identifier : e.label).map(plain) }
    let tests: [(String) -> Bool] = [
        { $0 == key },
        { $0.caseInsensitiveCompare(key) == .orderedSame },
        { $0.localizedCaseInsensitiveContains(key) },
    ]
    for test in tests {
        let matches = elements.filter { value($0).map(test) ?? false }
        if let best = matches.first(where: { $0.type == "Button" }) ?? matches.first { return best }
    }
    // Last, what a field holds: the text typed into it.
    return byIdentifier ? nil : elements.first { $0.value.map(plain) == key }
}

/// The labels on screen closest to a name that wasn't found (sharing a word, or by edit distance), for the error.
func similarLabels(_ name: String, in hierarchy: String) -> [String] {
    let labels = Array(Set(screenElements(hierarchy).compactMap(\.label))).filter { !$0.isEmpty }
    return labels.sorted { editDistance($0, name) < editDistance($1, name) }.prefix(5).map { $0 }
}

/// A screen as a short list: what a scene can target, one element a line.
func summarize(_ hierarchy: String) -> String {
    screenElements(hierarchy).map { e in
        var line = e.type
        if let label = e.label { line += " '\(label)'" }
        if let identifier = e.identifier { line += " #\(identifier)" }
        if let value = e.value, !value.isEmpty { line += " = \(value)" }
        return line + " [\(e.point[0].fixed(1)), \(e.point[1].fixed(1))]"
    }.joined(separator: "\n")
}

/// The numbers a pattern's groups capture in a text.
func numbers(_ pattern: String, in text: String) -> [Double]? {
    guard let regex = try? NSRegularExpression(pattern: pattern),
          let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
    return (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text).flatMap { Double(text[$0]) } }
}

func resolve(_ target: Scene.Target, in hierarchy: String) throws -> [Double] {
    switch target {
    case .point(let x, let y): return [x, y]
    case .element(let name):
        guard let point = findElement(name, in: hierarchy) else {
            throw ShellError(description: "No element \"\(name)\" on screen (similar: \(similarLabels(name, in: hierarchy).joined(separator: ", "))); `showcase look --summary` lists them")
        }
        return point
    }
}

/// Points for the steps' elements, found by a rehearsal and kept next to the takes until something they depend on changes.
struct Targets: Codable {
    var fingerprint: String
    /// "<step index>:<element>" → point
    var points: [String: [Double]]
    /// Steps whose touch another app takes (a system alert), seen in the rehearsal.
    var system: Set<Int> = []

    /// What the points depend on. `place`: the device and the app's build, whose layouts differ.
    static func fingerprint(_ scene: Scene, place: String) -> String {
        struct Key: Encodable {
            var steps: [Scene.Step]; var prepare: [Scene.Step]; var arguments: [String]; var environment: [String: String]
            var bundleId: String; var setup: Scene.Setup; var orientation: String?; var place: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        // Waits count by presence only: a longer pause doesn't move an element, and `make` lengthens pauses itself.
        let steps = scene.steps.map { step -> Scene.Step in var step = step; if step.wait != nil { step.wait = 0 }; return step }
        let key = Key(steps: steps, prepare: scene.app.prepare, arguments: scene.app.arguments, environment: scene.app.environment,
                      bundleId: scene.app.bundleId, setup: scene.app.setup, orientation: scene.device.orientation, place: place)
        return String(decoding: (try? encoder.encode(key)) ?? Data(), as: UTF8.self)
    }

    /// The device and the installed app a scene plays on.
    static func place(_ scene: Scene) throws -> String {
        if let iphone = scene.device.iphone { return iphone }
        let simulator = try Simulator.resolve(scene.device.simulator)
        return "\(simulator.udid) \(simulator.build(of: scene.app.bundleId))"
    }

    func resolver(step index: Int) -> (Scene.Target) throws -> [Double] {
        { target in
            switch target {
            case .point(let x, let y): return [x, y]
            case .element(let name):
                guard let point = points["\(index):\(name)"] else { throw ShellError(description: "Element \"\(name)\" wasn't rehearsed") }
                return point
            }
        }
    }

    func isSystem(_ index: Int, _ step: Scene.Step) -> Bool { step.system ?? system.contains(index) }

    /// The scene's whole take as one command.
    func command(for scene: Scene) throws -> String {
        try scene.steps.enumerated().compactMap { i, step in try step.command(slowdown: scene.device.slowdown, resolver(step: i)) }.joined(separator: " ")
    }

    /// A stretch of the take sent to Xcode as one command.
    struct Part {
        var command: [String] = []
        /// Host seconds it takes to play.
        var length = 0.0
        /// The touches in it, by step, and when each step is due (host seconds from the part's start).
        var touches: [(step: Int, at: Double)] = []
        /// The element to wait for once it's played.
        var waitFor: Int?
    }

    /// The take as commands of at most `limit` seconds each, cut only at waits (a long wait is split across two) and
    /// where an element is waited for: Xcode times a synthesize call out after about a minute, and a slowed take
    /// (`device.slowdown`) runs several times longer than its scene. A cut costs the next call's ~1.6 s overhead, spent
    /// inside the wait.
    func parts(for scene: Scene, limit: Double = 30) throws -> [Part] {
        let slowdown = scene.device.slowdown
        var parts: [Part] = []
        var current = Part()
        func cut() { if !current.command.isEmpty || current.waitFor != nil { parts.append(current) }; current = Part() }
        for (i, step) in scene.steps.enumerated() {
            var seconds = step.duration * slowdown
            if step.waitFor != nil { current.waitFor = i; cut(); continue }
            if step.wait != nil {
                while current.length + seconds > limit {
                    let piece = limit - current.length
                    if piece > 0.01 { current.command.append("w \(piece.fixed(3))"); current.length += piece }
                    seconds -= max(0, piece)
                    cut()
                }
                if seconds > 0.0005 { current.command.append("w \(seconds.fixed(3))"); current.length += seconds }
                continue
            }
            guard let command = try step.command(slowdown: slowdown, resolver(step: i)) else { continue }
            // A touch the app can't log starts a command of its own: its time is known from when that's sent, while every
            // gesture before it in the same command would add 0.2–0.5 s of Xcode's own.
            if current.length + seconds > limit || (step.isTouch && isSystem(i, step) && !current.touches.isEmpty) { cut() }
            if step.isTouch { current.touches.append((i, current.length)) }
            current.command.append(command)
            current.length += seconds
        }
        cut()
        return parts
    }

    /// Seconds from sending a command to its first event, when no logged touch of the take tells.
    static let commandLead = 0.35

    /// The touches the app didn't log (`system`), as long after their command was sent as the logged ones that open
    /// theirs. `sent`: when each part went to Xcode, in host uptime.
    func estimated(_ parts: [Part], sent: [Double], logged: [TouchEvent], scene: Scene) throws -> [TouchEvent] {
        let began = logged.filter { $0.phase == "began" }.map(\.t).sorted()
        let leads = zip(parts, sent).compactMap { part, start -> Double? in
            guard let first = part.touches.first, !isSystem(first.step, scene.steps[first.step]) else { return nil }
            return began.first { $0 >= start }.map { $0 - start - first.at }
        }.sorted()
        let lead = leads.isEmpty ? Self.commandLead : leads[leads.count / 2]
        var events: [TouchEvent] = []
        for (k, part) in parts.enumerated() {
            for touch in part.touches where isSystem(touch.step, scene.steps[touch.step]) {
                let start = sent[k] + lead + touch.at
                for (f, finger) in try scene.steps[touch.step].planned(resolver(step: touch.step)).enumerated() {
                    events += finger.events(from: start, slowdown: scene.device.slowdown, id: "estimated-\(touch.step)-\(f)")
                }
            }
        }
        return events
    }
}

extension PlannedTouch {
    /// The finger's log as the app would have written it, a move every 60th of a second.
    func events(from start: Double, slowdown: Double, id: String) -> [TouchEvent] {
        func event(_ t: Double, _ phase: String) -> TouchEvent {
            let after = path.firstIndex { $0.t > t } ?? path.count - 1
            let (a, b) = (path[max(0, after - 1)], path[after])
            let f = b.t > a.t ? min(1, max(0, (t - a.t) / (b.t - a.t))) : 1
            return TouchEvent(t: start + t * slowdown, id: id, phase: phase, x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f)
        }
        let moves = stride(from: began + 1.0 / 60, to: ended, by: 1.0 / 60).map { $0 }
        let isMoving = path.contains { $0.x != path[0].x || $0.y != path[0].y }
        return [event(began, "began")] + (isMoving ? moves.map { event($0, "moved") } : []) + [event(ended, "ended")]
    }
}

/// The cached points, or a rehearsal: the take played step by step, each step's elements found in the hierarchy
/// Xcode captured after the steps before it (each call costs ~1.6 s, so steps without elements are chained), and every
/// `expect` checked.
func targets(for scene: Scene, variant: Scene.Variant?, home: URL) throws -> Targets {
    let fingerprint = Targets.fingerprint(scene, place: try Targets.place(scene))
    let needed = scene.steps.contains { $0.expect != nil || $0.targets.contains { if case .element = $0 { true } else { false } } }
    guard needed else { return Targets(fingerprint: fingerprint, points: [:]) }
    var hash: UInt64 = 0xcbf29ce484222325
    for byte in fingerprint.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
    let cache = home.appendingPathComponent("targets-\(String(hash, radix: 16)).json")
    if let data = try? Data(contentsOf: cache), let cached = try? JSONDecoder().decode(Targets.self, from: data),
       cached.fingerprint == fingerprint {
        return cached
    }
    log("Rehearsing to find the scene's elements…")
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("showcase-rehearsal-\(getpid()).jsonl")
    let app = try AppSession(scene: scene, variant: variant, touchLog: scratch, home: home)
    defer { try? FileManager.default.removeItem(at: scratch) }
    var result = Targets(fingerprint: fingerprint, points: [:])
    var pending: [String] = []
    func play() throws { if !pending.isEmpty { try app.run(pending.joined(separator: " ")); pending = [] } }
    func fail(_ what: String, _ name: String) -> ShellError {
        let dump = home.appendingPathComponent("rehearsal-hierarchy.txt")
        try? app.hierarchy.write(to: dump, atomically: true, encoding: .utf8)
        let front = app.hierarchy.contains("Application bundle identifier: \(scene.app.bundleId)\n") ? "" : "; \(scene.app.bundleId) isn't in front: it may have crashed, or a system screen covers it"
        return ShellError(description: "\(what)\(front) (similar: \(similarLabels(name, in: app.hierarchy).joined(separator: ", "))); the screen's hierarchy is in \(dump.path)")
    }
    /// The last step's expectations, due once the waits after it are over.
    var due: (step: Int, names: [String])?
    func checkDue() throws {
        guard let (i, names) = due else { return }
        due = nil
        try play()
        for name in names where !isMet(name, in: app.hierarchy) {
            throw fail("After \(scene.steps[i].id ?? "step \(i)"), \(name.hasPrefix("!") ? "still on screen" : "not on screen"): \"\(name)\"", name)
        }
    }
    for (i, step) in scene.steps.enumerated() {
        let name = step.id ?? "step \(i)"
        if step.wait == nil && step.waitFor == nil { try checkDue() }
        let elements = step.targets.compactMap { if case .element(let name) = $0 { name } else { nil } }
        if !elements.isEmpty {
            try play()
            for label in elements where result.points["\(i):\(label)"] == nil {
                guard let found = element(label, in: app.hierarchy) else { throw fail("No element \"\(label)\" on screen before \(name)", label) }
                result.points["\(i):\(label)"] = found.point
                let isSystem = found.bundleId.map { $0 != scene.app.bundleId } ?? false
                if isSystem { result.system.insert(i) }
                log("  \(name): \"\(label)\" at \(found.point.map { $0.fixed(1) }.joined(separator: ", "))" + (isSystem ? ", in \(found.bundleId!)" : ""))
            }
        }
        if let awaited = step.waitFor {
            try play()
            if !(try app.wait(for: step)) { throw fail("\"\(awaited)\" didn't come in \(step.waitTimeout.fixed(0)) s (\(name))", awaited) }
        }
        if let command = try step.command(slowdown: scene.device.slowdown, result.resolver(step: i)) { pending.append(command) }
        if let expect = step.expect { due = (i, (due?.names ?? []) + expect.names) }
    }
    try checkDue()
    try play()
    try JSONEncoder().encode(result).write(to: cache)
    return result
}

/// Plays the scene one step at a time on a fresh launch and prints what's on screen after each step (a missing
/// element is reported and the step skipped): the map for writing or fixing a scene in one call.
func explore(scene: Scene, variant: Scene.Variant?, full: Bool, home: URL) throws {
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("showcase-explore-\(getpid()).jsonl")
    let app = try AppSession(scene: scene, variant: variant, touchLog: scratch, home: home)
    defer { try? FileManager.default.removeItem(at: scratch) }
    print("== start\n" + (full ? app.hierarchy : summarize(app.hierarchy)))
    for (i, step) in scene.steps.enumerated() {
        let screen = app.hierarchy
        let name = step.id ?? "step \(i)"
        do {
            if let command = try step.command(slowdown: scene.device.slowdown, { try resolve($0, in: screen) }) { try app.run(command) }
            if !(try app.wait(for: step)) { print("== \(name): \"\(step.waitFor!)\" didn't come in \(step.waitTimeout.fixed(0)) s") }
        } catch {
            print("== \(name): skipped — \(error)")
            continue
        }
        if step.wait != nil && step.id == nil { continue }  // plain waits don't change what's listed
        for expected in step.expect?.names ?? [] where !isMet(expected, in: app.hierarchy) { print("== \(name): not yet as expected: \"\(expected)\"") }
        print("== after \(name)\n" + (full ? app.hierarchy : summarize(app.hierarchy)))
    }
}

func record(scene: Scene, variant: Scene.Variant?, targets: Targets, into directory: URL, home: URL) throws -> TakeInfo {
    if scene.device.iphone != nil { return try recordOnDevice(scene: scene, targets: targets, into: directory) }
    let fm = FileManager.default
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    let app = try AppSession(scene: scene, variant: variant, touchLog: directory.appendingPathComponent("touches.jsonl"), home: home)
    var targets = targets
    if !app.logsTouches { targets.system = Set(scene.steps.indices) }
    let parts = try targets.parts(for: scene)
    let video = directory.appendingPathComponent("capture.mp4")
    // The framebuffer (exact colors, 80 Mbit/s from the raw screen), or simctl's recorder if it can't be read.
    var source = scene.device.capture
    var recorder: CaptureRecorder = Recorder(udid: app.simulator.udid, output: video, codec: source == "framebuffer" ? "hevc" : source)
    if source == "framebuffer" {
        let framebuffer = FramebufferRecorder(udid: app.simulator.udid, output: video)
        do { try framebuffer.start(); recorder = framebuffer } catch {
            log("Framebuffer capture unavailable (\(error)); recording with simctl")
            source = "hevc"
            try recorder.start()
        }
    } else {
        try recorder.start()
    }
    let slowdown = scene.device.slowdown
    log("Recording; running \(scene.steps.count) steps" + (slowdown > 1 ? " with the app's time \(slowdown.fixed(1))× slower…" : "…"))
    Thread.sleep(forTimeInterval: 0.3 * slowdown)
    let start = uptime()
    var sent: [Double] = []
    do {
        for part in parts {
            sent.append(uptime())
            if !part.command.isEmpty { try app.run(part.command.joined(separator: " ")) }
            if let i = part.waitFor, !(try app.wait(for: scene.steps[i])) {
                throw TakeError(message: "\"\(scene.steps[i].waitFor!)\" didn't come in \(scene.steps[i].waitTimeout.fixed(0)) s")
            }
        }
    } catch {
        try? recorder.stop()
        throw error
    }
    let end = uptime()
    Thread.sleep(forTimeInterval: 0.4 * slowdown)
    // The hardware encoder now and then fails a long take's file ("The operation could not be completed"): another
    // take, not the end of `make`.
    do { try recorder.stop() } catch { throw TakeError(message: "\(error)") }
    app.mark("recorded")
    if let end = screenLayout(app.hierarchy)?.orientation, let start = app.orientation, end != start {
        throw TakeError(message: "the app turned from \(start) to \(end) during the take")
    }

    let info = TakeInfo(scene: scene.name, variant: variant?.name, simulator: app.simulator.udid, deviceType: app.simulator.deviceType,
                        command: parts.flatMap(\.command).joined(separator: " "), recordingStartedUptime: recorder.startedUptime,
                        synthesizeStartUptime: start, synthesizeEndUptime: end,
                        appTouches: scene.touches.show && scene.touches.style == "app", slowdown: slowdown > 1 ? slowdown : nil,
                        screenPoints: app.screen.map { [$0.width, $0.height] }, orientation: app.orientation, capture: source)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(info).write(to: directory.appendingPathComponent("take.json"))
    let events = loadTouches(app.touchLog).filter { $0.t >= recorder.startedUptime }
    let began = events.filter { $0.phase == "began" }.count
    let counted = scene.steps.enumerated().filter { !targets.isSystem($0.offset, $0.element) }
    let expected = counted.reduce(0) { $0 + $1.element.touchCount }
    let outside = scene.steps.reduce(0) { $0 + $1.touchCount } - expected
    let typed = events.filter { $0.phase == "type-began" }.count
    let typing = scene.steps.filter(\.isTyping).count
    let tilted = events.filter { $0.phase == "tilt-began" }.count
    let tilts = scene.steps.filter(\.isTilting).count
    log("Recorded \(began) of \(expected) touches" + (outside > 0 ? " and \(outside) outside the app" : "") + (typing > 0 ? ", \(typed) of \(typing) texts" : "")
        + " in \((end - start).fixed(1)) s → \(directory.path)")
    if began != expected {
        throw TakeError(message: "the app received \(began) touches, the scene has \(expected)")
    }
    if events.contains(where: { $0.phase == "type-failed" }) {
        throw TakeError(message: "nothing could take the text: no text field was focused when typing started")
    }
    if typed != typing {
        throw TakeError(message: "\(typed) of \(typing) texts were typed")
    }
    if tilted != tilts {
        throw TakeError(message: "\(tilted) of \(tilts) tilts were played")
    }
    // The screen after the last action: what's expected after it (earlier expectations held in the rehearsal, and a take
    // that strayed from it seldom ends in the same place).
    if let last = scene.steps.lastIndex(where: { $0.actions.contains { $0 != "wait" && $0 != "waitFor" } }) {
        for name in scene.steps[last...].flatMap({ $0.expect?.names ?? [] }) where !isMet(name, in: app.hierarchy) {
            throw TakeError(message: "it ended \(name.hasPrefix("!") ? "with" : "without") \"\(name.hasPrefix("!") ? String(name.dropFirst()) : name)\" on screen")
        }
    }
    if outside > 0 {
        let encoder = JSONEncoder()
        let lines = try targets.estimated(parts, sent: sent, logged: events, scene: scene).map { String(decoding: try encoder.encode($0), as: UTF8.self) + "\n" }
        var written = (try? String(contentsOf: app.touchLog, encoding: .utf8)) ?? ""
        written += lines.joined()
        try written.write(to: app.touchLog, atomically: true, encoding: .utf8)
    }
    return info
}

struct TakeError: Error, CustomStringConvertible {
    var message: String
    var description: String { "Take failed: \(message)" }
}
