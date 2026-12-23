import Foundation

/// Repository root, found from this file's compile-time path (showcase is a local tool).
let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

func uptime() -> Double { Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9 }

struct ShellError: Error, CustomStringConvertible {
    var description: String
}

@discardableResult
func run(_ launchPath: String, _ arguments: [String], environment: [String: String]? = nil, quiet: Bool = false) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: launchPath)
    process.arguments = arguments
    if let environment {
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    }
    let out = Pipe()
    process.standardOutput = out
    process.standardError = quiet ? FileHandle.nullDevice : out
    try process.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    if process.terminationStatus != 0 {
        throw ShellError(description: "\(launchPath) \(arguments.joined(separator: " ")) failed (\(process.terminationStatus)): \(text)")
    }
    return text
}

func xcrun(_ arguments: [String], environment: [String: String]? = nil) throws -> String {
    try run("/usr/bin/xcrun", arguments, environment: environment)
}

func log(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

extension Double {
    func fixed(_ digits: Int = 2) -> String { String(format: "%.\(digits)f", self) }
}
