import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// A phone frame PNG and its screen opening, found from its alpha: the transparent region connected to the
/// image's center. Any bezel works without measuring insets by hand.
struct PhoneFrame {
    let image: CIImage
    let size: CGSize
    /// The opening's bounding box in image pixels, top-left origin.
    let hole: CGRect
    /// The opening as a mask (white inside, the frame's own antialiased edge kept), image-sized, CI coordinates.
    let mask: CIImage
    /// The phone's silhouette (opaque frame plus opening), for the shadow.
    let silhouette: CIImage

    static func load(_ url: URL) throws -> PhoneFrame {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ShellError(description: "Can't read frame \(url.path)")
        }
        let w = cg.width, h = cg.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        // rgba rows are top-down here (CGContext memory starts at the top row).
        let alpha = { (x: Int, y: Int) -> UInt8 in rgba[(y * w + x) * 4 + 3] }

        // Flood fill the opening from the center through pixels that aren't fully opaque.
        var inside = [Bool](repeating: false, count: w * h)
        var stack = [(w / 2, h / 2)]
        var minX = w, minY = h, maxX = 0, maxY = 0
        while let (x, y) = stack.popLast() {
            guard x >= 0, y >= 0, x < w, y < h, !inside[y * w + x], alpha(x, y) < 250 else { continue }
            inside[y * w + x] = true
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            stack.append((x + 1, y)); stack.append((x - 1, y)); stack.append((x, y + 1)); stack.append((x, y - 1))
        }
        if minX == 0 || minY == 0 || maxX == w - 1 || maxY == h - 1 {
            throw ShellError(description: "Frame \(url.lastPathComponent): the screen opening isn't enclosed by the frame")
        }
        var maskBytes = [UInt8](repeating: 0, count: w * h)
        var silhouetteBytes = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w {
            let a = alpha(x, y)
            if inside[y * w + x] { maskBytes[y * w + x] = 255 - a }
            silhouetteBytes[y * w + x] = inside[y * w + x] ? 255 : a
        } }
        // The opening's interior lies inside its bounding box; everything outside the frame stays transparent.
        func gray(_ bytes: [UInt8]) -> CIImage {
            let data = Data(bytes)
            let provider = CGDataProvider(data: data as CFData)!
            let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: w,
                                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
            return CIImage(cgImage: image)
        }
        return PhoneFrame(image: CIImage(cgImage: cg), size: CGSize(width: w, height: h),
                          hole: CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1),
                          mask: gray(maskBytes), silhouette: gray(silhouetteBytes))
    }

    /// The iPhone's picture, where one was put: Apple's aren't in the repository.
    static var iPhone: URL { repoRoot.appendingPathComponent("assets/frames/iphone-18-pro-black.png") }

    /// The frame for a screen of `points`: the scene's own, or the iPhone's picture where there is one and the screen has its shape, or one
    /// drawn for it. Turned with the app.
    static func choose(_ name: String?, points: CGSize, deviceType: String, turn: Turn) throws -> PhoneFrame {
        let upright = CGSize(width: min(points.width, points.height), height: max(points.width, points.height))
        let frame: PhoneFrame
        switch name {
        case "drawn"?, "none"?: frame = draw(upright, deviceType: deviceType, bezel: name == "drawn")
        case let path?: frame = try load(URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)))
        case nil:
            let phone = FileManager.default.fileExists(atPath: iPhone.path) ? try load(iPhone) : nil
            let fits = phone.map { abs((upright.width / upright.height) / ($0.hole.width / $0.hole.height) - 1) < 0.015 } ?? false
            frame = fits ? phone! : draw(upright, deviceType: deviceType, bezel: true)
        }
        return frame.turned(turn)
    }

    func turned(_ turn: Turn) -> PhoneFrame {
        if turn == .none { return self }
        return PhoneFrame(image: image.oriented(turn.image), size: turn.size(size), hole: turn.turned(hole, in: size),
                          mask: mask.oriented(turn.image), silhouette: silhouette.oriented(turn.image))
    }

    /// A plain dark device around a screen: a black bezel in a thin metal rim. Without the bezel, only the screen's
    /// rounded corners.
    static func draw(_ screen: CGSize, deviceType: String, bezel: Bool) -> PhoneFrame {
        let scale = 3.0
        // Phones' corners are far rounder than tablets' and their bezel thinner.
        let isPhone = screen.width / screen.height < 0.6
        let radius = (isPhone ? 55.0 : 20.0) * scale, border = (bezel ? (isPhone ? 9.0 : 22.0) : 0) * scale, rim = (bezel ? 3.0 : 0) * scale
        let hole = CGRect(x: border + rim, y: border + rim, width: (screen.width * scale).rounded(), height: (screen.height * scale).rounded())
        let size = CGSize(width: hole.maxX + border + rim, height: hole.maxY + border + rim)
        func context(gray: Bool) -> CGContext {
            CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                      space: gray ? CGColorSpaceCreateDeviceGray() : CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: gray ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.premultipliedLast.rawValue)!
        }
        func rounded(_ rect: CGRect, _ radius: Double) -> CGPath { CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil) }
        let body = CGRect(origin: .zero, size: size)
        let shapes: [(CGRect, Double, CGFloat)] = [(body, radius + border + rim, 0.30), (body.insetBy(dx: rim, dy: rim), radius + border, 0.02)]
        let image = context(gray: false)
        if bezel {
            for (rect, r, level) in shapes {
                image.addPath(rounded(rect, r))
                image.setFillColor(CGColor(srgbRed: level, green: level, blue: level * 1.03, alpha: 1))
                image.fillPath()
            }
            image.setBlendMode(.clear)
            image.addPath(rounded(hole, radius))
            image.fillPath()
        }
        func mask(_ rect: CGRect, _ radius: Double) -> CIImage {
            let c = context(gray: true)
            c.setFillColor(gray: 0, alpha: 1); c.fill(body)
            c.addPath(rounded(rect, radius)); c.setFillColor(gray: 1, alpha: 1); c.fillPath()
            return CIImage(cgImage: c.makeImage()!)
        }
        return PhoneFrame(image: CIImage(cgImage: image.makeImage()!), size: size, hole: hole, mask: mask(hole, radius),
                          silhouette: mask(body, radius + border + rim))
    }
}

