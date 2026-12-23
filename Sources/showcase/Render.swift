import AVFoundation
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Metal
import VideoToolbox

/// Where the phone sits: output pixels per frame pixel, the phone's center x and its top y (top-left origin).
struct CameraState: Equatable {
    var scale: Double
    var centerX: Double
    var top: Double

    static func lerp(_ a: CameraState, _ b: CameraState, _ e: Double) -> CameraState {
        // Scale geometrically, so a zoom reads at a constant speed; the phone's top center travels straight.
        CameraState(scale: exp(log(a.scale) * (1 - e) + log(b.scale) * e),
                    centerX: a.centerX + (b.centerX - a.centerX) * e, top: a.top + (b.top - a.top) * e)
    }
}

func smootherstep(_ x: Double) -> Double {
    let t = min(1, max(0, x))
    return t * t * t * (t * (6 * t - 15) + 10)
}

/// The presets keep showtime's geometry on a 1920 canvas: "full" leaves 90 px above and below the phone,
/// "top"/"bottom" show a 1300 px wide phone 90 px from the canvas edge it hugs. "custom" puts a screen point
/// (`focus`, or the finger's) at the canvas center, kept so the screen still covers the canvas along any axis
/// where it's larger than the canvas (no bezel or background coming in while following a finger to an edge).
func cameraState(_ shot: Scene.Shot, frame: PhoneFrame, canvas: CGSize, screenPoints: CGSize, focus: (Double, Double)? = nil) -> CameraState {
    let margin = 90.0 / 1920.0 * canvas.height
    let fw = frame.size.width, fh = frame.size.height
    // The whole device inside the margins, whichever side is the longer (a phone on its side, a tablet on a tall canvas).
    let whole = min((canvas.height - 2 * margin) / fh, (canvas.width - 2 * min(margin, 90.0 / 1920.0 * canvas.width)) / fw)
    switch shot.framing {
    case "top":
        let s = max(whole, 1300.0 / 1920.0 * min(canvas.width, canvas.height) / fw)
        return CameraState(scale: s, centerX: canvas.width / 2, top: margin)
    case "bottom":
        let s = max(whole, 1300.0 / 1920.0 * min(canvas.width, canvas.height) / fw)
        return CameraState(scale: s, centerX: canvas.width / 2, top: canvas.height - margin - fh * s)
    case "custom":
        let s = (shot.scale ?? 0.68) * canvas.width / fw
        let point = focus ?? shot.focus.map { ($0[0], $0[1]) } ?? (screenPoints.width / 2, screenPoints.height / 2)
        let fx = frame.hole.minX + point.0 / screenPoints.width * frame.hole.width
        let fy = frame.hole.minY + point.1 / screenPoints.height * frame.hole.height
        var state = CameraState(scale: s, centerX: canvas.width / 2 - (fx - fw / 2) * s, top: canvas.height / 2 - fy * s)
        let left = state.centerX - fw * s / 2
        if frame.hole.width * s >= canvas.width {
            let x0 = left + frame.hole.minX * s, x1 = left + frame.hole.maxX * s
            if x0 > 0 { state.centerX -= x0 } else if x1 < canvas.width { state.centerX += canvas.width - x1 }
        } else {
            state.centerX = canvas.width / 2
        }
        if frame.hole.height * s >= canvas.height {
            let y0 = state.top + frame.hole.minY * s, y1 = state.top + frame.hole.maxY * s
            if y0 > 0 { state.top -= y0 } else if y1 < canvas.height { state.top += canvas.height - y1 }
        }
        return state
    default:  // full
        return CameraState(scale: whole, centerX: canvas.width / 2, top: (canvas.height - fh * whole) / 2)
    }
}

/// Shots as framings over time; a framing may move by itself (following the finger).
struct CameraTrack {
    struct Key { var start: Double; var end: Double; var target: (Double) -> CameraState }
    var initial: (Double) -> CameraState
    var keys: [Key]

    func state(at t: Double) -> CameraState {
        var current = initial
        for key in keys {
            if t >= key.end { current = key.target; continue }
            if t > key.start {
                return CameraState.lerp(current(t), key.target(t), smootherstep((t - key.start) / (key.end - key.start)))
            }
            break
        }
        return current(t)
    }
}

/// The finger's position over output time, smoothed like a camera operator following it: a critically damped
/// spring (response 0.45 s) toward the latest touch point; between touches it rests where the last one ended.
struct TouchPath {
    var fps: Int
    var points: [(Double, Double)]

    init(plan: TakePlan, fps: Int, frames: Int, response: Double = 0.45) {
        self.fps = fps
        let events = plan.events.map { (t: plan.outputTime($0.t), x: $0.x, y: $0.y) }.sorted { $0.t < $1.t }
        var target = events.first.map { ($0.x, $0.y) } ?? (Double(plan.screenPoints.width) / 2, Double(plan.screenPoints.height) / 2)
        var position = target, velocity = (0.0, 0.0)
        let omega = 2 * Double.pi / response, dt = 1 / Double(fps) / 4
        var next = 0
        points = []
        for n in 0..<max(1, frames) {
            let t = Double(n) / Double(fps)
            while next < events.count && events[next].t <= t { target = (events[next].x, events[next].y); next += 1 }
            for _ in 0..<4 {
                velocity.0 += (omega * omega * (target.0 - position.0) - 2 * omega * velocity.0) * dt
                velocity.1 += (omega * omega * (target.1 - position.1) - 2 * omega * velocity.1) * dt
                position.0 += velocity.0 * dt; position.1 += velocity.1 * dt
            }
            points.append(position)
        }
    }

