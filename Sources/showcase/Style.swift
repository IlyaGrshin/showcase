import Foundation

/// A look and pace shared by scenes (`"style"`): a JSON file with the scene's own `touches` and `video` keys and the
/// gestures' `pace`, laid under what the scene says. Taste lives in these files; the code's defaults are neutral.
enum Style {
    static let fallback = "house"

    /// A name in the repository's `styles`, or a path to a JSON file next to the scene.
    static func url(_ name: String, scene: URL) -> URL {
        name.contains("/") || name.hasSuffix(".json")
            ? URL(fileURLWithPath: (name as NSString).expandingTildeInPath, relativeTo: scene.deletingLastPathComponent())
            : repoRoot.appendingPathComponent("styles/\(name).json")
    }

    static func load(_ name: String, scene: URL) throws -> [String: Any] {
        let file = url(name, scene: scene)
        guard let data = try? Data(contentsOf: file) else {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: repoRoot.appendingPathComponent("styles").path)) ?? [])
                .filter { $0.hasSuffix(".json") }.map { String($0.dropLast(5)) }.sorted()
            throw ShellError(description: "No style \"\(name)\" (\(file.path)); there are \(names.joined(separator: ", "))")
        }
        guard let style = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ShellError(description: "\(file.path) isn't an object") }
        let problems = SceneCheck.problems(style, SceneCheck.style)
        if !problems.isEmpty { throw ShellError(description: "\(file.path):\n  " + problems.joined(separator: "\n  ")) }
        return style
    }

    /// The scene over the style.
    static func apply(_ style: [String: Any], to scene: [String: Any]) -> [String: Any] {
        var scene = scene
        var touches = style["touches"] as? [String: Any] ?? [:]
        // The plain disc drawn in the app has a gray of its own; a style's color is the glass ring's.
        if (scene["touches"] as? [String: Any])?["style"] as? String == "app" { touches["color"] = nil }
        scene["touches"] = merge(touches, scene["touches"] as? [String: Any] ?? [:])
        scene["video"] = merge(style["video"] as? [String: Any] ?? [:], scene["video"] as? [String: Any] ?? [:])
        if let pace = style["pace"] as? [String: [String: Any]] {
            func paced(_ steps: Any?) -> Any? {
                (steps as? [[String: Any]])?.map { step in
                    var step = step
                    for (gesture, values) in pace { if let own = step[gesture] as? [String: Any] { step[gesture] = merge(values, own) } }
                    return step
                }
            }
            scene["steps"] = paced(scene["steps"]) ?? scene["steps"]
            if var app = scene["app"] as? [String: Any], let prepare = paced(app["prepare"]) { app["prepare"] = prepare; scene["app"] = app }
        }
        return scene
    }

    static func merge(_ base: [String: Any], _ over: [String: Any]) -> [String: Any] {
        base.merging(over) { a, b in
            // A background is one thing: a scene's gradient isn't mixed with the style's mesh.
            guard let a = a as? [String: Any], let b = b as? [String: Any], a["points"] == nil, a["stops"] == nil else { return b }
            return merge(a, b)
        }
    }
}