/// Soft four-color backgrounds. Each palette's colors sit at fixed spots and blend by distance.
enum Background {
    static let palettes: [String: [String]] = [
        "vivid": ["89B4EE", "C3A5F2", "CEBFEE", "99CFDE"],
        "pastel": ["B4CEDE", "DFCEE5", "BFD6D8", "E3D8E7"],
        "sage": ["C8DACD", "AEC5B1", "E1E4CB", "B2C8BD"],
        "warm": ["E8BA9F", "DCB4BF", "EAD9B1", "D5ABA0"],
        "graphite": ["252A33", "31394B", "202633", "414654"],
        "telegram": ["5AB3F0", "8CC8F5", "3D8FD9", "A9D7F7"],
    ]

    /// After Effects' 4-Color Gradient: four colored points blended by inverse distance to the `power`.
    static let meshes: [String: Scene.Mesh] = [
        "miniapp": Scene.Mesh(points: [.init(at: [0.495, -0.2], color: "31CF60"), .init(at: [0.748, -0.2], color: "28BB83"),
                                       .init(at: [0.01, 0.815], color: "007FFF"), .init(at: [1.2, 0.891], color: "0390F4")], power: 1.875),
        "voice": Scene.Mesh(points: [.init(at: [0.25, 0.287], color: "29C09B"), .init(at: [0.798, 0.059], color: "29C095"),
                                     .init(at: [0.1, 0.9], color: "0074F2"), .init(at: [0.874, 0.696], color: "008CFF")], power: 2),
        "sharing": Scene.Mesh(points: [.init(at: [0.25, 0.29], color: "C9D184"), .init(at: [0.8, 0.06], color: "B3CA82"),
                                       .init(at: [0.1, 0.9], color: "7DB985"), .init(at: [0.87, 0.7], color: "64B082")], power: 2),
    ]

    /// Linear gradients. "walt": deep navy to sky blue, a little more saturated.
    static let gradients: [String: Scene.Gradient] = [
        "walt": Scene.Gradient(stops: [.init(at: 0.05, color: "00071B"), .init(at: 0.25, color: "072B54"), .init(at: 0.5, color: "075DB5"),
                                       .init(at: 0.75, color: "159CFA"), .init(at: 1, color: "95DCFF")], saturation: 1.15),
    ]

    static var names: [String] { (Array(palettes.keys) + Array(meshes.keys) + Array(gradients.keys)).sorted() }

    static func rgb(_ hex: String) -> (Double, Double, Double) {
        let v = UInt32(hex.replacingOccurrences(of: "#", with: ""), radix: 16) ?? 0
        return (Double((v >> 16) & 255), Double((v >> 8) & 255), Double(v & 255))
    }

