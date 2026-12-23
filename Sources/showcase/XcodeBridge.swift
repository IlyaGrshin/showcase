import Foundation

/// A minimal MCP client for Xcode's own `xcrun mcpbridge`: device-interaction sessions synthesize touches
/// through Xcode (reliable on glass buttons and menus, unlike HID tools), one chained command per take.
/// The first use asks for approval in Xcode (`showcase approve` opens a project to trigger it).
final class XcodeBridge {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var nextId = 0
    private var buffer = Data()

    init() throws {
        // Through the stable relay (see Bridge/main.swift), which is what Xcode's approval sticks to.
        process.executableURL = try XcodeBridge.relay()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        _ = try request("initialize", ["protocolVersion": "2025-06-18", "capabilities": [String: Any](),
                                        "clientInfo": ["name": "showcase", "version": "1.0"]])
        try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
    }

    deinit { process.terminate() }

    static let relayPath = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("showcase/showcase-bridge")

    /// The relay binary, compiled from Bridge/main.swift the first time and then left alone.
    static func relay() throws -> URL {
        let fm = FileManager.default
        if fm.isExecutableFile(atPath: relayPath.path) { return relayPath }
        try fm.createDirectory(at: relayPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        log("Building the Xcode relay (once; Xcode will ask to approve it)…")
        _ = try xcrun(["swiftc", "-O", repoRoot.appendingPathComponent("Bridge/main.swift").path, "-o", relayPath.path])
        return relayPath
    }

    private func send(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(0x0A)
        do { try input.fileHandleForWriting.write(contentsOf: data) } catch { throw ShellError(description: "Xcode's bridge closed (\(error.localizedDescription))") }
    }

    /// The bridge's next line; an error once `deadline` passes (an Xcode with a dialog open never answers).
    private func readLine(until deadline: Double, waitingFor what: String) throws -> Data {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                if !line.isEmpty { return Data(line) }
                continue
            }
            var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let left = deadline - uptime()
            guard left > 0 else { throw ShellError(description: "Xcode didn't answer in time (\(what)): see if it shows a dialog, or restart it") }
            if poll(&descriptor, 1, Int32(min(left, 1) * 1000) + 1) <= 0 { continue }
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { throw ShellError(description: "mcpbridge closed") }
            buffer.append(chunk)
        }
    }

    func request(_ method: String, _ params: [String: Any], timeout: Double = 120) throws -> [String: Any] {
        nextId += 1
        let id = nextId
        try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        let deadline = uptime() + timeout
        let what = (params["name"] as? String) ?? method
        while true {
            let object = try JSONSerialization.jsonObject(with: try readLine(until: deadline, waitingFor: what)) as? [String: Any] ?? [:]
            if (object["id"] as? Int) == id {
                if let error = object["error"] { throw ShellError(description: "\(method): \(error)") }
                return object["result"] as? [String: Any] ?? [:]
            }
        }
    }

    /// Calls an Xcode tool; returns its text content, throwing on a tool error.
    @discardableResult
    func call(_ tool: String, _ arguments: [String: Any]) throws -> String {
        let result = try request("tools/call", ["name": tool, "arguments": arguments])
        let text = ((result["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String } ?? []).joined(separator: "\n")
        if (result["isError"] as? Bool) == true {
            throw ShellError(description: "\(tool): \(text)")
        }
        return text
    }

    func startSession(device: String, name: String) throws -> String {
        let text: String
        do {
            text = try call("DeviceInteractionStartSession", ["deviceIdentifier": device, "sessionIdentifier": name])
        } catch let error as ShellError {
            // A session left open (an interrupted run) holds the device: end it and start again.
            guard let range = error.description.range(of: #"session with key '[^']+'"#, options: .regularExpression) else { throw error }
            let stale = String(error.description[range].dropFirst("session with key '".count).dropLast())
            log("Ending a stale Xcode session \(stale)")
            endSession(stale)
            // The failed attempt used up its name.
            text = try call("DeviceInteractionStartSession", ["deviceIdentifier": device, "sessionIdentifier": name + " Retry"])
        }
        if let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let key = object["interactionSessionKey"] as? String ?? object["interactSessionKey"] as? String {
            return key
        }
        return name
    }

    /// Runs a command; Xcode answers with JSON that names the screenshot and UI hierarchy it captured after it.
    @discardableResult
    func synthesize(session: String, command: String) throws -> [String: Any] {
        let text = try call("DeviceInteractionSynthesize", ["interactSessionKey": session, "interactionCommand": command])
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:]
    }

    /// Runs a command and returns the UI hierarchy Xcode captured after it.
    func synthesizeReading(session: String, command: String) throws -> String {
        let result = try synthesize(session: session, command: command)
        guard let path = result["hierarchyPath"] as? String else { return "" }
        return (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    }

    func endSession(_ session: String) {
        _ = try? request("tools/call", ["name": "DeviceInteractionEndSession", "arguments": ["interactionSessionKey": session]], timeout: 10)
    }

    /// Opens a project through the bridge, which is what makes Xcode ask the user to approve this client.
    func openWorkspace(_ path: String) throws -> String {
        try call("XcodeOpenWorkspace", ["path": path])
    }
}
