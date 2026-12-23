import Foundation

/// The scene file checked before it's decoded: decoding ignores keys it doesn't know, so a misspelled action was a
/// step that did nothing and a misspelled framing showed the whole phone. Every problem is reported at once, with its
/// place in the file and the closest valid name.
enum SceneCheck {
    indirect enum Shape {
        case any
        case object([String: Shape])
        case list(Shape)
        case oneOf([String])
        /// An object of this shape, or any value that isn't an object.
        case objectOrValue([String: Shape])
    }

    static let shot: Shape = .object(["framing": .oneOf(framings), "at": .any, "offset": .any, "move": .any, "scale": .any, "focus": .any])
    static let encoder: Shape = .object(["kind": .oneOf(["x264", "videotoolbox", "none"]), "crf": .any, "preset": .any, "profile": .any,
                                         "level": .any, "bitrateMbps": .any])
    static let background: Shape = .objectOrValue([
        "points": .list(.object(["at": .any, "color": .any])), "power": .any,
        "stops": .list(.object(["at": .any, "color": .any])), "from": .any, "to": .any, "saturation": .any,
    ])
    static let framings = ["top", "bottom", "full", "custom"]
    static let actions = ["tap", "doubleTap", "press", "drag", "swipe", "pinch", "type", "tilt", "button", "wait", "waitFor"]
    static let drag: [String: Shape] = ["from": .any, "to": .any, "hold": .any, "duration": .any, "rest": .any, "via": .any]
    static let swipe: [String: Shape] = ["from": .any, "to": .any, "duration": .any]
    static let step: Shape = .object([
        "id": .any, "tap": .any, "doubleTap": .any, "hold": .any, "press": .object(["at": .any, "duration": .any]),
        "drag": .object(drag), "swipe": .object(swipe),
        "pinch": .object(["at": .any, "from": .any, "to": .any, "angle": .any, "rotate": .any, "hold": .any, "duration": .any, "rest": .any]),
        "type": .any, "cps": .any, "tilt": .object(["to": .any, "duration": .any, "response": .any]),
        "button": .oneOf(Scene.Step.buttons.keys.sorted()), "wait": .any, "waitFor": .any, "timeout": .any, "expect": .any, "system": .any,
    ])
    static let touches: [String: Shape] = [
        "show": .any, "style": .oneOf(["glass", "app"]), "color": .any, "scale": .any, "opacity": .any, "blur": .any, "speed": .any,
        "curve": .oneOf(["spring", "ease"]), "preset": .oneOf(["project", "renders"]), "damping": .any, "alpha": .any, "size": .any,
    ]
    static let video: [String: Shape] = [
        "size": .any, "fps": .any, "background": background, "frame": .any, "model": .any, "modelVariant": .any, "modelColor": .any,
        "shadow": .any, "frameTint": .any, "lead": .any, "tail": .any, "maxIdle": .any, "camera": .list(shot), "loopCrossfade": .any,
        "loopMatch": .any,
        "speed": .list(.object(["at": .any, "offset": .any, "duration": .any, "rate": .any, "ramp": .any, "interpolate": .any])),
        "stutterRetakes": .any, "stutterThreshold": .any, "smooth": .any, "encoder": encoder, "color": .oneOf(["p3", "srgb"]),
        "motionBlur": .any, "superResolution": .any,
        "outputs": .list(.object(["name": .any, "size": .any, "camera": .list(shot), "background": background, "frame": .any, "shadow": .any,
                                  "frameTint": .any, "loopCrossfade": .any, "encoder": encoder])),
    ]
    static let scene: Shape = .object([
        "name": .any, "style": .any,
        "device": .object(["simulator": .any, "statusBar": .any, "capture": .oneOf(["framebuffer", "hevc", "h264"]), "slowdown": .any,
                           "orientation": .oneOf(Scene.Device.orientations), "iphone": .any, "runner": .any]),
        "app": .object(["bundleId": .any, "arguments": .any, "environment": .any, "settle": .any, "prepare": .list(step),
                        "setup": .object(["state": .oneOf(["keep", "restore", "clean"]), "permissions": .any, "before": .any, "openURL": .any])]),
        "touches": .object(touches), "steps": .list(step), "video": .object(video),
        "variants": .list(.object(["name": .any, "appearance": .oneOf(["light", "dark"]), "language": .any, "arguments": .any, "environment": .any])),
    ])
    static let style: Shape = .object(["touches": .object(touches), "video": .object(video),
                                       "pace": .object(["drag": .object(drag), "swipe": .object(swipe)])])

