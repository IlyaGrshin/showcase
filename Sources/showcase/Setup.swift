import Foundation

/// What a run changed on the simulator and has to put back, run when showcase ends: normally, on an error or on ^C.
enum Cleanup {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var actions: [(String, () -> Void)] = []
    nonisolated(unsafe) private static var sources: [DispatchSourceSignal] = []

    /// Registers an action once per key.
    static func add(_ key: String, _ action: @escaping () -> Void) {
        lock.lock(); defer { lock.unlock() }
        if !actions.contains(where: { $0.0 == key }) { actions.append((key, action)) }
    }

    static func run() {
        lock.lock()
        let pending = actions
        actions = []
        lock.unlock()
        for (_, action) in pending.reversed() { action() }
    }

    /// ^C and `kill` clean up too. A tool that stops reading (ffmpeg, Xcode's bridge) makes a write fail instead of
    /// ending the process.
    static func install() {
        signal(SIGPIPE, SIG_IGN)
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { run(); exit(128 + number) }
            source.resume()
            sources.append(source)
        }
    }
}

/// The app's data between takes (`app.setup.state`): copied aside before the first launch, laid back (or left empty)
/// before every launch, and laid back at the end, so takes start alike and the app is left as it was found. Its app
/// groups and the keychain, which the simulator keeps for all apps, aren't covered.
struct AppData {
    let simulator: Simulator
    let bundleId: String
    let container: URL
    let copy: URL
    private var marker: URL { copy.appendingPathExtension("complete") }

    init(simulator: Simulator, bundleId: String, home: URL) throws {
        self.simulator = simulator
        self.bundleId = bundleId
        container = URL(fileURLWithPath: try simulator.dataContainer(bundleId))
        copy = home.appendingPathComponent(".state-\(bundleId)-\(simulator.udid)")
    }

    /// Everything but the container manager's own file.
    static func contents(_ directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { !$0.lastPathComponent.hasPrefix(".com.apple.") }
    }

    /// A copy left by a run that was killed is the app's own data: it's kept, not replaced by what that run left behind.
    func save() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: marker.path) { log("The app's data from an interrupted run is in \(copy.path); starting from it"); return }
        simulator.terminate(bundleId)
        simulator.stopPreferences()  // writes what it held
        try? fm.removeItem(at: copy)
        try fm.createDirectory(at: copy, withIntermediateDirectories: true)
        for item in try Self.contents(container) { try fm.copyItem(at: item, to: copy.appendingPathComponent(item.lastPathComponent)) }
        try Data().write(to: marker)
    }

    /// The app's data as it was saved, or none.
    func lay(empty: Bool) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: marker.path) else { throw ShellError(description: "No saved data for \(bundleId)") }
        simulator.terminate(bundleId)
        simulator.stopPreferences()
        for item in try Self.contents(container) { try fm.removeItem(at: item) }
        if empty {
            for name in ["Documents", "Library/Caches", "Library/Preferences", "tmp"] {
                try fm.createDirectory(at: container.appendingPathComponent(name), withIntermediateDirectories: true)
            }
        } else {
            for item in try Self.contents(copy) { try fm.copyItem(at: item, to: container.appendingPathComponent(item.lastPathComponent)) }
        }
    }

    func finish() {
        do {
            try lay(empty: false)
            try FileManager.default.removeItem(at: marker)
            try FileManager.default.removeItem(at: copy)
        } catch { log("The app's data wasn't put back (\(error)); it's in \(copy.path)") }
    }
}

extension Scene.Setup {
    /// Before a launch: the app's data, permissions and the scene's own commands.
    func prepare(simulator: Simulator, bundleId: String, home: URL) throws {
        if state != "keep" {
            let data = try AppData(simulator: simulator, bundleId: bundleId, home: home)
            if !Self.saved.contains(data.copy.path) {
                try data.save()
                Self.saved.insert(data.copy.path)
                Cleanup.add(data.copy.path) { data.finish() }
            }
            try data.lay(empty: state == "clean")
        }
        for (service, action) in permissions.sorted(by: { $0.key < $1.key }) {
            _ = try xcrun(["simctl", "privacy", simulator.udid, action, service, bundleId])
        }
        for command in before {
            log("app.setup.before: \(command)")
            try run("/bin/sh", ["-c", command], environment: ["SIMULATOR_UDID": simulator.udid, "BUNDLE_ID": bundleId])
        }
    }

    nonisolated(unsafe) private static var saved = Set<String>()
}
