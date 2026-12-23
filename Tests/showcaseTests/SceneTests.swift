import CoreGraphics
import Foundation
import Testing
@testable import showcase

private func scene(_ json: String) throws -> Scene {
    let written = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
    return try Scene.decode(written, name: "test", at: URL(fileURLWithPath: "/tmp/test.json"))
}

private func problem(_ json: String) -> String {
    do { _ = try scene(json); return "" } catch { return "\(error)" }
}

private func steps(_ list: String, _ more: String = "") -> String {
    #"{"name": "t", "app": {"bundleId": "a.b"}, "steps": ["# + list + "]" + more + "}"
}

private let point: (Scene.Target) throws -> [Double] = { target in
    if case .point(let x, let y) = target { return [x, y] }
    return [10, 20]
}

@Suite struct Validation {
    @Test func reportsEveryProblemWithItsPlace() {
        let text = problem(steps(#"{"tpa": [1, 2]}, {"tap": [1, 2], "swipe": {"from": [0, 0], "to": [0, 9]}}"#, #", "video": {"camera": [{"framing": "botom"}]}"#))
        #expect(text.contains("steps[0].tpa: unknown key (did you mean \"tap\"?)"))
        #expect(text.contains("video.camera[0].framing: botom isn't one of"))
    }

    @Test(arguments: ["", ".", "..", "../other", "/tmp/x"])
    func namesStayBesideTheScene(name: String) throws {
        #expect(problem(steps("", #", "variants": [{"name": "\#(name)"}]"#)).contains("variants: \"\(name)\" can't name a file"))
        #expect(problem(steps("", #", "video": {"outputs": [{"name": "\#(name)"}]}"#)).contains("video.outputs: \"\(name)\" can't name a file"))
        var named = try scene(steps(""))
        named.name = name
        #expect(SceneCheck.problems(in: named).contains { $0.hasPrefix("name: ") })
    }

    @Test func oneActionAStep() {
        #expect(problem(steps(#"{"tap": [1, 2], "wait": 1}"#)).contains("one action a step"))
        #expect(problem(steps(#"{"id": "x"}"#)).contains("no action"))
        #expect(problem(steps(#"{"expect": "Done"}"#)).isEmpty)
    }

    @Test func anchorsNameAStep() {
        let text = problem(steps(#"{"id": "send", "tap": [1, 2]}"#, #", "video": {"camera": [{"framing": "top"}, {"framing": "full", "at": "sent"}]}"#))
        #expect(text.contains("no step \"sent\" (did you mean \"send\"?)"))
    }

    @Test func unknownBackground() {
        #expect(problem(steps("", #", "video": {"background": "graphit"}"#)).contains("did you mean \"graphite\""))
        #expect(problem(steps("", ##", "video": {"background": "#FF8800"}"##)).isEmpty)
    }

    /// The scenes on this Mac, which aren't in the repository.
    @Test(arguments: ((try? FileManager.default.contentsOfDirectory(atPath: repoRoot.appendingPathComponent("scenes").path)) ?? []).filter { $0.hasSuffix(".json") })
    func localScenesLoad(file: String) throws {
        _ = try Scene.load(repoRoot.appendingPathComponent("scenes/\(file)").path)
    }
}

@Suite struct Styles {
    @Test func houseUnlessTheSceneSaysOtherwise() throws {
        #expect(try scene(steps("")).video.loopCrossfade == 0.45)
        let own = try scene(steps(#"{"swipe": {"from": [0, 0], "to": [0, 9]}}"#, #", "video": {"loopCrossfade": 0.1}"#))
        #expect(own.video.loopCrossfade == 0.1)
        #expect(own.video.frameTint == 0.35)
        #expect(own.touches.color == "4BA0FF")
    }

    @Test func neutral() throws {
        let neutral = try scene(steps("", #", "style": "neutral""#))
        #expect(neutral.video.loopCrossfade == 0 && neutral.video.frameTint == 0 && neutral.touches.color == nil)
    }

    @Test func backgroundsArentMixed() {
        let merged = Style.merge(["background": ["points": [1]]], ["background": ["stops": [2]]])
        #expect((merged["background"] as? [String: Any])?.keys.sorted() == ["stops"])
    }
}

@Suite struct Commands {
    @Test func gestures() throws {
        let s = try scene(steps(#"{"tap": [1, 2]}, {"doubleTap": [3, 4]}, {"button": "home"}, {"pinch": {"at": [100, 100], "from": 50, "to": 200, "angle": 0}}, {"waitFor": "Done"}"#)).steps
        #expect(try s.map { try $0.command(point) } == [
            "t 1.0 2.0 0.060", "d 3.0 4.0", "b h",
            "mt [75.0 100.0, 125.0 100.0] 0.100 [75.0 100.0, 125.0 100.0] 0.800 [0.0 100.0, 200.0 100.0] 0.150", nil,
        ])
        #expect(s.map(\.touchCount) == [1, 2, 0, 2, 0])
    }

    @Test func aTurnIsShortLegsOverItsWholeTime() throws {
        let pinch = try #require(try scene(steps(#"{"pinch": {"at": [0, 0], "from": 100, "to": 100, "rotate": 90, "angle": 0}}"#)).steps[0].pinch)
        let frames = pinch.keyframes(center: (0, 0))
        #expect(frames.count == 8)
        #expect(abs(frames.last!.t - 0.9) < 1e-9)
        #expect(abs(frames.last!.fingers[1].1 - 50) < 1e-9)
    }

    @Test func partsAreCutAtWaits() throws {
        let s = try scene(steps(#"{"tap": [1, 2]}, {"wait": 50}, {"tap": [1, 2]}, {"waitFor": "Done"}, {"tap": [3, 4]}"#))
        let parts = try Targets(fingerprint: "", points: [:]).parts(for: s)
        #expect(parts.count == 3)
        #expect(parts.allSatisfy { $0.length <= 30.001 })
        #expect(parts[1].waitFor == 3 && parts[1].touches.map(\.step) == [2])
        #expect(abs(parts.reduce(0) { $0 + $1.length } - 50.18) < 1e-6)
    }

    @Test func touchesOutsideTheAppAreTimedByTheLoggedOnes() throws {
        let s = try scene(steps(#"{"tap": [1, 2]}, {"wait": 1}, {"tap": [5, 6], "system": true}"#))
        let targets = Targets(fingerprint: "", points: [:])
        let parts = try targets.parts(for: s)
        let logged = [TouchEvent(t: 100.5, id: "a", phase: "began", x: 1, y: 2), TouchEvent(t: 100.56, id: "a", phase: "ended", x: 1, y: 2)]
        #expect(parts.count == 2)
        let events = try targets.estimated(parts, sent: [100, 103], logged: logged, scene: s)
        #expect(events.map(\.phase) == ["began", "ended"])
        #expect(abs(events[0].t - 103.5) < 1e-9)
        #expect(events[0].x == 5)
    }

    @Test func fingerprintIgnoresPausesOnly() throws {
        func print(_ list: String, _ place: String = "p") throws -> String { Targets.fingerprint(try scene(steps(list)), place: place) }
        #expect(try print(#"{"tap": "A"}, {"wait": 1}"#) == print(#"{"tap": "A"}, {"wait": 2}"#))
        #expect(try print(#"{"tap": "A"}"#) != print(#"{"tap": "B"}"#))
        #expect(try print(#"{"tap": "A"}"#) != print(#"{"tap": "A"}"#, "q"))
    }
}

@Suite struct Hierarchy {
    static let alert = """
    Device orientation: Portrait
    Application bundle identifier: com.example.app
    Application UI orientation: Landscape Left
     Window, {{0.0, 0.0}, {874.0, 402.0}}
       Button, {{40.0, 320.0}, {150.0, 48.0}}, label: 'Don’t Allow', hitPoint: {115.0, 344.0}
       Button, {{210.0, 320.0}, {150.0, 48.0}}, label: 'Bob's, too', identifier: 'ok', hitPoint: {285.0, 344.0}
    """

    @Test func layout() throws {
        let layout = try #require(screenLayout(Self.alert))
        #expect(layout.points == [874, 402])
        #expect(layout.orientation == "Landscape Left")
    }

    @Test func systemScreensStayUprightInATurnedPhone() {
        let text = """
        Application bundle identifier: com.apple.springboard
        Application UI orientation: Landscape Right
         Window, {{0.0, 0.0}, {874.0, 402.0}}, hitPoint: {437.0, 201.0}
          Button, {{95.3, 293.0}, {48.0, 140.0}}, label: 'Don’t Allow', hitPoint: {119.3, 347.5}
        """
        #expect(element("Don't Allow", in: text).map { [$0.point[0].rounded(), $0.point[1].rounded()] } == [363, 283])
    }

    @Test func fieldsAreFoundByPlaceholderAndText() {
        let text = " TextField, {{78.0, 144.0}, {300.0, 34.0}}, placeholderValue: 'Message', value: hello, Keyboard Focused, hitPoint: {228.0, 161.0}"
        #expect(isMet("Message", in: text) && isMet("hello", in: text) && !isMet("bye", in: text))
    }

    @Test func labelsWithQuotes() {
        #expect(element("Don't Allow", in: Self.alert)?.point == [115, 344])
        #expect(element("Bob's, too", in: Self.alert)?.point == [285, 344])
        #expect(element("#ok", in: Self.alert)?.bundleId == "com.example.app")
        #expect(isMet("!Gone", in: Self.alert) && !isMet("!#ok", in: Self.alert))
    }
}

@Suite struct Geometry {
    @Test(arguments: [Turn.none, .left, .right, .half])
    func aTurnedRectAgreesWithItsPoints(turn: Turn) {
        let size = CGSize(width: 400, height: 800), r = CGRect(x: 40, y: 80, width: 100, height: 200)
        let turned = turn.turned(r, in: size), whole = turn.size(size)
        let (x, y) = turn.captured(turned.midX / whole.width, turned.midY / whole.height)
        #expect(abs(x * 400 - r.midX) < 1e-9 && abs(y * 800 - r.midY) < 1e-9)
    }

    @Test func estimatedTouchesMoveToTheScreensReaction() {
        var motion = Thumbnails(width: 1, height: 1)
        motion.times = [0, 1.0, 1.02, 1.04, 3]
        motion.frames = [[0], [50], [100], [150], [150]]
        var events = [TouchEvent(t: 11.2, id: "estimated-3-0", phase: "began", x: 0, y: 0), TouchEvent(t: 11.26, id: "estimated-3-0", phase: "ended", x: 0, y: 0),
                      TouchEvent(t: 11.2, id: "0x1", phase: "began", x: 0, y: 0)]
        alignEstimated(&events, motion, start: 10)
        #expect(abs(events[0].t - 10.97) < 1e-9 && events[2].id == "0x1" && events[2].t == 11.2)
    }

    @Test func theCutKeepsWhatComesAfterTheLastTouch() throws {
        let take = TakeInfo(scene: "t", simulator: "", deviceType: "", command: "", recordingStartedUptime: 0, synthesizeStartUptime: 1, synthesizeEndUptime: 20)
        let touch = #"{"wait": 1}, {"tap": [1, 2]}"#
        #expect(actionSpan(try scene(steps(touch)).steps, take: take, timed: [(3, 4)]) == (3, 4))
        #expect(actionSpan(try scene(steps(touch + #", {"type": "hi"}"#)).steps, take: take, timed: [(3, 4), (5, 7)]) == (3, 7))
        #expect(actionSpan(try scene(steps(touch + #", {"button": "home"}"#)).steps, take: take, timed: [(3, 4)]) == (3, 20))
        #expect(actionSpan(try scene(steps(#"{"waitFor": "A"}, "# + touch)).steps, take: take, timed: [(3, 4)]) == (1, 4))
    }

    @Test func longWaitsAreCutAwayFromTouches() {
        // A tap at 1 s starts a load that ends at 5 s: half a second after the tap stays, then maxIdle.
        let cut = trimIdle(from: 0.5, to: 6, activity: [1.1, 5.0, 5.2, 5.6], kept: [(0.5, 1.6)], maxIdle: 0.6)
        #expect(cut.map(\.start) == [0.5, 4.7])
        #expect(cut.map { ($0.end * 1000).rounded() } == [1900, 6000])
        // An ordinary pause before the next tap is left alone.
        #expect(trimIdle(from: 0, to: 3, activity: [0.9, 2.1, 2.6], kept: [(0, 1), (1.5, 2.6)], maxIdle: 0.6).count == 1)
    }

    @Test func sampling() {
        var thumbs = Thumbnails(width: 1, height: 1)
        thumbs.times = (0..<80).map { Double($0) / 480 }
        thumbs.frames = Array(repeating: [0], count: 80)
        #expect(abs(thumbs.sampled(every: 1.0 / 65).times.count - 10) <= 1)
    }

    @Test func variantsOfOneOutput() {
        #expect(outputPath("/tmp/demo.mp4", variant: Scene.Variant(name: "dark"), of: 2) == "/tmp/demo-dark.mp4")
        #expect(outputPath("/tmp/demo.mp4", variant: nil, of: 1) == "/tmp/demo.mp4")
    }
}

@Suite struct Frames {
    /// With or without the iPhone's picture, a frame's opening has the screen's shape.
    @Test(arguments: [CGSize(width: 402, height: 874), CGSize(width: 834, height: 1210)])
    func openingFitsTheScreen(points: CGSize) throws {
        let frame = try PhoneFrame.choose(nil, points: points, deviceType: "", turn: .none)
        #expect(abs((frame.hole.width / frame.hole.height) / (points.width / points.height) - 1) < 0.015)
    }
}
