import Foundation

/// A physical iPhone's screen over USB, recorded by the `showcase-iphone` helper (built next to showcase; see its
/// source): inside showcase, which links CoreSimulator and runs an async main, CoreMediaIO only ever showed the phone
/// as its Continuity cameras, never its screen, from any thread. `warmUp` waits until the phone sends frames (it
/// switches its USB configuration into screen capture first); frames are written from `start` on, and the video's
/// time zero is the host uptime of its first frame.
final class DeviceScreenRecorder: CaptureRecorder {
    private let output: URL
    private let process = Process()
    private let input = Pipe()
    private let lines = LineReader()
    private(set) var startedUptime: Double = 0
    private(set) var frames = 0

    init(output: URL) {
        self.output = output
    }

    func warmUp() throws {
        let helper = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent("showcase-iphone")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw ShellError(description: "No \(helper.path): `swift build -c release` in the showcase repository builds it")
        }
        process.executableURL = helper
        process.arguments = [output.path]
        process.standardInput = input
        let out = Pipe()
        process.standardOutput = out
        lines.attach(out.fileHandleForReading)
        try process.run()
        let line = try lines.next(timeout: 45)
        guard line.hasPrefix("ready") else { throw ShellError(description: "iPhone capture: \(line)") }
        log("iPhone screen: \(line.dropFirst(6)), frames coming")
    }

    func start() throws {
        input.fileHandleForWriting.write(Data("start\n".utf8))
    }

    func stop() throws {
        input.fileHandleForWriting.write(Data("stop\n".utf8))
        let line = try lines.next(timeout: 30)
        process.waitUntilExit()
        let parts = line.split(separator: " ")
        guard parts.first == "done", parts.count >= 4, let first = Double(parts[1]) else { throw ShellError(description: "iPhone capture: \(line)") }
        startedUptime = first
        frames = Int(parts[2]) ?? 0
        if let dropped = Int(parts[3]), dropped > 0 { log("iPhone capture: \(frames) frames, \(dropped) dropped") }
    }
}

/// Lines from a pipe, waited for with a timeout.
private final class LineReader {
    private var buffer = Data()
    private var ready: [String] = []
    private let lock = NSCondition()

    func attach(_ handle: FileHandle) {
        handle.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let data = handle.availableData
            self.lock.lock()
            if data.isEmpty { self.ready.append("error the helper exited"); handle.readabilityHandler = nil }
            self.buffer.append(data)
            while let newline = self.buffer.firstIndex(of: 10) {
                self.ready.append(String(decoding: self.buffer[self.buffer.startIndex..<newline], as: UTF8.self))
                self.buffer.removeSubrange(self.buffer.startIndex...newline)
            }
            self.lock.broadcast()
            self.lock.unlock()
        }
    }

    func next(timeout: TimeInterval) throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        lock.lock(); defer { lock.unlock() }
        while ready.isEmpty {
            guard lock.wait(until: deadline) else { throw ShellError(description: "iPhone capture: no answer in \(Int(timeout)) s") }
        }
        return ready.removeFirst()
    }
}