    func point(at t: Double) -> (Double, Double) {
        points[min(points.count - 1, max(0, Int((t * Double(fps)).rounded())))]
    }
}

struct RenderReport: Codable {
    struct Touch: Codable { var step: String?; var start: Double; var end: Double; var x: Double; var y: Double }
    struct Segment: Codable { var start: Double; var end: Double; var rate: Double; var interpolate: Bool }
    struct Key: Codable { var framing: String; var start: Double; var end: Double }
    var output: String
    var variant: String?
    var frames: Int
    var seconds: Double
    var fps: Int
    var size: [Int]
    var captureOffset: Double
    var segments: [Segment]
    var touches: [Touch]
    var camera: [Key]
    var stutters: [Stutter]
    var interpolatedFrames: Int
    var motionBlurredFrames: Int
    var loopDifference: Double
    var renderSeconds: Double
    var encoder: String
}

/// How a render is made: the final files, or a quick look (half size, hardware encoder, no interpolation).
struct RenderMode {
    var draft = false
    var encoderOverride: String?
    /// Rendering while another take records: x264 at background priority, to take as little from the capture.
    var background = false
}

/// One video to write from the take: a name (nil for the scene's main one), its file and contact sheet.
struct RenderTarget {
    var output: Scene.Output?
    var url: URL
    var sheet: URL?
}

/// In-between frames for slowed content the app drew at a lower rate than the capture, from VideoToolbox's
/// frame rate conversion (ML, ~100 ms per frame at the capture's size): only for the final render.
final class Interpolator {
    private let processor = VTFrameProcessor()
    private let configuration: VTFrameRateConversionConfiguration
    private var sourcePool: CVPixelBufferPool?
    private var destinationPool: CVPixelBufferPool?
    private let context: CIContext
    private let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    private var converted: [(time: Double, buffer: CVPixelBuffer)] = []
    private(set) var count = 0

    init?(width: Int, height: Int, context: CIContext) {
        guard VTFrameRateConversionConfiguration.isSupported,
              let configuration = VTFrameRateConversionConfiguration(frameWidth: width, frameHeight: height, usePrecomputedFlow: false,
                                                                     qualityPrioritization: .normal,
                                                                     revision: VTFrameRateConversionConfiguration.defaultRevision),
              (try? processor.startSession(configuration: configuration)) != nil else { return nil }
        self.configuration = configuration
        self.context = context
        CVPixelBufferPoolCreate(nil, nil, configuration.sourcePixelBufferAttributes as CFDictionary, &sourcePool)
        CVPixelBufferPoolCreate(nil, nil, configuration.destinationPixelBufferAttributes as CFDictionary, &destinationPool)
    }

    deinit { processor.endSession() }

    /// The capture frame in the processor's format (half-float RGBA, linear Display P3), converted once.
    private func source(_ pixels: CVPixelBuffer, time: Double) -> CVPixelBuffer? {
        if let hit = converted.first(where: { $0.time == time }) { return hit.buffer }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, sourcePool!, &buffer)
        guard let buffer else { return nil }
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        let image = CIImage(cvPixelBuffer: pixels)
        context.render(image, to: buffer, bounds: image.extent, colorSpace: space)
        converted.append((time, buffer))
        if converted.count > 3 { converted.removeFirst() }
        return buffer
    }

    func frame(from a: CVPixelBuffer, at ta: Double, to b: CVPixelBuffer, at tb: Double, phase: Double) -> CIImage? {
        guard let sa = source(a, time: ta), let sb = source(b, time: tb) else { return nil }
        var destination: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, destinationPool!, &destination)
        guard let destination else { return nil }
        CVBufferSetAttachment(destination, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        let time = { (t: Double) in CMTime(seconds: t, preferredTimescale: 60000) }
        guard let fa = VTFrameProcessorFrame(buffer: sa, presentationTimeStamp: time(ta)),
              let fb = VTFrameProcessorFrame(buffer: sb, presentationTimeStamp: time(tb)),
              let fd = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: time(ta + (tb - ta) * phase)),
              let parameters = VTFrameRateConversionParameters(sourceFrame: fa, nextFrame: fb, opticalFlow: nil,
                                                               interpolationPhase: [Float(phase)], submissionMode: .sequential,
                                                               destinationFrames: [fd]) else { return nil }
        let done = DispatchSemaphore(value: 0)
        var failed = false
        processor.process(parameters: parameters) { _, error in failed = error != nil; done.signal() }
        done.wait()
        guard !failed else { return nil }
        count += 1
        return CIImage(cvPixelBuffer: destination)
    }
}

/// Motion blur for fast rigid motion (a flicked list), from VideoToolbox's motion blur processor: the frame with
/// the ones before and after it (`video.motionBlur`, 1–100; final renders only).
final class MotionBlurrer {
    private let processor = VTFrameProcessor()
    private var sourcePool: CVPixelBufferPool?
    private var destinationPool: CVPixelBufferPool?
    private let context: CIContext
    private let strength: Int
    private let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    private var converted: [(index: Int, buffer: CVPixelBuffer)] = []
    private(set) var count = 0

    init?(width: Int, height: Int, strength: Int, context: CIContext) {
        guard VTMotionBlurConfiguration.isSupported,
              let configuration = VTMotionBlurConfiguration(frameWidth: width, frameHeight: height, usePrecomputedFlow: false,
                                                            qualityPrioritization: .normal, revision: VTMotionBlurConfiguration.defaultRevision),
              (try? processor.startSession(configuration: configuration)) != nil else { return nil }
        self.context = context
        self.strength = max(1, min(100, strength))
        CVPixelBufferPoolCreate(nil, nil, configuration.sourcePixelBufferAttributes as CFDictionary, &sourcePool)
        CVPixelBufferPoolCreate(nil, nil, configuration.destinationPixelBufferAttributes as CFDictionary, &destinationPool)
    }

