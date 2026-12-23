import AVFoundation
import CoreVideo
import Foundation
import os

protocol FrameEncoder {
    func append(_ buffer: CVPixelBuffer, index: Int) throws
    func finish() throws
}

/// libx264 through ffmpeg, x264, Main profile, preset fast, constant
/// quality RF 22; at a constant 60 fps (the preset's VFR "same as source" would keep the capture's jitter).
final class X264Encoder: FrameEncoder {
    let process = Process()
    let input = Pipe()
    let width: Int, height: Int
    var row: [UInt8]

    init(url: URL, width: Int, height: Int, fps: Int, settings: Scene.Encoder, background: Bool = false, p3: Bool = false) throws {
        self.width = width; self.height = height
        row = [UInt8](repeating: 0, count: width * height * 3 / 2)
        let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let ffmpeg else { throw ShellError(description: "ffmpeg not found (brew install ffmpeg), or use encoder \"videotoolbox\"") }
        process.executableURL = URL(fileURLWithPath: ffmpeg)
        process.arguments = ["-hide_banner", "-loglevel", "error", "-y",
            // NV12 straight from Core Image (BT.709, video range): no color conversion left for ffmpeg.
            "-f", "rawvideo", "-pix_fmt", "nv12", "-color_range", "tv", "-colorspace", "bt709",
            "-s", "\(width)x\(height)", "-framerate", "\(fps)", "-i", "-",
            "-c:v", "libx264", "-preset", settings.preset, "-crf", "\(settings.crf)", "-profile:v", settings.profile,
            "-level", settings.level, "-pix_fmt", "yuv420p",
            // Display P3 is SMPTE 432 primaries with the sRGB transfer; the matrix stays BT.709 either way.
            "-x264-params", "colorprim=\(p3 ? "smpte432" : "bt709"):transfer=iec61966-2-1:colormatrix=bt709",
            "-color_primaries", p3 ? "smpte432" : "bt709", "-color_trc", "iec61966-2-1", "-colorspace", "bt709", "-color_range", "tv",
            "-r", "\(fps)", "-movflags", "+faststart", url.path]
        process.standardInput = input
        if background { process.qualityOfService = .background }
        try process.run()
    }

    /// Copies and writes on a serial queue (at most six frames queued), so decoding and the GPU keep going
    /// while x264 drains the pipe.
    private let queue = DispatchQueue(label: "showcase.x264")
    /// ffmpeg stopped reading (a full disk, a bad setting): its own message is on stderr.
    private let failed = OSAllocatedUnfairLock(initialState: false)
    private let slots = DispatchSemaphore(value: 6)

    func append(_ buffer: CVPixelBuffer, index: Int) throws {
        if failed.withLock({ $0 }) { throw ShellError(description: "ffmpeg stopped before the end of the video") }
        slots.wait()
        queue.async { [self] in
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            var offset = 0
            row.withUnsafeMutableBytes { out in
                for plane in 0..<2 {
                    let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!
                    let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
                    let rows = plane == 0 ? height : height / 2
                    for y in 0..<rows { memcpy(out.baseAddress! + offset, base + y * stride, width); offset += width }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            let handle = input.fileHandleForWriting
            row.withUnsafeMutableBytes { bytes in
                do { try handle.write(contentsOf: Data(bytesNoCopy: bytes.baseAddress!, count: offset, deallocator: .none)) } catch { failed.withLock { $0 = true } }
            }
            slots.signal()
        }
    }

    func finish() throws {
        queue.sync {}
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        if process.terminationStatus != 0 { throw ShellError(description: "ffmpeg failed (\(process.terminationStatus))") }
    }
}

/// The hardware H.264 encoder: several times faster, for previews.
final class VideoToolboxEncoder: FrameEncoder {
    let writer: AVAssetWriter
    let input: AVAssetWriterInput
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    let fps: Int

    init(url: URL, width: Int, height: Int, fps: Int, settings: Scene.Encoder, p3: Bool = false) throws {
        try? FileManager.default.removeItem(at: url)
        self.fps = fps
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: p3 ? AVVideoColorPrimaries_P3_D65 : AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: settings.bitrateMbps * 1_000_000,
                                              AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                                              AVVideoExpectedSourceFrameRateKey: fps, AVVideoMaxKeyFrameIntervalKey: fps * 2,
                                              AVVideoAllowFrameReorderingKey: true],
        ])
        input.expectsMediaDataInRealTime = false
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
    }

    /// Appends on a serial queue (at most six frames queued), so the GPU keeps rendering while the encoder is busy.
    private let queue = DispatchQueue(label: "showcase.videotoolbox")
    private let slots = DispatchSemaphore(value: 6)
    private var failure: Error?

    func append(_ buffer: CVPixelBuffer, index: Int) throws {
        if let failure { throw failure }
        slots.wait()
        queue.async { [self] in
            while !input.isReadyForMoreMediaData && writer.status == .writing { usleep(200) }
            if failure == nil, !adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps))) {
                failure = ShellError(description: "VideoToolbox append failed: \(writer.error?.localizedDescription ?? "?")")
            }
            slots.signal()
        }
    }

    func finish() throws {
        queue.sync {}
        if let failure { throw failure }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        if writer.status != .completed { throw ShellError(description: "Writer: \(writer.error?.localizedDescription ?? "failed")") }
    }
}

/// Discards frames: for timing the composition alone (SHOWCASE_NULL_ENCODER=1).
final class NullEncoder: FrameEncoder {
    func append(_ buffer: CVPixelBuffer, index: Int) throws {}
    func finish() throws {}
}
