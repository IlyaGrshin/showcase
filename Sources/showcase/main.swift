import CoreImage
import Foundation

let usage = """
showcase — app demo videos from the iOS Simulator

  showcase make <scene.json> [--draft] [--variant V]
                                               record a take (per variant), then render it
  showcase record <scene.json> [--variant V]   record a take (simulator + Xcode touches)
  showcase render <scene.json> [--take DIR] [--variant V] [--draft] [--watch] [--out FILE]
                                               render the latest (or given) take; --draft: half size, hardware
                                               encoder (~3 s); --watch: render again whenever the scene changes
  showcase check <scene.json> [--take DIR] [--variant V]
                                               the take's plan: cut, speeds, stutters, loop (no render)
  showcase preview <scene.json> [--take DIR] [--variant V] [--output NAME]
                                               play the take as composed (draft), recomposed on every save;
                                               space plays/pauses, ←/→ step a frame, drag the timeline to scrub
  showcase sheet <video.mp4> [--every S] [--out FILE]
                                               contact sheet of a video
  showcase look [--do "<command>"] [--find LABEL]… [--summary] [--simulator NAME|UDID]
                                               the screen's UI hierarchy (hitPoints) and a screenshot path, after an
                                               optional command or scene step; --find prints only those elements
  showcase launch <scene.json> [--variant V]   launch the app as a take would and print its first screen
  showcase explore <scene.json> [--full] [--variant V]
                                               play the scene step by step, listing the screen's elements after each
  showcase clean <scene.json> [--keep N]       delete the scene's failed and stuttering takes and outdated element points;
                                               --keep: also all but the N newest takes of each variant
  showcase approve [project.xcodeproj]         ask Xcode to approve showcase's access to its tools (once)

A scene's files live next to it: <scene dir>/<name>/takes/<time>/ and <scene dir>/<name>/<name>.mp4.
"""

func option(_ name: String, in args: [String]) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func renderMode(_ args: [String]) -> RenderMode {
    // --preview is the old name of --draft.
    RenderMode(draft: args.contains("--draft") || args.contains("--preview"), encoderOverride: option("--encoder", in: args))
}

func sceneHome(_ scenePath: String, _ scene: Scene) -> URL {
    URL(fileURLWithPath: scenePath).deletingLastPathComponent().appendingPathComponent(scene.name)
}

/// Where a variant's takes live: `takes/` for the scene as written, `takes-<variant>/` for a variant.
func takesDirectory(_ home: URL, _ variant: Scene.Variant?) -> URL {
    home.appendingPathComponent(variant.map { "takes-\($0.name)" } ?? "takes")
}

/// The newest usable take: failed (".failed") and stuttering (".stutter") ones are skipped.
func latestTake(_ home: URL, _ variant: Scene.Variant?) throws -> URL {
    let takes = takesDirectory(home, variant)
    let names = try FileManager.default.contentsOfDirectory(atPath: takes.path).filter { !$0.hasPrefix(".") && !$0.contains(".") }.sorted()
    guard let last = names.last else { throw ShellError(description: "No takes in \(takes.path); run showcase record first") }
    return takes.appendingPathComponent(last)
}

/// The variants a command works on: all of the scene's (or the one --variant names), or the scene as written.
func variants(_ scene: Scene, _ args: [String]) throws -> [Scene.Variant?] {
    if let name = option("--variant", in: args) {
        guard let variant = scene.variants.first(where: { $0.name == name }) else {
            throw ShellError(description: "No variant \(name); the scene has \(scene.variants.map(\.name).joined(separator: ", "))")
        }
        return [variant]
    }
    return scene.variants.isEmpty ? [nil] : scene.variants
}

func describe(_ stutters: [Stutter]) -> String {
    var parts = stutters.filter { !$0.slowMotion }.map { "\($0.at.fixed(2)) s (\(Int($0.ms.rounded())) ms)" }
    let slow = stutters.filter(\.slowMotion)
    if let first = slow.first, let last = slow.last {
        parts.append("slow motion repeats frames at \(first.at.fixed(2))–\(last.at.fixed(2)) s (the app drew there at a lower rate)")
    }
    return parts.joined(separator: ", ")
}