    deinit { processor.endSession() }

    private func source(_ pixels: CVPixelBuffer, index: Int) -> CVPixelBuffer? {
        if let hit = converted.first(where: { $0.index == index }) { return hit.buffer }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, sourcePool!, &buffer)
        guard let buffer else { return nil }
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        let image = CIImage(cvPixelBuffer: pixels)
        context.render(image, to: buffer, bounds: image.extent, colorSpace: space)
        converted.append((index, buffer))
        if converted.count > 4 { converted.removeFirst() }
        return buffer
    }

    func frame(_ frame: (Int, CVPixelBuffer, Double), previous: (Int, CVPixelBuffer, Double), next: (Int, CVPixelBuffer, Double)) -> CIImage? {
        guard let s = source(frame.1, index: frame.0), let p = source(previous.1, index: previous.0), let n = source(next.1, index: next.0) else { return nil }
        var destination: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, destinationPool!, &destination)
        guard let destination else { return nil }
        CVBufferSetAttachment(destination, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        let time = { (t: Double) in CMTime(seconds: t, preferredTimescale: 60000) }
        guard let fs = VTFrameProcessorFrame(buffer: s, presentationTimeStamp: time(frame.2)),
              let fp = VTFrameProcessorFrame(buffer: p, presentationTimeStamp: time(previous.2)),
              let fn = VTFrameProcessorFrame(buffer: n, presentationTimeStamp: time(next.2)),
              let fd = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: time(frame.2)),
              let parameters = VTMotionBlurParameters(sourceFrame: fs, nextFrame: fn, previousFrame: fp, nextOpticalFlow: nil,
                                                      previousOpticalFlow: nil, motionBlurStrength: strength, submissionMode: .sequential,
                                                      destinationFrame: fd) else { return nil }
        let done = DispatchSemaphore(value: 0)
        var failed = false
        processor.process(parameters: parameters) { _, error in failed = error != nil; done.signal() }
        done.wait()
        guard !failed else { return nil }
        count += 1
        return CIImage(cvPixelBuffer: destination)
    }
}

/// Sharper zoom-ins: when the camera magnifies the screen 1.5× or more, the visible part of the capture is upscaled
/// by VideoToolbox's low-latency super resolution (1.5× for up to 1280 px, 2× for up to 960 px — the sizes it
/// takes) before it's placed. Final renders only.
final class SuperResolver {
    private struct Session {
        let processor = VTFrameProcessor()
        var sourcePool: CVPixelBufferPool?
        var destinationPool: CVPixelBufferPool?
        let size: CGSize
        let factor: Float
    }
    private var sessions: [Float: Session] = [:]
    private let context: CIContext
    private let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    private(set) var count = 0

    init?(context: CIContext) {
        guard VTLowLatencySuperResolutionScalerConfiguration.isSupported else { return nil }
        self.context = context
    }

    private func session(factor: Float, size: CGSize) -> Session? {
        if let session = sessions[factor] { return session }
        let configuration = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: Int(size.width), frameHeight: Int(size.height), scaleFactor: factor)
        var session = Session(size: size, factor: factor)
        guard (try? session.processor.startSession(configuration: configuration)) != nil else { return nil }
        CVPixelBufferPoolCreate(nil, nil, configuration.sourcePixelBufferAttributes as CFDictionary, &session.sourcePool)
        CVPixelBufferPoolCreate(nil, nil, configuration.destinationPixelBufferAttributes as CFDictionary, &session.destinationPool)
        sessions[factor] = session
        return session
    }

    /// The screen's part around `visible` (screen image coordinates), upscaled, and the factor it was upscaled by.
    func upscale(_ screen: CIImage, visible: CGRect, magnification: Double) -> (CIImage, CGRect, Double)? {
        let (factor, side): (Float, CGFloat) = magnification >= 2 ? (2, 960) : (1.5, 1280)
        let size = CGSize(width: min(side, floor(screen.extent.width / 2) * 2), height: min(side, floor(screen.extent.height / 2) * 2))
        guard visible.width <= size.width + 1, visible.height <= size.height + 1, let session = session(factor: factor, size: size) else { return nil }
        var crop = CGRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2, width: size.width, height: size.height)
        crop.origin.x = min(max(crop.minX, screen.extent.minX), screen.extent.maxX - size.width).rounded()
        crop.origin.y = min(max(crop.minY, screen.extent.minY), screen.extent.maxY - size.height).rounded()
        var source: CVPixelBuffer?, destination: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, session.sourcePool!, &source)
        CVPixelBufferPoolCreatePixelBuffer(nil, session.destinationPool!, &destination)
        guard let source, let destination else { return nil }
        CVBufferSetAttachment(source, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        CVBufferSetAttachment(destination, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        let part = screen.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        context.render(part, to: source, bounds: CGRect(origin: .zero, size: size), colorSpace: space)
        guard let fs = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: .zero),
              let fd = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: .zero) else { return nil }
        let parameters = VTLowLatencySuperResolutionScalerParameters(sourceFrame: fs, destinationFrame: fd)
        let done = DispatchSemaphore(value: 0)
        var failed = false
        session.processor.process(parameters: parameters) { _, error in failed = error != nil; done.signal() }
        done.wait()
        guard !failed else { return nil }
        count += 1
        return (CIImage(cvPixelBuffer: destination), crop, Double(factor))
    }
}

