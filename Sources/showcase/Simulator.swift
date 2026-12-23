import Foundation

struct Simulator {
    let udid: String
    let name: String
    let deviceType: String

    /// The simulator by UDID or name, or the booted one; boots it if needed.
    static func resolve(_ query: String?) throws -> Simulator {
        let json = try xcrun(["simctl", "list", "devices", "-j"])
        let root = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
        let runtimes = root["devices"] as! [String: [[String: Any]]]
        let all = runtimes.flatMap { $0.value }.filter { ($0["isAvailable"] as? Bool) ?? true }
        let pick: [String: Any]?
        if let query {
            pick = all.first { ($0["udid"] as? String) == query }
                ?? all.first { ($0["name"] as? String) == query && ($0["state"] as? String) == "Booted" }
                ?? all.first { ($0["name"] as? String) == query }
        } else {
            pick = all.first { ($0["state"] as? String) == "Booted" }
        }
        guard let device = pick, let udid = device["udid"] as? String else {
            throw ShellError(description: "No simulator matches \(query ?? "booted")")
        }
        if (device["state"] as? String) != "Booted" {
            log("Booting \(device["name"] ?? udid)…")
            _ = try? xcrun(["simctl", "boot", udid])
            _ = try xcrun(["simctl", "bootstatus", udid, "-b"])
        }
        let type = (device["deviceTypeIdentifier"] as? String ?? "").replacingOccurrences(of: "com.apple.CoreSimulator.SimDeviceType.", with: "")
        return Simulator(udid: udid, name: device["name"] as? String ?? udid, deviceType: type)
    }

    /// "discharging" at 100%: a full battery without the charging bolt ("charged" and "charging" both draw it).
    /// Cleared first: an override equal to the one recorded doesn't always reach the screen (after the simulator
    /// rebooted, `list` showed "discharging" while the status bar drew the Mac's own power, charging, all take long).
    func overrideStatusBar(_ arguments: [String]?) throws {
        let args = arguments ?? ["--time", "9:41", "--batteryState", "discharging", "--batteryLevel", "100",
                                 "--cellularBars", "4", "--wifiBars", "3"]
        _ = try xcrun(["simctl", "status_bar", udid, "clear"])
        _ = try xcrun(["simctl", "status_bar", udid, "override"] + args)
    }

    /// "light" or "dark".
    func setAppearance(_ appearance: String) throws {
        _ = try xcrun(["simctl", "ui", udid, "appearance", appearance])
    }

    func appearance() -> String? {
        (try? xcrun(["simctl", "ui", udid, "appearance"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func launch(_ app: Scene.App, environment: [String: String]) throws {
        var env: [String: String] = [:]
        for (key, value) in app.environment.merging(environment, uniquingKeysWith: { $1 }) {
            env["SIMCTL_CHILD_" + key] = value
        }
        _ = try xcrun(["simctl", "launch", "--terminate-running-process", udid, app.bundleId] + app.arguments, environment: env)
    }

    func terminate(_ bundleId: String) { _ = try? run("/usr/bin/xcrun", ["simctl", "terminate", udid, bundleId], quiet: true) }

    /// The preferences daemon keeps values in memory: stopped, it starts again reading the files.
    func stopPreferences() {
        _ = try? run("/usr/bin/xcrun", ["simctl", "spawn", udid, "launchctl", "stop", "com.apple.cfprefsd.xpc.daemon"], quiet: true)
        usleep(300_000)
    }

    /// Changes with every build of the app installed: its executable's path and date.
    func build(of bundleId: String) -> String {
        guard let app = try? run("/usr/bin/xcrun", ["simctl", "get_app_container", udid, bundleId, "app"], quiet: true).trimmingCharacters(in: .whitespacesAndNewlines),
              let bundle = Bundle(path: app), let executable = bundle.executablePath,
              let date = try? FileManager.default.attributesOfItem(atPath: executable)[.modificationDate] as? Date else { return "" }
        return "\(bundle.object(forInfoDictionaryKey: "CFBundleVersion") ?? "") \(date.timeIntervalSince1970)"
    }

    /// Path of the app's data container.
    func dataContainer(_ bundleId: String) throws -> String {
        try xcrun(["simctl", "get_app_container", udid, bundleId, "data"]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// `simctl io recordVideo` at the display's native cadence (120 Hz on ProMotion devices, variable rate).
final class Recorder {
    private let process = Process()
    private let errors = Pipe()
    private(set) var startedUptime: Double = 0

    init(udid: String, output: URL, codec: String = "h264") {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["simctl", "io", udid, "recordVideo", "--codec", codec, "--force", output.path]
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
    }

    func start() throws {
        try process.run()
        // simctl prints "Recording started" once frames flow; its moment is a first guess of the video's origin.
        let deadline = Date().addingTimeInterval(15)
        var buffer = ""
        while Date() < deadline {
            let chunk = errors.fileHandleForReading.availableData
            if chunk.isEmpty { usleep(20_000); continue }
            buffer += String(decoding: chunk, as: UTF8.self)
            if buffer.contains("Recording started") { startedUptime = uptime(); return }
        }
        throw ShellError(description: "simctl recordVideo did not start: \(buffer)")
    }

    func stop() {
        process.interrupt()
        process.waitUntilExit()
    }
}
