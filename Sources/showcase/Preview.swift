import AppKit
import AVFoundation
import CoreImage
import MetalKit

/// `showcase preview`: a window that plays a take as the render would compose it (draft quality), with a
/// timeline of the steps and camera moves, and composes it again whenever the scene file is saved. For tuning
/// the camera, speeds and look without rendering a file.
@MainActor
final class Preview: NSObject, NSApplicationDelegate, MTKViewDelegate {
    private let path: String
    private let variant: Scene.Variant?
    private let take: URL
    private let outputName: String?
    private var scene: Scene
    private var plan: TakePlan
    private var renderer: OutputRenderer
    private var touches: TouchOverlay?
    private var frameCount = 0
    private let fps: Int

    private let device = MTLCreateSystemDefaultDevice()!
    private lazy var queue = device.makeCommandQueue()!
    private lazy var context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
    private let player: AVPlayer
    private let videoOutput = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ])
    private var lastScreen: CIImage?
    /// The window shows the capture's gamut, as the video will.
    private let displaySpace = CGColorSpace(name: CGColorSpace.displayP3)!

    private var window: NSWindow!
    private var metalView: MTKView!
    private let timeline = PreviewTimeline()
    private let label = NSTextField(labelWithString: "")

    /// Output time; advanced by the display while playing.
    private var time = 0.0
    private var playing = true
    private var lastTick: CFTimeInterval?
    private var seeking = false
    private var sceneDate: Date?

    init(path: String, variant: Scene.Variant?, take: URL, output: String?) async throws {
        self.path = path
        self.variant = variant
        self.take = take
        outputName = output
        scene = try Scene.load(path).applying(variant)
        fps = scene.video.fps
        plan = try await TakePlan.make(scene: scene, take: take)
        let item = AVPlayerItem(url: take.appendingPathComponent("capture.mp4"))
        player = AVPlayer(playerItem: item)
        player.isMuted = true
        renderer = try OutputRenderer(target: RenderTarget(output: nil, url: URL(fileURLWithPath: "/dev/null"), sheet: nil), scene: scene, plan: plan,
                                      path: TouchPath(plan: plan, fps: scene.video.fps, frames: 1), context: CIContext(),
                                      mode: RenderMode(draft: true, encoderOverride: "none"), frameCount: 1)
        super.init()
        item.add(videoOutput)
        sceneDate = modified()
        try await rebuild()
    }

    private func modified() -> Date? { try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date }

    /// Plan, camera and look from the scene as it is now.
    private func rebuild() async throws {
        let output = outputName.flatMap { name in scene.video.outputs.first { $0.name == name } }
        frameCount = Int((plan.timeline.duration * Double(fps)).rounded(.down))
        let path = TouchPath(plan: plan, fps: fps, frames: frameCount)
        renderer = try OutputRenderer(target: RenderTarget(output: output, url: URL(fileURLWithPath: "/dev/null"), sheet: nil),
                                      scene: scene, plan: plan, path: path, context: context,
                                      mode: RenderMode(draft: true, encoderOverride: "none"), frameCount: frameCount)
        touches = scene.touches.show && scene.touches.style == "glass" && !plan.take.touchesInCapture ? TouchOverlay(plan: plan, scene: scene) : nil
        timeline.duration = plan.timeline.duration
        timeline.marks = plan.touchSteps.enumerated().compactMap { i, step in
            guard i < plan.spans.count else { return nil }
            return (plan.outputTime(plan.spans[i].start), plan.outputTime(plan.spans[i].end), step.id ?? "")
        } + plan.typingSteps.enumerated().compactMap { i, step in
            guard i < plan.typeSpans.count else { return nil }
            return (plan.outputTime(plan.typeSpans[i].start), plan.outputTime(plan.typeSpans[i].end), step.id ?? "type")
        }
        timeline.moves = renderer.reportKeys.map { ($0.start, $0.end, $0.framing) }
        timeline.slow = plan.timeline.segments.filter { $0.rate != 1 }.compactMap { segment in
            guard let a = plan.timeline.output(segment.start), let b = plan.timeline.output(segment.end) else { return nil }
            return (a, b, segment.rate)
        }
        timeline.needsDisplay = true
        // The opening frame for the loop crossfade, exactly at its time (the player only has frames once playing).
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: take.appendingPathComponent("capture.mp4")))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        if let (opening, _) = try? await generator.image(at: captureTime(plan.timeline.segments[0].start)) {
            renderer.setOpening(screen: CIImage(cgImage: opening).oriented(plan.turn.image))
        }
        if let window { window.title = "showcase — \(scene.name)\(variant.map { " (\($0.name))" } ?? "")\(outputName.map { " · \($0)" } ?? "")" }
        if let metalView { resize(metalView) }
    }

    /// The capture's own time: a slowed take's file runs that many times longer than the plan.
    private func captureTime(_ source: Double) -> CMTime { CMTime(seconds: source * plan.slowdown, preferredTimescale: 60000) }

    /// The player's frame at a source time, or the last one it gave.
    private func frameAt(_ source: Double) -> CIImage? {
        let target = captureTime(source)
        if let pixels = videoOutput.copyPixelBuffer(forItemTime: target, itemTimeForDisplay: nil) {
            lastScreen = CIImage(cvPixelBuffer: pixels).oriented(plan.turn.image)
        }
        return lastScreen
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if debug { log("preview: launched") }
        let canvas = renderer.canvas
        let side = 760.0
        let viewSize = CGSize(width: side, height: side * canvas.height / canvas.width)
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: viewSize.width, height: viewSize.height + 72),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.center()
        metalView = MTKView(frame: CGRect(x: 0, y: 72, width: viewSize.width, height: viewSize.height), device: device)
        metalView.autoresizingMask = [.width, .height]
        metalView.framebufferOnly = false
        metalView.colorPixelFormat = .bgra8Unorm
        (metalView.layer as? CAMetalLayer)?.colorspace = displaySpace
        // Drawn by our own 60 Hz timer: MTKView's display link stops while the window isn't visible.
        metalView.isPaused = true
        metalView.enableSetNeedsDisplay = false
        metalView.delegate = self
        let frameTimer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.metalView.draw() }
        }
        RunLoop.main.add(frameTimer, forMode: .common)
        timeline.frame = CGRect(x: 12, y: 30, width: viewSize.width - 24, height: 36)
        timeline.autoresizingMask = [.width]
        timeline.onScrub = { [weak self] t, ended in
            guard let self else { return }
            self.time = t
            self.playing = false
            self.player.pause()
            self.seeking = !ended
        }
        label.frame = CGRect(x: 12, y: 6, width: viewSize.width - 24, height: 20)
        label.autoresizingMask = [.width]
        label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        label.textColor = .secondaryLabelColor
        let content = NSView(frame: window.contentLayoutRect)
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        [metalView, timeline, label].forEach { content.addSubview($0) }
        window.contentView = content
        window.title = "showcase — \(scene.name)\(variant.map { " (\($0.name))" } ?? "")\(outputName.map { " · \($0)" } ?? "")"
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            switch event.keyCode {
            case 49: self.playing.toggle(); self.lastTick = nil; if !self.playing { self.player.pause() }  // space
            case 123: self.playing = false; self.player.pause(); self.time = max(0, self.time - 1 / Double(self.fps))  // ←
            case 124: self.playing = false; self.player.pause(); self.time = min(self.plan.timeline.duration, self.time + 1 / Double(self.fps))  // →
            case 12 where event.modifierFlags.contains(.command): NSApp.terminate(nil)  // ⌘Q
            default: return event
            }
            return nil
        }
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadIfChanged() }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func reloadIfChanged() {
        let date = modified()
        guard date != nil, date != sceneDate else { return }
        sceneDate = date
        Task { @MainActor in
            do {
                scene = try Scene.load(path).applying(variant)
                plan = try await TakePlan.make(scene: scene, take: take)
                try await rebuild()
                time = min(time, plan.timeline.duration)
                log("Reloaded \(path)")
            } catch {
                log("showcase: \(error)")
            }
        }
    }

    private func resize(_ view: MTKView) {
        let canvas = renderer.canvas
        guard let window else { return }
        let width = window.contentLayoutRect.width
        let height = width * canvas.height / canvas.width
        window.setContentSize(CGSize(width: width, height: height + 72))
        view.frame = CGRect(x: 0, y: 72, width: width, height: height)
    }

    nonisolated func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    nonisolated func draw(in view: MTKView) {
        MainActor.assumeIsolated { drawFrame(view) }
    }

    private var draws = 0
    private let debug = ProcessInfo.processInfo.environment["SHOWCASE_PREVIEW_SNAPSHOT"] != nil

    private func drawFrame(_ view: MTKView) {
        draws += 1
        if debug && draws % 30 == 1 { log("preview: draw \(draws), time \(time.fixed(2)), frame \(lastScreen != nil), player \(player.currentItem?.status.rawValue ?? -1) rate \(player.rate)") }
        let now = CACurrentMediaTime()
        let duration = plan.timeline.duration
        if playing {
            if let lastTick { time += now - lastTick }
            if time >= duration { time = 0 }  // loop
        }
        lastTick = now
        let source = plan.timeline.source(time)
        let rate = plan.timeline.rate(at: source)
        if playing {
            // Follow the timeline with the player: its rate inside a speed stretch, a jump over a cut.
            let drift = abs(player.currentTime().seconds / plan.slowdown - source)
            if drift > 0.08 { player.seek(to: captureTime(source), toleranceBefore: .zero, toleranceAfter: .zero) }
            let speed = Float(rate * plan.slowdown)
            if abs(player.rate - speed) > 0.001 { player.rate = speed }
        } else if !seeking || Int(now * 30) % 2 == 0 {
            player.seek(to: captureTime(source), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        guard let screen = frameAt(source), let drawable = view.currentDrawable, let commands = queue.makeCommandBuffer() else { return }
        let n = min(max(0, frameCount - 1), Int((time * Double(fps)).rounded(.down)))
        let image = renderer.compose(screen: screen, at: n, touches: touches.map {
            OutputRenderer.Touches(overlay: $0, time: source - plan.timeline.offset, screenPoints: plan.screenPoints)
        }, uptime: source - plan.timeline.offset)
        let size = view.drawableSize
        let k = min(size.width / renderer.canvas.width, size.height / renderer.canvas.height)
        let fitted = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
        context.render(fitted, to: drawable.texture, commandBuffer: commands, bounds: CGRect(origin: .zero, size: size),
                       colorSpace: displaySpace)
        commands.present(drawable)
        commands.commit()
        // Debugging: SHOWCASE_PREVIEW_SNAPSHOT=<png> writes the frame shown after two seconds and quits.
        if let snapshot = ProcessInfo.processInfo.environment["SHOWCASE_PREVIEW_SNAPSHOT"], time > 2 {
            try? context.writePNGRepresentation(of: image, to: URL(fileURLWithPath: snapshot), format: .RGBA8,
                                                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            log("Preview frame \(n) at \(time.fixed(2)) s → \(snapshot)")
            NSApp.terminate(nil)
        }
        timeline.position = time
        let step = plan.touchSteps.indices.last { $0 < plan.spans.count && plan.outputTime(plan.spans[$0].start) <= time }.map { plan.touchSteps[$0].id ?? "" }
        label.stringValue = String(format: "%6.2f / %.2f s   frame %4d   capture %6.2f s   %@%@", time, duration, n, source,
                                   rate == 1 ? "" : String(format: "%.2f×   ", rate), step.map { "after \($0)" } ?? "")
    }
}

/// The timeline under the preview: steps (touch spans), camera moves, slowed or sped stretches, the playhead.
final class PreviewTimeline: NSView {
    var duration = 1.0
    var position = 0.0 { didSet { needsDisplay = true } }
    var marks: [(Double, Double, String)] = []
    var moves: [(Double, Double, String)] = []
    var slow: [(Double, Double, Double)] = []
    var onScrub: ((Double, Bool) -> Void)?

    private func x(_ t: Double) -> CGFloat { bounds.width * CGFloat(t / max(duration, 0.001)) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.quaternaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0, dy: 10), xRadius: 4, yRadius: 4).fill()
        for (a, b, rate) in slow {
            (rate < 1 ? NSColor.systemPurple : NSColor.systemOrange).withAlphaComponent(0.35).setFill()
            CGRect(x: x(a), y: 10, width: max(1, x(b) - x(a)), height: bounds.height - 20).fill()
        }
        for (a, b, _) in moves {
            NSColor.systemTeal.withAlphaComponent(0.7).setFill()
            CGRect(x: x(a), y: bounds.height - 9, width: max(2, x(b) - x(a)), height: 4).fill()
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.secondaryLabelColor]
        for (a, b, name) in marks {
            NSColor.controlAccentColor.setFill()
            CGRect(x: x(a), y: 12, width: max(2, x(b) - x(a)), height: bounds.height - 24).fill()
            (name as NSString).draw(at: CGPoint(x: x(a) + 2, y: 0), withAttributes: attributes)
        }
        NSColor.labelColor.setFill()
        CGRect(x: x(position) - 1, y: 4, width: 2, height: bounds.height - 8).fill()
    }

    override func mouseDown(with event: NSEvent) { scrub(event, ended: false) }
    override func mouseDragged(with event: NSEvent) { scrub(event, ended: false) }
    override func mouseUp(with event: NSEvent) { scrub(event, ended: true) }

    private func scrub(_ event: NSEvent, ended: Bool) {
        let point = convert(event.locationInWindow, from: nil)
        let t = min(duration, max(0, Double(point.x / bounds.width) * duration))
        position = t
        onScrub?(t, ended)
    }
}

@MainActor
func runPreview(path: String, variant: Scene.Variant?, take: URL, output: String?) async throws -> Never {
    let preview = try await Preview(path: path, variant: variant, take: take, output: output)
    if ProcessInfo.processInfo.environment["SHOWCASE_PREVIEW_SNAPSHOT"] != nil { log("preview: ready") }
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)
    app.delegate = preview
    app.run()
    exit(0)
}