/// One output video: its canvas, camera, background, frame and encoder. The captured frames are shared.
final class OutputRenderer {
    let target: RenderTarget
    let video: Scene.Video
    let canvas: CGSize
    let camera: CameraTrack
    let reportKeys: [RenderReport.Key]
    let encoderKind: String
    private let frame: PhoneFrame
    private let context: CIContext
    private let superResolver: SuperResolver?
    private let draft: Bool
    private let frameCount: Int
    private let fps: Int
    private let backgroundImage: CIImage
    private let shadowBase: CIImage?
    private let frameTint: Double
    private let encoder: FrameEncoder
    private var pool: CVPixelBufferPool?
    private var firstFrame: CVPixelBuffer?
    private let loopFrames: Int
    private var inflight: [(CIRenderTask, CVPixelBuffer, Int)] = []
    private var previousState: CameraState?
    private var cachedState: CameraState?
    private var cachedLayers: (CIImage, CIImage, CIImage)?
    /// The output's color space: sRGB, or Display P3 (`video.color`), which keeps the capture's wider colors.
    private let sRGB: CGColorSpace
    private var sheetImages: [(Double, CGImage)] = []
    /// The 3D phone (`video.model`) in place of the frame PNG, and the pose it's turned by at a host uptime.
    private let phone3D: Phone3D?
    private let poseAt: (Double) -> (pitch: Double, roll: Double)
    private var cachedShadow: (key: [Double], image: CIImage)?

