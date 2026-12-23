// Relays stdio to `xcrun mcpbridge`. Xcode approves an MCP client by the executable that runs the bridge,
// and an ad-hoc signed binary changes with every build (even a changed package setting rebuilt it). showcase
// compiles this file once into ~/Library/Application Support/showcase/showcase-bridge and never again, so the
// approval survives any rebuild of showcase. Delete that binary only to re-approve on purpose.
import Foundation

let child = Process()
child.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
child.arguments = ["mcpbridge"]
child.standardInput = FileHandle.standardInput
child.standardOutput = FileHandle.standardOutput
child.standardError = FileHandle.standardError
try child.run()
child.waitUntilExit()
exit(child.terminationStatus)
