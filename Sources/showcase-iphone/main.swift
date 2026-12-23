// showcase-iphone <output.mp4> — records a USB-connected iPhone's screen for showcase (see Device.swift there).
// The phone's screen is a CoreMediaIO "iOS Device" once screen capture devices are allowed; it switches its USB
// configuration into screen capture when a session opens it, which takes a few seconds. Talks over stdin/stdout:
// prints "ready <name>" once frames come, writes frames from a "start" line on, and on "stop" (or end of input)
// finishes the file and prints "done <host uptime of the first written frame> <frames> <dropped>". Frames come at a
// steady 60 Hz (1206 × 2622 on an iPhone 17 Pro), stamped with the Mac's host time (CLOCK_UPTIME_RAW); written HEVC
// at 80 Mbit/s with the Display P3 tags of the simulator's captures. Top-level code on the main run loop, as
// CoreMediaIO wants it. Needs the Camera permission for the app running it.
import AVFoundation
import CoreMediaIO
import Foundation

func fail(_ message: String) -> Never {
    print("error \(message)")
    fflush(stdout)
    exit(1)
}

guard CommandLine.arguments.count > 1 else { fail("usage: showcase-iphone <output.mp4>") }
let output = URL(fileURLWithPath: CommandLine.arguments[1])
guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
    fail("no Camera permission for screen capture: allow it for the app running showcase in System Settings → Privacy & Security → Camera")
}

var address = CMIOObjectPropertyAddress(
    mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
    mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
    mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
var allow: UInt32 = 1
CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &allow)

let deadline = Date().addingTimeInterval(30)
var device: AVCaptureDevice?
while device == nil && Date() < deadline {
    device = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .muxed, position: .unspecified).devices.first
    if device == nil { RunLoop.current.run(until: Date().addingTimeInterval(0.5)) }
}
guard let device else { fail("no iPhone screen to capture: connect it by USB and unlock it") }

final class Sink: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "showcase.iphone.capture")
    var writing = false
    var writer: AVAssetWriter?
    var input: AVAssetWriterInput?
    var firstTime: Double?
    var lastTime = -Double.infinity
    var seen = 0
    var frames = 0
    var dropped = 0

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        seen += 1
        guard writing, let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        guard time > lastTime else { return }
        lastTime = time
        if writer == nil {
            guard makeWriter(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels)) else { writing = false; return }
            firstTime = time
        }
        guard let input, input.isReadyForMoreMediaData, let firstTime,
              let retimed = try? CMSampleBuffer(copying: sample, withNewTiming: [CMSampleTimingInfo(
                  duration: .invalid, presentationTimeStamp: CMTime(seconds: time - firstTime, preferredTimescale: 600_000), decodeTimeStamp: .invalid)]) else {
            dropped += 1
            return
        }
        if input.append(retimed) { frames += 1 } else { dropped += 1 }
    }

    private func makeWriter(width: Int, height: Int) -> Bool {
        try? FileManager.default.removeItem(at: output)
        guard let writer = try? AVAssetWriter(outputURL: output, fileType: .mp4) else { return false }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 80_000_000, AVVideoExpectedSourceFrameRateKey: 60],
        ])
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        (self.writer, self.input) = (writer, input)
        return true
    }
}

let sink = Sink()
let session = AVCaptureSession()
do { session.addInput(try AVCaptureDeviceInput(device: device)) } catch { fail("can't open \(device.localizedName): \(error)") }
let video = AVCaptureVideoDataOutput()
video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
video.alwaysDiscardsLateVideoFrames = false
video.setSampleBufferDelegate(sink, queue: sink.queue)
session.addOutput(video)
session.startRunning()
while sink.queue.sync(execute: { sink.seen }) == 0 && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
guard sink.queue.sync(execute: { sink.seen }) > 0 else { fail("the iPhone's screen sent no frames (unlock it)") }
print("ready \(device.localizedName)")
fflush(stdout)

func finish() -> Never {
    session.stopRunning()
    sink.queue.sync { sink.writing = false }
    guard let writer = sink.writer, let input = sink.input, let firstTime = sink.firstTime else { fail("no frames were written") }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    guard writer.status == .completed else { fail("writer: \(writer.error?.localizedDescription ?? "failed")") }
    print("done \(firstTime) \(sink.frames) \(sink.dropped)")
    fflush(stdout)
    exit(0)
}

Thread.detachNewThread {
    while let line = readLine() {
        switch line.trimmingCharacters(in: .whitespaces) {
        case "start": sink.queue.async { sink.writing = true }
        case "stop": DispatchQueue.main.async { finish() }
        default: break
        }
    }
    DispatchQueue.main.async { finish() }
}
RunLoop.main.run()