func doRecord(_ path: String, variant: Scene.Variant?) async throws -> URL {
    let written = try Scene.load(path)
    var scene = written.applying(variant)
    let home = sceneHome(path, written)
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    let fm = FileManager.default
    try fm.createDirectory(at: home, withIntermediateDirectories: true)
    // Variants that differ only in appearance share one rehearsal.
    let targets = try targets(for: scene, variant: variant, home: home)
    // A take whose touches didn't all reach the app is kept as "<time>.failed" and recorded again (3 attempts).
    // One that stutters during motion is kept as "<time>.stutter" and recorded again up to stutterRetakes
    // times; if none is clean, the one with the least stutter is used.
    var failures = 0
    var stuttering: [(URL, Double)] = []
    var previousStutterSteps = Set<Int>()
    while true {
        let take = takesDirectory(home, variant).appendingPathComponent(formatter.string(from: Date()))
        do {
            _ = try record(scene: scene, variant: variant, targets: targets, into: take, home: home)
        } catch let error as TakeError {
            try? fm.moveItem(at: take, to: take.appendingPathExtension("failed"))
            failures += 1
            log("\(error)" + (failures < 3 ? "; recording again" : ""))
            if failures == 3 { throw error }
            continue
        }
        let plan = try await TakePlan.make(scene: scene, take: take)
        if plan.stutters.contains(where: \.slowMotion) { log("Note: \(describe(plan.stutters.filter(\.slowMotion)))") }
        let captured = plan.stutters.filter { !$0.slowMotion && $0.ms >= scene.video.stutterThreshold }
        let minor = plan.stutters.filter { !$0.slowMotion && $0.ms < scene.video.stutterThreshold }
        if captured.isEmpty {
            log(minor.isEmpty ? "Capture is smooth" : "Capture is smooth enough (short holes at \(describe(minor)))")
            return take
        }
        let total = captured.reduce(0) { $0 + $1.ms }
        log("Capture stutters at \(describe(captured))")
        // The same step stuttering twice in a row gets more room before it: in one app a swipe sent while the
        // list was still decelerating froze in half the takes.
        let stutterSteps = Set(captured.compactMap { stutter -> Int? in
            let starts = plan.spans.indices.map { plan.outputTime(plan.spans[$0].start) }
            guard let touch = starts.indices.last(where: { starts[$0] <= stutter.at + 0.15 }) else { return nil }
            let touchStepIndices = scene.steps.indices.flatMap { Array(repeating: $0, count: scene.steps[$0].touchCount) }
            return touch < touchStepIndices.count ? touchStepIndices[touch] : nil
        })
        for index in stutterSteps.intersection(previousStutterSteps) where index > 0 && scene.steps[index - 1].wait != nil {
            scene.steps[index - 1].wait! += 0.3
            log("\(scene.steps[index].id ?? "Step \(index)") stuttered twice: 0.3 s more before it (\(scene.steps[index - 1].wait!.fixed(1)) s); put that in the scene to keep it")
        }
        previousStutterSteps = stutterSteps
        let parked = take.appendingPathExtension("stutter")
        try fm.moveItem(at: take, to: parked)
        stuttering.append((parked, total))
        if stuttering.count > scene.video.stutterRetakes {
            let best = stuttering.min { $0.1 < $1.1 }!.0
            let restored = best.deletingPathExtension()
            try fm.moveItem(at: best, to: restored)
            log("No smooth take in \(stuttering.count); using \(restored.lastPathComponent), the least stuttering")
            return restored
        }
        log("Recording again for a smooth capture")
    }
}

