import AVFoundation
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A grid of frames from a video, each labeled with its time: for reviewing a render without playing it.
func contactSheet(video: URL, output: URL, every step: Double = 0.5, tile: Int = 320, columns: Int = 10, times: [Double]? = nil) async throws {
    let asset = AVURLAsset(url: video)
    let duration = try await asset.load(.duration).seconds
    let generator = AVAssetImageGenerator(asset: asset)
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero
    generator.maximumSize = CGSize(width: tile, height: tile * 4)
    let marks = times ?? stride(from: 0.0, to: duration, by: step).map { $0 }
    var images: [(Double, CGImage)] = []
    for t in marks {
        let (image, _) = try await generator.image(at: CMTime(seconds: min(t, duration - 0.02), preferredTimescale: 600))
        images.append((t, image))
    }
    try contactSheet(images: images, output: output, columns: columns)
}

func contactSheet(images: [(Double, CGImage)], output: URL, columns: Int = 10) throws {
    guard let first = images.first?.1 else { return }
    let tw = first.width, th = first.height, label = 22
    let rows = (images.count + columns - 1) / columns
    let width = tw * min(columns, images.count), height = (th + label) * rows
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let font = CTFontCreateWithName("Menlo" as CFString, 14, nil)
    for (i, (t, image)) in images.enumerated() {
        let x = (i % columns) * tw, yTop = (i / columns) * (th + label)
        ctx.draw(image, in: CGRect(x: x, y: height - yTop - label - th, width: tw, height: th))
        let text = NSAttributedString(string: String(format: "%.2f s", t), attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0.8, green: 0, blue: 0, alpha: 1)])
        ctx.textPosition = CGPoint(x: x + 6, y: height - yTop - 16)
        CTLineDraw(CTLineCreateWithAttributedString(text), ctx)
    }
    let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
}