    static func make(_ spec: Scene.BackgroundSpec, size: CGSize) -> CIImage {
        let colors: [(Double, Double, Double)]
        let spots: [(Double, Double)]
        let weight: (Double) -> Double
        let mesh: Scene.Mesh?
        var gradient: Scene.Gradient?
        switch spec {
        case .mesh(let m): mesh = m
        case .named(let name): mesh = meshes[name]; gradient = gradients[name]
        case .gradient(let g): mesh = nil; gradient = g
        }
        if let gradient { return linear(gradient, size: size) }
        if let mesh {
            colors = mesh.points.map { rgb($0.color) }
            spots = mesh.points.map { ($0.at[0], $0.at[1]) }
            let power = mesh.power
            weight = { d in 1 / pow(max(d, 1e-4), power) }
        } else {
            guard case .named(let name) = spec else { fatalError() }
            let hexes = palettes[name] ?? [name, name, name, name]  // a color: `SceneCheck` lets no other name through
            colors = hexes.map(rgb)
            spots = [(0.85, 0.85), (0.3, 0.75), (0.15, 0.12), (0.7, 0.2)]
            weight = { d in let t = max(0, 1.0 - d / 1.1); return t * t * t + 1e-6 }
        }
        // Computed at full size on the CPU (rows in parallel), with a ±1 level random dither so the encoder
        // doesn't band the gradient; opaque and in sRGB, no compositing involved.
        let w = Int(size.width), h = Int(size.height)
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        pixels.withUnsafeMutableBufferPointer { buffer in
            let out = buffer.baseAddress!
            DispatchQueue.concurrentPerform(iterations: h) { y in
                var seed = UInt64(y &* 2654435761 &+ 1)
                for x in 0..<w {
                    let fx = Double(x) / Double(w - 1), fy = Double(y) / Double(h - 1)
                    var total = 0.0, r = 0.0, g = 0.0, b = 0.0
                    for (c, s) in zip(colors, spots) {
                        let d = ((fx - s.0) * (fx - s.0) + (fy - s.1) * (fy - s.1)).squareRoot()
                        let k = weight(d)
                        total += k; r += k * c.0; g += k * c.1; b += k * c.2
                    }
                    seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
                    let dither = Double(seed % 1000) / 1000.0 - 0.5
                    let i = (y * w + x) * 4
                    out[i] = UInt8(min(255, max(0, r / total + dither)).rounded())
                    out[i + 1] = UInt8(min(255, max(0, g / total + dither)).rounded())
                    out[i + 2] = UInt8(min(255, max(0, b / total + dither)).rounded())
                }
            }
        }
        return image(pixels, width: w, height: h)
    }

    private static func linear(_ g: Scene.Gradient, size: CGSize) -> CIImage {
        let stops = g.stops.sorted { $0.at < $1.at }.map { ($0.at, rgb($0.color)) }
        let w = Int(size.width), h = Int(size.height)
        let (ax, ay) = (g.from[0] * size.width, g.from[1] * size.height)
        let (dx, dy) = (g.to[0] * size.width - ax, g.to[1] * size.height - ay)
        let length2 = max(1e-9, dx * dx + dy * dy)
        func color(_ t: Double) -> (Double, Double, Double) {
            guard let first = stops.first, let last = stops.last else { return (0, 0, 0) }
            if t <= first.0 { return first.1 }
            if t >= last.0 { return last.1 }
            let b = stops.firstIndex { $0.0 > t }!
            let (s0, s1) = (stops[b - 1], stops[b])
            let f = (t - s0.0) / max(1e-9, s1.0 - s0.0)
            return (s0.1.0 + (s1.1.0 - s0.1.0) * f, s0.1.1 + (s1.1.1 - s0.1.1) * f, s0.1.2 + (s1.1.2 - s0.1.2) * f)
        }
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        pixels.withUnsafeMutableBufferPointer { buffer in
            let out = buffer.baseAddress!
            DispatchQueue.concurrentPerform(iterations: h) { y in
                var seed = UInt64(y &* 2654435761 &+ 1)
                for x in 0..<w {
                    let t = ((Double(x) - ax) * dx + (Double(y) - ay) * dy) / length2
                    var (r, gr, b) = color(t)
                    if g.saturation != 1 {
                        let luma = 0.2126 * r + 0.7152 * gr + 0.0722 * b
                        (r, gr, b) = (luma + (r - luma) * g.saturation, luma + (gr - luma) * g.saturation, luma + (b - luma) * g.saturation)
                    }
                    seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
                    let dither = Double(seed % 1000) / 1000.0 - 0.5
                    let i = (y * w + x) * 4
                    out[i] = UInt8(min(255, max(0, r + dither)).rounded())
                    out[i + 1] = UInt8(min(255, max(0, gr + dither)).rounded())
                    out[i + 2] = UInt8(min(255, max(0, b + dither)).rounded())
                }
            }
        }
        return image(pixels, width: w, height: h)
    }

    /// Opaque sRGB pixels as an image.
    private static func image(_ pixels: [UInt8], width w: Int, height h: Int) -> CIImage {
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                         provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
        return CIImage(cgImage: cg)
    }
}