/// Records every variant, restoring the simulator's appearance afterwards if a variant changed it.
func doRecordAll(_ path: String, _ args: [String], then render: (@Sendable (Scene.Variant?, URL, Bool) async throws -> Void)? = nil) async throws {
    let scene = try Scene.load(path)
    let list = try variants(scene, args)
    var restore: (Simulator, String)?
    if list.contains(where: { $0?.appearance != nil }) {
        let simulator = try Simulator.resolve(scene.device.simulator)
        if let current = simulator.appearance() {
            restore = (simulator, current)
            Cleanup.add("appearance") { try? simulator.setAppearance(current) }
        }
    }
    // Each variant renders while the next one records (at background priority); the last one in the foreground.
    var rendering: Task<Void, Error>?
    for (i, variant) in list.enumerated() {
        if let restore, variant?.appearance == nil { try restore.0.setAppearance(restore.1) }
        let take: URL
        do { take = try await doRecord(path, variant: variant) } catch {
            // The takes before it are fine: let their render finish.
            do { try await rendering?.value } catch { log("showcase: \(error)") }
            throw error
        }
        guard let render else { print(take.path); continue }
        try await rendering?.value
        if i < list.count - 1 {
            rendering = Task.detached(priority: .background) { try await render(variant, take, true) }
        } else {
            rendering = nil
            try await render(variant, take, false)
        }
    }
    try await rendering?.value
}

/// The file `--out` names for one of several variants: "demo.mp4" → "demo-dark.mp4".
func outputPath(_ out: String?, variant: Scene.Variant?, of count: Int) -> String? {
    guard let out, count > 1, let variant else { return out }
    let url = URL(fileURLWithPath: out)
    return url.deletingPathExtension().path + "-\(variant.name)." + (url.pathExtension.isEmpty ? "mp4" : url.pathExtension)
}

