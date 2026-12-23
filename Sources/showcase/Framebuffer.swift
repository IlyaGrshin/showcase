import AVFoundation
import CoreVideo
import Foundation
import SimCapture

/// What records a take's screen: `simctl io recordVideo`, or the simulator's framebuffer.
protocol CaptureRecorder: AnyObject {
    /// Host uptime (CLOCK_UPTIME_RAW) of the video's time zero.
    var startedUptime: Double { get }
    func start() throws
    func stop() throws
}

extension Recorder: CaptureRecorder {}

/// The simulator's screen straight from its framebuffer (`device.capture: "framebuffer"`): a frame for every change,
/// stamped with the host time of the change — the display's own steady 60 Hz (±1 ms), where `simctl`'s stamps
/// jittered 2–25 ms; under load the simulator's own rendering jitters too, so the times still go through `dejitter`)
/// — and encoded by the hardware HEVC encoder at 80 Mbit/s. The framebuffer holds the screen as the simulator
/// composes it, Dynamic Island included, in Display P3: a button's #0088FF came out #018AFF, where
/// simctl's capture gave #078CE6.
final class FramebufferRecorder: CaptureRecorder {
    private let udid: String
    private let output: URL
    private var framebuffer: SCFramebuffer?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private let queue = DispatchQueue(label: "showcase.framebuffer.writer")
    private var timebase = mach_timebase_info_data_t()
    private var firstTime: UInt64?
    private var lastTime: UInt64 = 0
    private(set) var startedUptime: Double = 0
    private(set) var frames = 0
    private(set) var dropped = 0
    private let space = CGColorSpace(name: CGColorSpace.displayP3)!

    init(udid: String, output: URL) {
        self.udid = udid
        self.output = output
        mach_timebase_info(&timebase)
    }

    private func seconds(_ machTime: UInt64) -> Double {
        Double(machTime) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }

    func start() throws {
        let framebuffer = try SCFramebuffer(udid: udid)
        self.framebuffer = framebuffer
        let width = Int(framebuffer.size.width), height = Int(framebuffer.size.height)
        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
            // Display P3, as simctl's captures are tagged.
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 80_000_000, AVVideoExpectedSourceFrameRateKey: 60],
        ])
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        writer.add(input)
        guard writer.startWriting() else { throw ShellError(description: "Framebuffer writer: \(writer.error?.localizedDescription ?? "?")") }
        writer.startSession(atSourceTime: .zero)
        (self.writer, self.input, self.adaptor) = (writer, input, adaptor)
        startedUptime = uptime()
        framebuffer.start { [weak self] surface, machTime in self?.capture(surface, machTime) }
        // The first frame comes at once; wait for it so the take starts on a picture.
        let deadline = Date().addingTimeInterval(3)
        while frames == 0 && Date() < deadline { usleep(5_000) }
    }

    /// Called on the framebuffer's queue right after a change: the frame is copied before the next one lands.
    private func capture(_ surface: IOSurfaceRef, _ machTime: UInt64) {
        guard let adaptor, let input, let pool = adaptor.pixelBufferPool else { return }
        if firstTime == nil {
            firstTime = machTime
            startedUptime = seconds(machTime)
        }
        // Changes reach us in order, but the first frame (sent as the callbacks start) may land after one.
        guard machTime > lastTime else { return }
        lastTime = machTime
        guard input.isReadyForMoreMediaData else { dropped += 1; return }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { dropped += 1; return }
        IOSurfaceLock(surface, .readOnly, nil)
        CVPixelBufferLockBaseAddress(buffer, [])
        let rows = min(IOSurfaceGetHeight(surface), CVPixelBufferGetHeight(buffer))
        let from = IOSurfaceGetBaseAddress(surface), fromStride = IOSurfaceGetBytesPerRow(surface)
        let to = CVPixelBufferGetBaseAddress(buffer)!, toStride = CVPixelBufferGetBytesPerRow(buffer)
        let rowBytes = min(fromStride, toStride)
        if fromStride == toStride {
            memcpy(to, from, rows * fromStride)
        } else {
            for y in 0..<rows { memcpy(to + y * toStride, from + y * fromStride, rowBytes) }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        IOSurfaceUnlock(surface, .readOnly, nil)
        CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        let time = CMTime(seconds: seconds(machTime) - startedUptime, preferredTimescale: 600_000)
        queue.async { [self] in
            // Checked again here: the input can stop being ready between the check above and this turn of the writer's
            // queue, and appending then throws (it killed a take under load: "A pixel buffer cannot be appended when
            // readyForMoreMediaData is NO").
            guard input.isReadyForMoreMediaData else { dropped += 1; return }
            if adaptor.append(buffer, withPresentationTime: time) { frames += 1 } else { dropped += 1 }
        }
    }

    func stop() throws {
        framebuffer?.stop()
        framebuffer = nil
        queue.sync {}
        guard let writer, let input else { return }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        if writer.status != .completed { throw ShellError(description: "Framebuffer writer: \(writer.error.map { "\($0)" } ?? "failed") after \(frames) frames, \(dropped) dropped") }
        if dropped > 0 { log("Framebuffer capture: \(frames) frames, \(dropped) dropped") }
    }
}