    /// Unknown keys and values outside their lists.
    static func problems(_ value: Any, _ shape: Shape, at path: String = "") -> [String] {
        func place(_ key: String) -> String { path.isEmpty ? key : "\(path).\(key)" }
        func object(_ fields: [String: Shape], _ dictionary: [String: Any]) -> [String] {
            dictionary.keys.sorted().flatMap { key -> [String] in
                guard let field = fields[key] else {
                    return ["\(place(key)): unknown key" + suggestion(key, fields.keys.sorted())]
                }
                return problems(dictionary[key]!, field, at: place(key))
            }
        }
        if value is NSNull { return [] }
        switch shape {
        case .any: return []
        case .objectOrValue(let fields): return (value as? [String: Any]).map { object(fields, $0) } ?? []
        case .object(let fields):
            guard let dictionary = value as? [String: Any] else { return ["\(path): expected an object"] }
            return object(fields, dictionary)
        case .list(let element):
            guard let list = value as? [Any] else { return ["\(path): expected a list"] }
            return list.enumerated().flatMap { problems($0.element, element, at: "\(path)[\($0.offset)]") }
        case .oneOf(let names):
            guard let name = value as? String, names.contains(name) else {
                return ["\(path): \(value) isn't one of \(names.joined(separator: ", "))"]
            }
            return []
        }
    }

    static func suggestion(_ name: String, _ names: [String]) -> String {
        guard let best = names.min(by: { editDistance($0, name) < editDistance($1, name) }), editDistance(best, name) <= max(2, name.count / 3) else {
            return " (known: \(names.joined(separator: ", ")))"
        }
        return " (did you mean \"\(best)\"?)"
    }