/// Deletes what `record` leaves behind: failed and stuttering takes, points of rehearsals the scene has outgrown, and
/// with `keep`, takes older than the newest ones.
func clean(_ path: String, keep: Int?) throws {
    let scene = try Scene.load(path)
    let home = sceneHome(path, scene)
    let fm = FileManager.default
    var doomed: [URL] = []
    for variant in [nil] + scene.variants.map(Optional.some) {
        let directory = takesDirectory(home, variant)
        let names = ((try? fm.contentsOfDirectory(atPath: directory.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        let parked = names.filter { $0.hasSuffix(".failed") || $0.hasSuffix(".stutter") }
        let takes = names.filter { !$0.contains(".") && fm.fileExists(atPath: directory.appendingPathComponent($0).appendingPathComponent("take.json").path) }
        doomed += (parked + (keep.map { takes.dropLast($0) } ?? [])).map { directory.appendingPathComponent($0) }
    }
    let place = try? Targets.place(scene)
    let current = Set(([nil] + scene.variants.map(Optional.some)).map { Targets.fingerprint(scene.applying($0), place: place ?? "") })
    for name in (try? fm.contentsOfDirectory(atPath: home.path)) ?? [] where name.hasPrefix("targets-") && name.hasSuffix(".json") {
        let file = home.appendingPathComponent(name)
        guard place != nil, let data = try? Data(contentsOf: file) else { continue }
        if (try? JSONDecoder().decode(Targets.self, from: data)).map({ !current.contains($0.fingerprint) }) ?? true { doomed.append(file) }
    }
    for url in doomed {
        try fm.removeItem(at: url)
        print("deleted \(url.path)")
    }
    if doomed.isEmpty { print("nothing to delete") }
}

func doRender(_ path: String, variant: Scene.Variant?, take: URL?, mode: RenderMode, out: String?) async throws {
    let written = try Scene.load(path)
    let scene = written.applying(variant)
    let home = sceneHome(path, written)
    let takeDir = try take ?? latestTake(home, variant)
    let base = written.name + (variant.map { "-\($0.name)" } ?? "")
    let suffix = mode.draft ? "-draft" : ""
    var targets = [RenderTarget(output: nil, url: out.map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(base + suffix + ".mp4"), sheet: nil)]
    for output in scene.video.outputs {
        targets.append(RenderTarget(output: output, url: home.appendingPathComponent("\(base)-\(output.name)\(suffix).mp4"), sheet: nil))
    }
    for i in targets.indices {
        targets[i].sheet = targets[i].url.deletingPathExtension().appendingPathExtension("sheet.png")
        try FileManager.default.createDirectory(at: targets[i].url.deletingLastPathComponent(), withIntermediateDirectories: true)
    }
    let reports = try await render(scene: scene, take: takeDir, targets: targets, mode: mode)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    for report in reports {
        try encoder.encode(report).write(to: URL(fileURLWithPath: report.output).deletingPathExtension().appendingPathExtension("json"))
    }
    let first = reports[0]
    if !first.stutters.isEmpty { log("Stutters: \(describe(first.stutters))") }
    if first.interpolatedFrames > 0 { log("Smoothed: \(first.interpolatedFrames) in-between frames from VideoToolbox") }
    if first.motionBlurredFrames > 0 { log("Motion blur: \(first.motionBlurredFrames) frames") }
    log("\(takeDir.lastPathComponent) → \(reports.map { URL(fileURLWithPath: $0.output).lastPathComponent }.joined(separator: ", ")): \(first.frames) frames, \(first.seconds.fixed(2)) s at \(first.fps) fps, \(first.renderSeconds.fixed(1)) s")
    for report in reports { print(report.output) }
}

/// Renders, then again on every save of the scene file (polled: editors replace files rather than write them).
func watch(_ path: String, variant: Scene.Variant?, take: URL?, mode: RenderMode, out: String?) async throws -> Never {
    func modified() -> Date? { try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date }
    var seen = modified()
    while true {
        do { try await doRender(path, variant: variant, take: take, mode: mode, out: out) } catch { log("showcase: \(error)") }
        log("Watching \(path)…")
        while modified() == seen || modified() == nil { try await Task.sleep(nanoseconds: 250_000_000) }
        seen = modified()
    }
}

let args = Array(CommandLine.arguments.dropFirst())
Cleanup.install()
do {
    switch args.first {
    case "record":
        guard args.count > 1 else { throw ShellError(description: usage) }
        try await doRecordAll(args[1], args)
    case "render":
        guard args.count > 1 else { throw ShellError(description: usage) }
        let take = option("--take", in: args).map { URL(fileURLWithPath: $0) }
        let list = try variants(try Scene.load(args[1]), args)
        if args.contains("--watch") {
            try await watch(args[1], variant: list[0], take: take, mode: renderMode(args), out: option("--out", in: args))
        }
        for variant in list {
            try await doRender(args[1], variant: variant, take: take, mode: renderMode(args), out: outputPath(option("--out", in: args), variant: variant, of: list.count))
        }
    case "make":
        guard args.count > 1 else { throw ShellError(description: usage) }
        let (path, mode, out) = (args[1], renderMode(args), option("--out", in: args))
        let count = try variants(try Scene.load(path), args).count
        try await doRecordAll(path, args) { variant, take, background in
            var mode = mode
            mode.background = background
            try await doRender(path, variant: variant, take: take, mode: mode, out: outputPath(out, variant: variant, of: count))
        }
    case "preview":
        guard args.count > 1 else { throw ShellError(description: usage) }
        let written = try Scene.load(args[1])
        let variant = try variants(written, args)[0]
        let take = try option("--take", in: args).map { URL(fileURLWithPath: $0) } ?? latestTake(sceneHome(args[1], written), variant)
        try await runPreview(path: args[1], variant: variant, take: take, output: option("--output", in: args))
    case "check":
        // A take's plan without rendering: cut, speeds, stutters and the loop.
        guard args.count > 1 else { throw ShellError(description: usage) }
        let written = try Scene.load(args[1])
        let variant = try variants(written, args)[0]
        let scene = written.applying(variant)
        let take = try option("--take", in: args).map { URL(fileURLWithPath: $0) } ?? latestTake(sceneHome(args[1], written), variant)
        let plan = try await TakePlan.make(scene: scene, take: take)
        print("take \(take.lastPathComponent): \(plan.spans.count) touches, \(plan.timeline.duration.fixed(2)) s out of \(plan.thumbs.duration.fixed(2)) s captured")
        for segment in plan.timeline.segments {
            print("  keep \(segment.start.fixed(3))–\(segment.end.fixed(3)) s" + (segment.rate == 1 ? "" : " at \(segment.rate.fixed(2))×"))
        }
        print(plan.stutters.isEmpty ? "smooth" : "stutters: \(describe(plan.stutters))")
        print("loop difference \(plan.loopDifference.fixed(2))/255")
        if let range = ProcessInfo.processInfo.environment["SHOWCASE_DEBUG_TIMES"]?.split(separator: ",").compactMap({ Double($0) }), range.count == 2 {
            for i in plan.thumbs.times.indices where plan.thumbs.times[i] >= range[0] && plan.thumbs.times[i] <= range[1] {
                print("  frame \(i) raw \(plan.thumbs.times[i].fixed(4)) dejittered \(plan.frameTimes[i].fixed(4)) change \(plan.thumbs.change(i).fixed(2))")
            }
        }
    case "sheet":
        guard args.count > 1 else { throw ShellError(description: usage) }
        let video = URL(fileURLWithPath: args[1])
        let out = option("--out", in: args).map { URL(fileURLWithPath: $0) } ?? video.deletingPathExtension().appendingPathExtension("sheet.png")
        try await contactSheet(video: video, output: out, every: Double(option("--every", in: args) ?? "0.5") ?? 0.5)
        print(out.path)
    case "background":  // debugging: showcase background <name> <out.png>
        let image = Background.make(.named(args[1]), size: CGSize(width: 1920, height: 1920))
        let context = CIContext()
        try context.writePNGRepresentation(of: image, to: URL(fileURLWithPath: args[2]), format: .RGBA8,
                                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
    case "look":
        // The current screen for writing a scene: its UI hierarchy (hitPoints in screen points) and a screenshot,
        // after an optional command (--do "t 250 240", the device-interaction syntax, or a scene step's JSON).
        // --find "Label" (repeatable) prints just those elements' points.
        let simulator = try Simulator.resolve(option("--simulator", in: args))
        let bridge = try XcodeBridge()
        let session = try bridge.startSession(device: simulator.udid, name: "Showcase Look \(Int(Date().timeIntervalSince1970))")
        defer { bridge.endSession(session) }
        var command = option("--do", in: args) ?? "w 0.1"
        if command.hasPrefix("{") {
            let problems = SceneCheck.problems(try JSONSerialization.jsonObject(with: Data(command.utf8)), SceneCheck.step)
            if !problems.isEmpty { throw ShellError(description: "The step: " + problems.joined(separator: "; ")) }
            let step = try JSONDecoder().decode(Scene.Step.self, from: Data(command.utf8))
            guard !step.isSignal, step.waitFor == nil else { throw ShellError(description: "look plays touches, buttons and waits only") }
            command = try step.command { try resolve($0, in: bridge.synthesizeReading(session: session, command: "w 0.05")) } ?? "w 0.1"
        }
        // A session's first command places its points as on an upright device; an app held sideways needs one before.
        if args.contains("--do") { try bridge.synthesize(session: session, command: "w 0.05") }
        let result = try bridge.synthesize(session: session, command: command + " w 0.3")
        let hierarchy = (result["hierarchyPath"] as? String).flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? ""
        let finds = args.indices.filter { args[$0] == "--find" && $0 + 1 < args.count }.map { args[$0 + 1] }
        if finds.isEmpty {
            print(args.contains("--summary") ? summarize(hierarchy) : hierarchy)
        } else {
            for name in finds {
                print("\(name): " + (findElement(name, in: hierarchy).map { "[\($0[0].fixed(1)), \($0[1].fixed(1))]" } ?? "not on screen"))
            }
        }
        if let screenshot = result["screenshotPath"] as? String { print("screenshot: \(screenshot)") }
    case "inputtest":  // debugging: showcase inputtest <scene> [runs] — late input without recording the screen
        guard args.count > 1 else { throw ShellError(description: usage) }
        let scene = try Scene.load(args[1])
        let runs = args.count > 2 ? Int(args[2]) ?? 3 : 3
        let cache = sceneHome(args[1], scene)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let targets = try targets(for: scene, variant: nil, home: cache)
        for run in 1...runs {
            let log = FileManager.default.temporaryDirectory.appendingPathComponent("showcase-inputtest-\(getpid())-\(run).jsonl")
            let app = try AppSession(scene: scene, variant: nil, touchLog: log, home: cache)
            let start = uptime()
            try app.bridge.synthesize(session: app.session, command: try targets.command(for: scene))
            var last: [String: TouchEvent] = [:]
            var stalls: [String] = []
            for e in loadTouches(log).filter({ $0.t >= start }) {
                if e.phase != "began", let p = last[e.id], e.t - p.t > 0.08, hypot(e.x - p.x, e.y - p.y) > 10 {
                    stalls.append("\((p.t - start).fixed(2)) s +\(Int((e.t - p.t) * 1000)) ms")
                }
                last[e.id] = e.phase == "ended" ? nil : e
            }
            print("run \(run): " + (stalls.isEmpty ? "no late input" : stalls.joined(separator: ", ")))
        }
    case "explore":
        guard args.count > 1 else { throw ShellError(description: usage) }
        let written = try Scene.load(args[1])
        let variant = try variants(written, args)[0]
        let home = sceneHome(args[1], written)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try explore(scene: written.applying(variant), variant: variant, full: args.contains("--full"), home: home)
    case "launch":
        // Launches the app as a take would (the scene's arguments, the touch dylib, its preparation) and prints
        // the first screen's hierarchy: the start for exploring with look --do.
        guard args.count > 1 else { throw ShellError(description: usage) }
        let written = try Scene.load(args[1])
        let variant = try variants(written, args)[0]
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("showcase-launch-\(getpid()).jsonl")
        let app = try AppSession(scene: written.applying(variant), variant: variant, touchLog: log, home: nil)
        print(app.hierarchy)
    case "probe":  // debugging: showcase probe <log> "<command>" [count] — call timings vs logged touches
        let simulator = try Simulator.resolve(nil)
        let bridge = try XcodeBridge()
        let session = try bridge.startSession(device: simulator.udid, name: "Showcase Probe \(Int(Date().timeIntervalSince1970))")
        defer { bridge.endSession(session) }
        let logURL = URL(fileURLWithPath: args[1])
        for _ in 0..<(args.count > 3 ? Int(args[3]) ?? 3 : 3) {
            let a = uptime()
            try bridge.synthesize(session: session, command: args[2])
            let b = uptime()
            usleep(2_000_000)
            let touches = loadTouches(logURL).filter { $0.t > a - 1 && $0.phase != "moved" }
            print("call \((b - a).fixed(2)) s; touches at", touches.map { "\($0.phase) +\(($0.t - a).fixed(2))" }.joined(separator: ", "))
        }
    case "clean":
        guard args.count > 1 else { throw ShellError(description: usage) }
        let keep = option("--keep", in: args)
        if let keep, (Int(keep) ?? 0) < 1 { throw ShellError(description: "--keep takes a number of takes, 1 or more") }
        try clean(args[1], keep: keep.flatMap(Int.init))
    case "approve":
        let project = args.count > 1 ? args[1] : FileManager.default.currentDirectoryPath
        let bridge = try XcodeBridge()
        print(try bridge.openWorkspace(project))
    default:
        print(usage)
    }
    Cleanup.run()
} catch {
    log("showcase: \(error)")
    Cleanup.run()
    exit(1)
}