/// A take on a physical iPhone (`device.iphone`). Xcode's device interaction drives simulators only ("Supported: iOS
/// Simulator 27.0+"), so the touches are played by a UI test bundle in the app's project (`device.runner`, its
/// `.xctestrun`; the app project's `ShowcaseRunner`) through `xcodebuild test-without-building`: it launches the app,
/// lets it settle, runs the preparation and the steps in the same command syntax, and prints "SHOWCASE <mark> <device
/// uptime> <device wall clock>" lines. The touch log comes from the app itself (no dylib can be injected on a
/// device: the app project's `Showcase/ShowcaseTouches.m`, on when the runner sets SHOWCASE_DEVICE_TOUCH_LOG), pulled
/// with devicectl from its Documents; its device times are brought to the Mac's through both wall clocks (NTP, a few
/// ms apart), and the corner marker it flashes on each touch-down aligns it to the video exactly, as on the simulator.
/// Not available on a device: `slowdown`, typing, the status bar override (the phone shows its own).
func recordOnDevice(scene: Scene, targets: Targets, into directory: URL) throws -> TakeInfo {
    let fm = FileManager.default
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    guard let udid = scene.device.iphone, let runner = scene.device.runner else {
        throw ShellError(description: "device.iphone needs device.runner (the .xctestrun of the app's runner)")
    }
    guard !scene.steps.contains(where: \.isTyping) && !scene.app.prepare.contains(where: \.isTyping) else {
        throw ShellError(description: "Typing isn't supported on a physical iPhone")
    }
    guard !scene.steps.contains(where: { $0.waitFor != nil || $0.button != nil }) else {
        throw ShellError(description: "waitFor and button steps aren't supported on a physical iPhone: its runner plays the take as one command")
    }
    if scene.device.slowdown > 1 { log("Note: slowdown applies to simulators only; recording at the app's own speed") }
    let runnerPath = URL(fileURLWithPath: (runner as NSString).expandingTildeInPath).path
    guard fm.fileExists(atPath: runnerPath) else { throw ShellError(description: "No runner at \(runnerPath): build the app's runner for testing first") }

    let video = directory.appendingPathComponent("capture.mp4")
    let recorder = DeviceScreenRecorder(output: video)
    try recorder.warmUp()

    let command = try targets.command(for: scene)
    let prepare = try scene.app.prepare.compactMap { try $0.command { target in
        guard case .point(let x, let y) = target else { throw ShellError(description: "Preparation on an iPhone takes points, not elements") }
        return [x, y]
    } }.joined(separator: " ")
    let arguments = String(decoding: try JSONSerialization.data(withJSONObject: scene.app.arguments), as: UTF8.self)
    var environment = ProcessInfo.processInfo.environment
    for (key, value) in ["BUNDLE": scene.app.bundleId, "ARGUMENTS": arguments, "SETTLE": String(scene.app.settle),
                         "PREPARE": prepare, "COMMAND": command] {
        environment["TEST_RUNNER_SHOWCASE_" + key] = value
    }

    // The Mac's wall clock against its uptime, for bringing the device's times over.
    let macWallMinusUptime = Date().timeIntervalSince1970 - uptime()
    var marks: [String: (uptime: Double, wall: Double)] = [:]
    var errors: [String] = []
    var buffer = Data()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    process.arguments = ["xcodebuild", "test-without-building", "-xctestrun", runnerPath, "-destination", "id=\(udid)"]
    process.environment = environment
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    let lock = NSLock()
    var transcript = ""
    pipe.fileHandleForReading.readabilityHandler = { handle in
        let data = handle.availableData
        guard !data.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 10) {
            // Trimmed: the device's lines end in "\r\n", and a last field with "\r" read as no number.
            let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            buffer.removeSubrange(buffer.startIndex...newline)
            transcript += line + "\n"
            guard line.hasPrefix("SHOWCASE ") else { continue }
            let parts = line.split(separator: " ").map(String.init)
            if parts.count >= 4, let device = Double(parts[2]), let wall = Double(parts[3]) {
                marks[parts[1]] = (device, wall)
                // Writing starts as the app launches: xcodebuild's own preparation before that takes ~1.5 minutes.
                if parts[1] == "launched" { try? recorder.start() }
            } else if parts.count >= 2, parts[1] == "error" {
                errors.append(parts.dropFirst(2).joined(separator: " "))
            }
        }
    }
    log("Recording on the iPhone (xcodebuild prepares the runner first, ~1.5 min)…")
    try process.run()
    process.waitUntilExit()
    pipe.fileHandleForReading.readabilityHandler = nil
    Thread.sleep(forTimeInterval: 0.4)
    lock.lock()
    try? transcript.write(to: directory.appendingPathComponent("runner.log"), atomically: true, encoding: .utf8)
    let launched = marks["launched"] != nil
    lock.unlock()
    guard process.terminationStatus == 0, launched else {
        try? recorder.stop()
        throw TakeError(message: "the runner failed (\(process.terminationStatus)); its output is in \(directory.appendingPathComponent("runner.log").path)")
    }
    try recorder.stop()
    if !errors.isEmpty { throw TakeError(message: "the runner: \(errors.joined(separator: "; "))") }
    guard let stepsStart = marks["steps-start"], let stepsEnd = marks["steps-end"] else {
        throw TakeError(message: "the runner reported no steps (runner.log)")
    }

    // The app's touch log, device times → the Mac's uptime through each one's wall clock.
    let pulled = directory.appendingPathComponent("device-touches.jsonl")
    _ = try xcrun(["devicectl", "device", "copy", "from", "--device", udid, "--domain-type", "appDataContainer",
                   "--domain-identifier", scene.app.bundleId, "--source", "Documents/showcase-touches.jsonl", "--destination", pulled.path])
    let raw = loadTouches(pulled)
    guard let sync = raw.first(where: { $0.phase == "sync" }) else { throw TakeError(message: "the app's touch log has no sync line") }
    let deviceWallMinusUptime = sync.x - sync.t
    func host(_ deviceUptime: Double) -> Double { deviceUptime + deviceWallMinusUptime - macWallMinusUptime }
    let events = raw.filter { $0.phase != "sync" && $0.t >= stepsStart.uptime - 0.5 }.map { e -> TouchEvent in
        var e = e; e.t = host(e.t); return e
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    let lines = try events.map { String(decoding: try encoder.encode($0), as: UTF8.self) }.joined(separator: "\n")
    try (lines + "\n").write(to: directory.appendingPathComponent("touches.jsonl"), atomically: true, encoding: .utf8)

    let info = TakeInfo(scene: scene.name, variant: nil, simulator: udid, deviceType: "iPhone", command: command,
                        recordingStartedUptime: recorder.startedUptime,
                        synthesizeStartUptime: stepsStart.wall - macWallMinusUptime, synthesizeEndUptime: stepsEnd.wall - macWallMinusUptime,
                        appTouches: false, slowdown: nil, physical: true)
    let pretty = JSONEncoder()
    pretty.outputFormatting = [.prettyPrinted, .sortedKeys]
    try pretty.encode(info).write(to: directory.appendingPathComponent("take.json"))
    let began = events.filter { $0.phase == "began" }.count
    let expected = scene.steps.reduce(0) { $0 + $1.touchCount }
    log("Recorded \(began) of \(expected) touches in \((stepsEnd.uptime - stepsStart.uptime).fixed(1)) s, \(recorder.frames) frames → \(directory.path)")
    if began != expected { throw TakeError(message: "the app received \(began) touches, the scene has \(expected)") }
    return info
}