    init(target: RenderTarget, scene: Scene, plan: TakePlan, path: TouchPath, context: CIContext, mode: RenderMode, frameCount: Int) throws {
        self.target = target
        self.context = context
        self.draft = mode.draft
        superResolver = mode.draft || !scene.video(for: target.output).superResolution ? nil : SuperResolver(context: context)
        self.frameCount = frameCount
        video = scene.video(for: target.output)
        fps = video.fps
        sRGB = CGColorSpace(name: video.color == "p3" ? CGColorSpace.displayP3 : CGColorSpace.sRGB)!
        let scale = mode.draft ? 0.5 : 1.0
        canvas = CGSize(width: (Double(video.size[0]) * scale).rounded(), height: (Double(video.size[1]) * scale).rounded())
        let (modelVariant, modelColor) = (video.modelVariant, video.modelColor)
        phone3D = try video.model.map {
            try Phone3D(url: Phone3D.resolve($0), device: MTLCreateSystemDefaultDevice()!, variant: modelVariant, color: modelColor)
        }
        poseAt = plan.pose(at:)
        if phone3D != nil, plan.turn != .none { throw ShellError(description: "video.model shows an upright phone only; leave it out for a scene in landscape") }
        frame = try PhoneFrame.choose(video.frame, points: plan.screenPoints, deviceType: plan.take.deviceType, turn: plan.turn)

        let shots = video.camera.isEmpty ? [Scene.Shot(framing: "full")] : video.camera
        let (frame, canvas, screenPoints) = (frame, canvas, plan.screenPoints)
        func framing(_ shot: Scene.Shot) -> (Double) -> CameraState {
            if shot.followsTouch {
                return { t in cameraState(shot, frame: frame, canvas: canvas, screenPoints: screenPoints, focus: path.point(at: t)) }
            }
            let state = cameraState(shot, frame: frame, canvas: canvas, screenPoints: screenPoints)
            return { _ in state }
        }
        var keys: [CameraTrack.Key] = []
        var reportKeys: [RenderReport.Key] = []
        for shot in shots.dropFirst() {
            guard let anchor = plan.anchorOutput(shot.at) else { log("Warning: camera anchor \(shot.at) matches no step"); continue }
            let end = anchor + shot.offset
            keys.append(.init(start: end - shot.move, end: end, target: framing(shot)))
            reportKeys.append(.init(framing: shot.followsTouch ? "custom (touch)" : shot.framing, start: end - shot.move, end: end))
        }
        camera = CameraTrack(initial: framing(shots[0]), keys: keys)
        self.reportKeys = reportKeys
        loopFrames = Int((video.loopCrossfade * Double(fps)).rounded())
        if loopFrames > 0 && camera.state(at: plan.timeline.duration) != camera.state(at: 0) {
            log("Note: \(target.output?.name ?? "the main video")'s camera ends elsewhere than it starts; the loop crossfade will show the jump")
        }

        let background = Background.make(video.background, size: canvas)
        backgroundImage = CIImage(cgImage: context.createCGImage(background, from: background.extent)!)
        frameTint = min(1, max(0, video.frameTint))
        shadowBase = video.shadow ? {
            let blur = frame.size.width * 0.035
            let alpha = frame.silhouette.composited(over: CIImage(color: .black)).applyingGaussianBlur(sigma: blur)
                .cropped(to: frame.mask.extent.insetBy(dx: -blur * 3, dy: -blur * 3))
            let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.30)).cropped(to: alpha.extent)
            let shadow = black.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: alpha])
            return CIImage(cgImage: context.createCGImage(shadow, from: shadow.extent)!).transformed(by: .init(translationX: shadow.extent.minX, y: shadow.extent.minY))
        }() : nil

        encoderKind = mode.encoderOverride ?? (mode.draft ? "videotoolbox" : video.encoder.kind)
        let (w, h) = (Int(canvas.width), Int(canvas.height))
        if ProcessInfo.processInfo.environment["SHOWCASE_NULL_ENCODER"] != nil || encoderKind == "none" {
            encoder = NullEncoder()
        } else if encoderKind == "videotoolbox" {
            encoder = try VideoToolboxEncoder(url: self.target.url, width: w, height: h, fps: fps, settings: video.encoder, p3: video.color == "p3")
        } else {
            encoder = try X264Encoder(url: self.target.url, width: w, height: h, fps: fps, settings: video.encoder, background: mode.background,
                                      p3: video.color == "p3")
        }
        CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                           kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                                           kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
                                           kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &pool)
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &firstFrame)
    }

    private func renderToSurface(_ image: CIImage) -> CIImage {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(canvas.width), Int(canvas.height), kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &buffer)
        context.render(image.cropped(to: CGRect(origin: .zero, size: canvas)), to: buffer!, bounds: CGRect(origin: .zero, size: canvas), colorSpace: sRGB)
        CVBufferSetAttachment(buffer!, kCVImageBufferCGColorSpaceKey, sRGB, .shouldPropagate)
        return CIImage(cvPixelBuffer: buffer!)
    }

    /// The frame in the colors around it: hue and saturation from the background behind each of its pixels, its own
    /// luminance kept (the metal's shading and highlights; the black glass stays black), mixed in by `frameTint`.
    /// The backgrounds are soft gradients already, so the background itself is the tint, unblurred.
    private func tinted(_ bezel: CIImage) -> CIImage {
        let colored = backgroundImage
            .applyingFilter("CIColorBlendMode", parameters: [kCIInputBackgroundImageKey: bezel.unpremultiplyingAlpha()])
            .cropped(to: bezel.extent)
            .applyingFilter("CIBlendWithAlphaMask", parameters: [kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: bezel])
        return bezel.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: colored, kCIInputTimeKey: frameTint])
    }

    /// Glass touches to draw over a composed frame: the overlay, the host uptime they're drawn at, the screen's size in
    /// points.
    struct Touches {
        var overlay: TouchOverlay
        var time: Double
        var screenPoints: CGSize
    }

    /// The composed frame n (canvas coordinates, bottom-left origin) for a screen image, with the touches on top.
    func compose(screen: CIImage, at n: Int, touches: Touches? = nil, uptime: Double? = nil) -> CIImage {
        let cam = camera.state(at: Double(n) / Double(fps))
        let s = cam.scale
        let fw = frame.size.width, fh = frame.size.height, H = canvas.height
        let x0 = cam.centerX - fw * s / 2
        let draft = self.draft
        func place(_ image: CIImage, scale: Double, left: Double, top: Double, height: Double) -> CIImage {
            // Lanczos keeps text sharp near 1:1 (the "top" framing); a draft takes the cheaper filtered affine
            // scale (Lanczos's passes over the full capture frame were most of a draft's time).
            let scaled = scale == 1 ? image : draft
                ? image.transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
                : image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0])
            return scaled.transformed(by: CGAffineTransform(translationX: left - scaled.extent.minX, y: H - top - height - scaled.extent.minY))
        }
        let vw = screen.extent.width, vh = screen.extent.height
        let k = max(frame.hole.width / vw, frame.hole.height / vh)
        let screenLeft = x0 + (frame.hole.midX - vw * k / 2) * s, screenTop = cam.top + (frame.hole.midY - vh * k / 2) * s
        let magnification = k * s
        if let phone3D {
            return compose3D(phone3D, screen: screen, at: n, touches: touches, uptime: uptime, cam: cam,
                             screenRect: CGRect(x: screenLeft, y: screenTop, width: vw * magnification, height: vh * magnification))
        }
        var screenPlaced = place(screen, scale: k * s, left: screenLeft, top: screenTop, height: vh * k * s)
        if let superResolver, magnification >= 1.5 {
            // The canvas in screen-image coordinates (bottom-left origin, as Core Image has them).
            let visible = CGRect(x: (0 - screenLeft) / magnification, y: (screenTop + vh * magnification - H) / magnification,
                                 width: canvas.width / magnification, height: H / magnification)
                .intersection(screen.extent)
            if !visible.isEmpty, let (up, crop, factor) = superResolver.upscale(screen, visible: visible, magnification: magnification) {
                let scale = magnification / factor
                // Placed where the crop sits in the screen: its left and top in canvas coordinates.
                screenPlaced = place(up, scale: scale, left: screenLeft + crop.minX * magnification,
                                     top: screenTop + (vh - crop.maxY) * magnification, height: crop.height * magnification)
                    .composited(over: screenPlaced)
            }
        }
        // Background, shadow, bezel and mask only change with the camera: while it holds still they are
        // rendered once into IOSurface buffers and reused, leaving the screen's scale as the per-frame work.
        func layers() -> (CIImage, CIImage, CIImage) {
            let maskPlaced = place(frame.mask, scale: s, left: x0, top: cam.top, height: fh * s)
            var bezelPlaced = place(frame.image, scale: s, left: x0, top: cam.top, height: fh * s)
            if frameTint > 0 { bezelPlaced = tinted(bezelPlaced) }
            var base = backgroundImage
            if let shadowBase {
                let shadow = shadowBase.transformed(by: CGAffineTransform(scaleX: s, y: s))
                    .transformed(by: CGAffineTransform(translationX: x0, y: H - cam.top - fh * s - fh * s * 0.012))
                base = shadow.composited(over: base)
            }
            return (base, bezelPlaced, maskPlaced)
        }
        let base: CIImage, bezelPlaced: CIImage, maskPlaced: CIImage
        if cam == previousState {
            if cachedState != cam {
                let (b, z, m) = layers()
                cachedLayers = (renderToSurface(b), renderToSurface(z), renderToSurface(m))
                cachedState = cam
            }
            (base, bezelPlaced, maskPlaced) = cachedLayers!
        } else {
            (base, bezelPlaced, maskPlaced) = layers()
        }
        previousState = cam
        var image = screenPlaced.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: base, kCIInputMaskImageKey: maskPlaced])
        image = bezelPlaced.composited(over: image).cropped(to: CGRect(origin: .zero, size: canvas))
        if let touches {
            // Over everything, the phone's frame included: drawn on the screen image, a ring near the screen's edge
            // was cut off by the frame.
            let pointScale = vw / touches.screenPoints.width * magnification
            image = touches.overlay.apply(to: image, at: touches.time, place: { p in
                CGPoint(x: screenLeft + p.x * pointScale, y: H - (screenTop + p.y * pointScale))
            }, pointScale: pointScale)
        }
        if loopFrames > 0, n >= frameCount - loopFrames, let firstFrame {
            let e = smootherstep(Double(n - (frameCount - loopFrames) + 1) / Double(loopFrames + 1))
            image = image.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: CIImage(cvPixelBuffer: firstFrame), kCIInputTimeKey: e])
        }
        return image
    }

    /// `compose` with the 3D phone: the display where the frame's opening would hold the screen at rest (`screenRect`,
    /// canvas points from the top-left), turned by the logged pose; its shadow from its own silhouette.
    private func compose3D(_ phone: Phone3D, screen: CIImage, at n: Int, touches: Touches?, uptime: Double?, cam: CameraState,
                           screenRect: CGRect) -> CIImage {
        let H = canvas.height
        let pose = uptime.map(poseAt) ?? (pitch: 0, roll: 0)
        let center = CGPoint(x: screenRect.midX, y: H - screenRect.midY)
        var image = backgroundImage
        guard let rendered = phone.render(screen: screen, context: context, pitch: pose.pitch, roll: pose.roll, pixelSize: screenRect.size) else {
            return image
        }
        let placed = rendered.transformed(by: CGAffineTransform(translationX: center.x - rendered.extent.width / 2,
                                                                 y: center.y - rendered.extent.height / 2))
        if video.shadow {
            // The frame PNG's shadow, from the turned phone's silhouette: blurred by 3.5% of its width, 30% black,
            // a little below. Kept while neither the pose nor the camera moves.
            let key = [pose.pitch, pose.roll, cam.scale, cam.centerX, cam.top]
            if cachedShadow?.key != key {
                let blur = screenRect.width * 1.08 * 0.035
                let alpha = placed.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 1), "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 1), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1)])
                    .clampedToExtent().applyingGaussianBlur(sigma: blur).cropped(to: placed.extent.insetBy(dx: -blur * 3, dy: -blur * 3))
                let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.30)).cropped(to: alpha.extent)
                let shadow = black.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: alpha])
                    .transformed(by: CGAffineTransform(translationX: 0, y: -screenRect.height * 1.04 * 0.012))
                    .cropped(to: CGRect(origin: .zero, size: canvas))
                cachedShadow = (key, renderToSurface(shadow.composited(over: CIImage(color: .clear).cropped(to: CGRect(origin: .zero, size: canvas)))))
            }
            image = cachedShadow!.image.composited(over: image)
        }
        image = placed.composited(over: image).cropped(to: CGRect(origin: .zero, size: canvas))
        if let touches {
            let pointScale = screenRect.width / touches.screenPoints.width
            image = touches.overlay.apply(to: image, at: touches.time, place: { p in
                let q = phone.project(CGPoint(x: p.x / touches.screenPoints.width, y: p.y / touches.screenPoints.height),
                                      pitch: pose.pitch, roll: pose.roll, pixelHeight: screenRect.height)
                return CGPoint(x: center.x + q.x, y: center.y + q.y)
            }, pointScale: pointScale)
        }
        if loopFrames > 0, n >= frameCount - loopFrames, let firstFrame {
            let e = smootherstep(Double(n - (frameCount - loopFrames) + 1) / Double(loopFrames + 1))
            image = image.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: CIImage(cvPixelBuffer: firstFrame), kCIInputTimeKey: e])
        }
        return image
    }

    /// The opening frame the loop crossfade dissolves into (the render takes it from frame 0 itself).
    func setOpening(screen: CIImage) {
        guard let firstFrame else { return }
        context.render(compose(screen: screen, at: 0), to: firstFrame, bounds: CGRect(origin: .zero, size: canvas), colorSpace: sRGB)
        CVBufferSetAttachment(firstFrame, kCVImageBufferCGColorSpaceKey, sRGB, .shouldPropagate)
    }

    func render(screen: CIImage, at n: Int, touches: Touches? = nil, uptime: Double? = nil) throws {
        let image = compose(screen: screen, at: n, touches: touches, uptime: uptime)
        var outBuffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool!, &outBuffer)
        guard let outBuffer else { throw ShellError(description: "No pixel buffer") }
        CVBufferSetAttachment(outBuffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(outBuffer, kCVImageBufferColorPrimariesKey,
                              video.color == "p3" ? kCVImageBufferColorPrimaries_P3_D65 : kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(outBuffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, .shouldPropagate)
        // Contact sheet tiles come from the frames as they're rendered (decoding the finished file took ~4.6 s).
        if target.sheet != nil, n % max(1, fps / 2) == 0 {
            let k = 320 / canvas.width
            let small = image.transformed(by: CGAffineTransform(scaleX: k, y: k))
            if let cg = context.createCGImage(small, from: small.extent.integral, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) {
                sheetImages.append((Double(n) / Double(fps), cg))
            }
        }
        if n == 0, let firstFrame {
            context.render(image, to: firstFrame, bounds: CGRect(origin: .zero, size: canvas), colorSpace: sRGB)
            CVBufferSetAttachment(firstFrame, kCVImageBufferCGColorSpaceKey, sRGB, .shouldPropagate)
        }
        // Pipelined: up to three frames on the GPU while the next ones are prepared and finished ones encoded.
        let destination = CIRenderDestination(pixelBuffer: outBuffer)
        destination.colorSpace = sRGB
        inflight.append((try context.startTask(toRender: image, to: destination), outBuffer, n))
        if inflight.count >= 3 {
            let (task, buffer, index) = inflight.removeFirst()
            _ = try task.waitUntilCompleted()
            try encoder.append(buffer, index: index)
        }
    }

    func finish() throws {
        for (task, buffer, index) in inflight {
            _ = try task.waitUntilCompleted()
            try encoder.append(buffer, index: index)
        }
        inflight = []
        try encoder.finish()
        if let sheet = target.sheet { try contactSheet(images: sheetImages, output: sheet) }
    }
}