    /// What the keys alone can't show: one action a step, points and colors in shape, anchors naming a step.
    static func problems(in scene: Scene) -> [String] {
        var found: [String] = []
        var ids: [String: Int] = [:]
        func check(_ steps: [Scene.Step], _ list: String) {
            for (i, step) in steps.enumerated() {
                let place = "\(list)[\(i)]" + (step.id.map { " \"\($0)\"" } ?? "")
                let actions = step.actions
                if actions.isEmpty && step.expect == nil { found.append("\(place): no action (one of \(Self.actions.joined(separator: ", ")))") }
                if actions.count > 1 { found.append("\(place): one action a step, not \(actions.joined(separator: " and "))") }
                if step.hold != nil && step.tap == nil { found.append("\(place): \"hold\" goes with a tap") }
                if step.cps != nil && step.type == nil { found.append("\(place): \"cps\" goes with \"type\"") }
                if step.timeout != nil && step.waitFor == nil { found.append("\(place): \"timeout\" goes with \"waitFor\"") }
                if step.system != nil && !step.isTouch { found.append("\(place): \"system\" goes with a touch") }
                if step.wait.map({ $0 < 0 }) == true { found.append("\(place): a wait can't be negative") }
                if let tilt = step.tilt, tilt.to.count != 2 { found.append("\(place): tilt.to is [pitch, roll]") }
                if let pinch = step.pinch, pinch.from <= 0 || pinch.to <= 0 { found.append("\(place): pinch from and to are the fingers' distance in points") }
            }
        }
        check(scene.app.prepare, "app.prepare")
        check(scene.steps, "steps")
        for (i, step) in scene.app.prepare.enumerated() where step.waitFor != nil || step.button != nil || step.system == true || step.expect != nil {
            found.append("app.prepare[\(i)]: waitFor, button, system and expect belong in steps")
        }
        for step in scene.steps { if let id = step.id { ids[id, default: 0] += 1 } }
        for (id, count) in ids.sorted(by: { $0.key < $1.key }) where count > 1 { found.append("steps: \(count) steps have the id \"\(id)\"") }
        let anchors = Set(scene.steps.filter(\.isAnchor).compactMap(\.id))
        func anchor(_ at: String, _ place: String) {
            if at == "start" || at == "end" { return }
            let id = at.hasSuffix(".end") ? String(at.dropLast(4)) : at
            if anchors.contains(id) { return }
            found.append("\(place): " + (ids[id] != nil ? "\"\(id)\" is a step without a time of its own (a wait or a button)"
                                                        : "no step \"\(id)\"" + suggestion(id, anchors.sorted())))
        }
        func look(_ camera: [Scene.Shot], _ background: Scene.BackgroundSpec?, _ size: [Int], _ place: String) {
            for (i, shot) in camera.enumerated() where i > 0 { anchor(shot.at, "\(place).camera[\(i)].at") }
            for (i, shot) in camera.enumerated() where shot.focus.map({ $0.count != 2 }) == true { found.append("\(place).camera[\(i)].focus: [x, y] or \"touch\"") }
            if size.count != 2 || size.contains(where: { $0 <= 0 || $0 % 2 != 0 }) { found.append("\(place).size: two positive even numbers") }
            switch background {
            case .named(let name) where !Background.names.contains(name) && !isHex(name):
                found.append("\(place).background: no background \"\(name)\"" + suggestion(name, Background.names))
            case .mesh(let mesh):
                for (i, p) in mesh.points.enumerated() where p.at.count != 2 || !isHex(p.color) { found.append("\(place).background.points[\(i)]: at is [x, y], color RRGGBB") }
            case .gradient(let g):
                if g.stops.count < 2 || g.from.count != 2 || g.to.count != 2 { found.append("\(place).background: two stops or more, from and to as [x, y]") }
                for (i, s) in g.stops.enumerated() where !isHex(s.color) { found.append("\(place).background.stops[\(i)].color: RRGGBB") }
            default: break
            }
        }
        let video = scene.video
        look(video.camera, video.background, video.size, "video")
        for output in video.outputs { look(output.camera ?? [], output.background, output.size ?? video.size, "video.outputs \"\(output.name)\"") }
        for (i, speed) in video.speed.enumerated() {
            anchor(speed.at, "video.speed[\(i)].at")
            if speed.rate <= 0 || speed.duration <= 0 { found.append("video.speed[\(i)]: rate and duration above 0") }
        }
        if video.fps <= 0 { found.append("video.fps: above 0") }
        for (name, color) in [("touches.color", scene.touches.color), ("video.modelColor", video.modelColor)] {
            if let color, !isHex(color) { found.append("\(name): RRGGBB, not \"\(color)\"") }
        }
        for (name, list) in [("variants", scene.variants.map(\.name)), ("video.outputs", video.outputs.map(\.name))] where Set(list).count != list.count {
            found.append("\(name): names must differ")
        }
        // The names become files and folders, some of which `clean` deletes: they stay beside the scene.
        for (place, name) in [("name", scene.name)] + scene.variants.map({ ("variants", $0.name) }) + video.outputs.map({ ("video.outputs", $0.name) })
        where name.isEmpty || name == "." || name == ".." || name.contains("/") || name.contains("\0") {
            found.append("\(place): \"\(name)\" can't name a file (no \"/\", not empty, \".\" or \"..\")")
        }
        return found
    }

    static func isHex(_ text: String) -> Bool {
        let digits = text.hasPrefix("#") ? text.dropFirst() : Substring(text)
        return digits.count == 6 && digits.allSatisfy(\.isHexDigit)
    }
}

/// Edits (a letter added, dropped, replaced, or two swapped) that turn one name into the other, ignoring case.
func editDistance(_ a: String, _ b: String) -> Int {
    let a = Array(a.lowercased()), b = Array(b.lowercased())
    var d = (0...a.count).map { i in (0...b.count).map { i == 0 ? $0 : $0 == 0 ? i : 0 } }
    for i in a.indices {
        for j in b.indices {
            d[i + 1][j + 1] = min(d[i][j + 1] + 1, d[i + 1][j] + 1, d[i][j] + (a[i] == b[j] ? 0 : 1))
            if i > 0, j > 0, a[i] == b[j - 1], a[i - 1] == b[j] { d[i + 1][j + 1] = min(d[i + 1][j + 1], d[i - 1][j - 1] + 1) }
        }
    }
    return d[a.count][b.count]
}