/// Renders every target from one decode of the take.
func render(scene: Scene, take directory: URL, targets: [RenderTarget], mode: RenderMode) async throws -> [RenderReport] {
    let clock = Date()
    let capture = directory.appendingPathComponent("capture.mp4")
    let plan = try await TakePlan.make(scene: scene, take: directory)
    let timeline = plan.timeline
    let asset = AVURLAsset(url: capture)
    let track = try await asset.loadTracks(withMediaType: .video)[0]
    let fps = scene.video.fps
    let frameCount = Int((timeline.duration * Double(fps)).rounded(.down))
    if plan.touchSteps.count != plan.spans.count {
        log("Warning: \(plan.touchSteps.count) touch steps but \(plan.spans.count) touches were logged")
    }

    // Core Image on the GPU; the capture's own color tags (Display P3) are honored, the output is sRGB.
    let device = MTLCreateSystemDefaultDevice()!
    let context = CIContext(mtlDevice: device, options: [.cacheIntermediates: false, .outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
    let path = TouchPath(plan: plan, fps: fps, frames: frameCount)
    let renderers = try targets.map { try OutputRenderer(target: $0, scene: scene, plan: plan, path: path, context: context, mode: mode, frameCount: frameCount) }
    let size = try await track.load(.naturalSize)
    let open = Double(min(100, scene.video.motionBlur)) / 100
    // Captured moments in one exposure (the simulator draws 60 a second of its own time): fewer show as separate copies.
    let shutter = open * plan.slowdown * 60 / Double(fps) >= 6 ? open / Double(fps) : 0
    var exposures = 0
    let blurrer = !mode.draft && scene.video.motionBlur > 0 && shutter == 0
        ? MotionBlurrer(width: Int(size.width), height: Int(size.height), strength: scene.video.motionBlur, context: context) : nil
    let wantsInterpolation = !mode.draft && (scene.video.smooth || timeline.segments.contains(where: \.interpolate))
    let interpolator = wantsInterpolation ? Interpolator(width: Int(size.width), height: Int(size.height), context: context) : nil
    if wantsInterpolation && interpolator == nil {
        log("Note: VideoToolbox frame rate conversion is unavailable; slow motion repeats frames")
    }

    // Glass touches are drawn over each composed frame (over the phone's frame too, moving with the camera), in the
    // capture's time: a slow motion slows them too.
    let overlay = scene.touches.show && scene.touches.style == "glass" && !plan.take.touchesInCapture ? TouchOverlay(plan: plan, scene: scene) : nil
    let reader = try AVAssetReader(asset: asset)
    let trackOutput = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
    ])
    trackOutput.alwaysCopiesSampleData = false
    reader.add(trackOutput)
    reader.startReading()
    // Frames by index, decoded ahead as far as the next cadence frame needs (the analysis decoded the same
    // frames in the same order) and picked by their dejittered times.
    var window: [Int: CMSampleBuffer] = [:]
    var read = 0
    var finished = false
    var failure: Error?
    func sample(_ i: Int) -> CMSampleBuffer? {
        while !finished && read <= i {
            if let next = trackOutput.copyNextSampleBuffer() { window[read] = next; read += 1 } else { finished = true }
            if finished, reader.status == .failed { failure = reader.error ?? ShellError(description: "The capture can't be read to its end") }
        }
        return window[i]
    }
    let frameTimes = plan.frameTimes, cadence = plan.cadence
    let slowdown = plan.slowdown
    func time(_ i: Int) -> Double { i < frameTimes.count ? frameTimes[i] : (window[i].map { CMSampleBufferGetPresentationTimeStamp($0).seconds / slowdown } ?? .infinity) }
    var currentIndex = 0
    var cadenceIndex = 0  // the latest cadence frame at or before the current one

    for n in 0..<frameCount {
        // Constant frame rate: each output frame shows the captured frame nearest its source time (content drawn
        // at about the output's rate then maps one to one; "latest before" flipped between repeats and skips).
        let source = timeline.source(Double(n) / Double(fps))
        while sample(currentIndex + 1) != nil, time(currentIndex + 1) <= source + 0.0005 {
            currentIndex += 1
            if currentIndex < cadence.count && cadence[currentIndex] { cadenceIndex = currentIndex }
        }
        window = window.filter { $0.key >= min(cadenceIndex, currentIndex) - max(3, Int(plan.slowdown) * 2) }
        var shownIndex = currentIndex
        if sample(currentIndex + 1) != nil, time(currentIndex + 1) - source < source - time(currentIndex) { shownIndex = currentIndex + 1 }
        guard let shown = sample(shownIndex), let pixels = CMSampleBufferGetImageBuffer(shown), failure == nil else {
            throw ShellError(description: "Reading \(capture.path) stopped at \(source.fixed(2)) s: \(failure.map { "\($0)" } ?? "no frame there")")
        }
        var screen = CIImage(cvPixelBuffer: pixels)
        var interpolated = false
        // A frame the app held longer than one output frame while things moved (it drew slower than the video's
        // rate, or a slow motion stretched it) gets an in-between one made from the cadence frames around it,
        // unless the screen simply paused (nothing new within 60 ms).
        let segment = timeline.segment(at: source)
        if let interpolator, segment?.interpolate == true || scene.video.smooth {
            var next = cadenceIndex + 1
            while next < cadence.count, !cadence[next], sample(next) != nil { next += 1 }
            if next < cadence.count, let a = sample(cadenceIndex), let b = sample(next),
               let pa = CMSampleBufferGetImageBuffer(a), let pb = CMSampleBufferGetImageBuffer(b) {
                let ta = time(cadenceIndex), tb = time(next)
                let step = (segment?.rate ?? 1) / Double(fps)
                let phase = (source - ta) / (tb - ta)
                // Only motion one sees: a scroll or a sheet changes 16–25 levels of the frame between its frames,
                // a pulsing dot under 1; in-between frames cost ~100 ms each.
                // Slow motion always; otherwise only a scroll's shift (see `isShift`).
                let large = segment?.interpolate == true
                    || (plan.thumbs.difference(next, cadenceIndex) > 3 && plan.thumbs.isShift(cadenceIndex, next))
                if large, tb - ta > step * 1.25, tb - ta < 0.06, phase > 0.1, phase < 0.9,
                   let between = interpolator.frame(from: pa, at: ta, to: pb, at: tb, phase: phase) {
                    interpolated = true
                    if ProcessInfo.processInfo.environment["SHOWCASE_DEBUG_SMOOTH"] != nil {
                        log("  smooth n=\(n) out \((Double(n) / Double(fps)).fixed(3)) frames \(cadenceIndex)→\(next) pts \(CMSampleBufferGetPresentationTimeStamp(a).seconds.fixed(3))→\(CMSampleBufferGetPresentationTimeStamp(b).seconds.fixed(3)) times \(ta.fixed(3))→\(tb.fixed(3))")
                    }
                    screen = between
                }
            }
        }
        // Motion blur where a list flies: the cadence frames around the shown one moved it rigidly and far.
        if let blurrer, cadence.indices.contains(shownIndex), interpolated == false {
            var previous = shownIndex - 1
            // A slowed take's neighbors are a fraction of a frame away: the blur is of a whole one.
            let reach = plan.slowdown > 1 ? 0.9 / 60 : 0
            while previous > 0, !cadence[previous] || time(shownIndex) - time(previous) < reach { previous -= 1 }
            var following = shownIndex + 1
            while following < cadence.count, !cadence[following] || time(following) - time(shownIndex) < reach, sample(following) != nil { following += 1 }
            if previous >= 0, following < cadence.count, plan.thumbs.difference(previous, following) > 8,
               plan.thumbs.isShift(previous, following), time(following) - time(previous) < 0.08,
               let pp = sample(previous).flatMap(CMSampleBufferGetImageBuffer), let pf = sample(following).flatMap(CMSampleBufferGetImageBuffer),
               let blurred = blurrer.frame((shownIndex, pixels, time(shownIndex)), previous: (previous, pp, time(previous)), next: (following, pf, time(following))) {
                screen = blurred
            }
        }
        // A take slowed enough has the moments between two output frames for real: the shutter stays open over them.
        if !mode.draft, shutter > 0 {
            var exposed: [CVPixelBuffer] = []
            var i = shownIndex
            while i > 0, time(i) > source - shutter / 2, sample(i - 1) != nil { i -= 1 }
            while let frame = sample(i), time(i) <= source + shutter / 2 {
                if time(i) >= source - shutter / 2, let buffer = CMSampleBufferGetImageBuffer(frame) { exposed.append(buffer) }
                i += 1
            }
            if exposed.count > 1 {
                screen = exposed.dropFirst().enumerated().reduce(CIImage(cvPixelBuffer: exposed[0])) { sum, next in
                    sum.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: CIImage(cvPixelBuffer: next.element),
                                                                            kCIInputTimeKey: 1 / Double(next.offset + 2)])
                }
                exposures += 1
            }
        }
        screen = screen.oriented(plan.turn.image)
        let touches = overlay.map { OutputRenderer.Touches(overlay: $0, time: source - timeline.offset, screenPoints: plan.screenPoints) }
        for renderer in renderers { try renderer.render(screen: screen, at: n, touches: touches, uptime: source - timeline.offset) }
    }
    reader.cancelReading()
    for renderer in renderers { try renderer.finish() }

    let touches = zip(plan.spans.indices, plan.spans).map { i, span in
        RenderReport.Touch(step: i < plan.touchSteps.count ? plan.touchSteps[i].id : nil, start: plan.outputTime(span.start),
                           end: plan.outputTime(span.end), x: span.point.0, y: span.point.1)
    }
    let seconds = Date().timeIntervalSince(clock)
    return renderers.map { r in
        RenderReport(output: r.target.url.path, variant: plan.take.variant, frames: frameCount, seconds: Double(frameCount) / Double(fps),
                     fps: fps, size: r.video.size, captureOffset: timeline.offset,
                     segments: timeline.segments.map { .init(start: $0.start, end: $0.end, rate: $0.rate, interpolate: $0.interpolate) },
                     touches: touches, camera: r.reportKeys, stutters: plan.stutters, interpolatedFrames: interpolator?.count ?? 0,
                     motionBlurredFrames: blurrer?.count ?? exposures,
                     loopDifference: plan.loopDifference, renderSeconds: seconds, encoder: r.encoderKind)
    }
}
