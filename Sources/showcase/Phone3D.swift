import CoreGraphics
import CoreImage
import Foundation
import Metal
import SceneKit
import AppKit
import simd

/// A USDZ phone drawn in 3D in place of the frame PNG (`video.model`), with the captured screen on its display and
/// turned by the pose the fake CoreMotion logged (`tilt` steps). Made for apple.com's AR models (iPhone 18 Pro's
/// carries a front and a back view; the first phone with a screen is taken): the screen is the large flat mesh with
/// an emission texture, and its place and size set everything else, so at rest the display lies exactly where the
/// frame PNG's opening would hold the screen and the camera framings, touches and shadow work unchanged.
final class Phone3D {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let renderer: SCNRenderer
    private let tilt = SCNNode()
    private let cameraNode = SCNNode()
    private let screenMaterial: SCNMaterial
    /// The display's size in the model's units (centimeters).
    let screenSize: CGSize
    private var screenTexture: MTLTexture?
    /// A ring of targets: Core Image reads a frame's lazily, while up to three frames are in flight (`render`'s
    /// pipeline), so the next frames must draw elsewhere.
    private var targetRing: [MTLTexture] = []
    /// The multisampled color and depth are done with once a frame is drawn: one of each does for all.
    private var samplesTarget: (color: MTLTexture, depth: MTLTexture)?
    private var ringIndex = 0
    private var isWarm = false
    /// SceneKit's working space, in half floats: Display P3's colors past sRGB lie outside 0…1 and are kept.
    private let linearSRGB = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!

    /// The camera's distance as a multiple of the display's height: about half a meter from an iPhone, a natural
    /// perspective for a phone held up to a camera (closer exaggerates the near edge of a tilt).
    static let distance = 3.3
    /// Room around the display for the body and a tilt's growth: the body is 1.08 × 1.04 of the display; a 20°
    /// pitch brings the near edge ~5% closer.
    static let margin = (width: 1.34, height: 1.18)
    static let supersampling = 2.0
    static let samples = 4

    static func resolve(_ name: String) -> URL {
        if !name.contains("/") && !name.hasSuffix(".usdz") { return repoRoot.appendingPathComponent("assets/models/\(name).usdz") }
        return URL(fileURLWithPath: name, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
    }

    /// `variant` picks one of the model's own variants (apple.com's carries a "Color" set — Black, Burgundy, Glacier,
    /// Silver — with Burgundy selected): a layer over it selects it, as AR Quick Look's color picker does.
    /// `color` (hex) repaints the body instead: the main metal (the material on the most vertices) takes it, every
    /// other colored solid material its hue at its own lightness relative to the metal's; textures are kept.
    init(url: URL, device: MTLDevice, variant: String? = nil, color: String? = nil) throws {
        self.device = device
        queue = device.makeCommandQueue()!
        let source = try SCNScene(url: variant.map { try Phone3D.selecting($0, in: url) } ?? url, options: nil)
        let root = source.rootNode
        func worldBox(_ node: SCNNode) -> (SIMD3<Float>, SIMD3<Float>) {
            let (a, b) = node.boundingBox
            var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude), hi = -lo
            for x in [a.x, b.x] { for y in [a.y, b.y] { for z in [a.z, b.z] {
                let p = node.simdConvertPosition(SIMD3(Float(x), Float(y), Float(z)), to: root)
                lo = simd_min(lo, p); hi = simd_max(hi, p)
            } } }
            return (lo, hi)
        }
        // The display: a large flat mesh whose material shows an image through its emission.
        var screens: [SCNNode] = []
        root.enumerateChildNodes { node, _ in
            guard let material = node.geometry?.firstMaterial, material.emission.contents is URL || material.emission.contents is String else { return }
            let (lo, hi) = worldBox(node)
            let extent = hi - lo
            if extent.max() > 5 * max(extent.min(), 0.001) { screens.append(node) }
        }
        guard let screen = screens.first else {
            throw ShellError(description: "\(url.lastPathComponent): no display found (a flat mesh with an emission texture)")
        }
        // The phone: the highest ancestor holding no other display.
        var phone = screen
        while let parent = phone.parent, parent !== root {
            var holdsAnother = false
            parent.enumerateChildNodes { node, stop in
                if node !== screen, screens.contains(where: { $0 === node }) { holdsAnother = true; stop.pointee = true }
            }
            if holdsAnother { break }
            phone = parent
        }
        let (lo, hi) = worldBox(screen)
        let extent = hi - lo
        // The display's plane is its thinnest axis; its long axis is the phone's height. Front: away from the body.
        let normalAxis = extent.x < extent.y ? (extent.x < extent.z ? 0 : 2) : (extent.y < extent.z ? 1 : 2)
        let inPlane = [0, 1, 2].filter { $0 != normalAxis }
        let heightAxis = extent[inPlane[0]] > extent[inPlane[1]] ? inPlane[0] : inPlane[1]
        let center = (lo + hi) / 2
        let (bodyLo, bodyHi) = worldBox(phone)
        let bodyCenter = (bodyLo + bodyHi) / 2
        var front = SIMD3<Float>(0, 0, 0)
        front[normalAxis] = center[normalAxis] > bodyCenter[normalAxis] ? 1 : -1
        // Up: toward the end where the cameras are, the far side of the body's center along the height (the camera
        // bump makes the body's box reach further toward the top on the back).
        var up = SIMD3<Float>(0, 0, 0)
        up[heightAxis] = 1
        var topProbe = false
        phone.enumerateChildNodes { node, _ in
            guard node.geometry != nil else { return }
            let (a, b) = worldBox(node)
            // Small parts standing out of the back: the camera plateau's lenses.
            let backOut = front[normalAxis] > 0 ? a[normalAxis] < lo[normalAxis] - extent[heightAxis] * 0.03
                                                : b[normalAxis] > hi[normalAxis] + extent[heightAxis] * 0.03
            if backOut, (b - a).max() < extent[heightAxis] * 0.2 {
                topProbe = topProbe || ((a + b) / 2)[heightAxis] > center[heightAxis]
            }
        }
        if !topProbe { up[heightAxis] = -1 }
        let right = simd_cross(up, front)
        let width = abs(simd_dot(extent, right)), height = abs(simd_dot(extent, up))
        screenSize = CGSize(width: CGFloat(width), height: CGFloat(height))

        // Re-based: the display's center at the origin, facing +z, its top +y.
        let holder = SCNNode()
        let world = phone.simdWorldTransform
        phone.removeFromParentNode()
        phone.simdTransform = world
        holder.addChildNode(phone)
        let basis = simd_float4x4(rows: [SIMD4(right, 0), SIMD4(up, 0), SIMD4(front, 0), SIMD4(0, 0, 0, 1)])
        holder.simdTransform = basis * simd_float4x4(translation: -center)
        tilt.addChildNode(holder)
        if let color { Phone3D.repaint(phone, as: color) }

        screenMaterial = screen.geometry!.firstMaterial!.copy() as! SCNMaterial
        screen.geometry = screen.geometry!.copy() as? SCNGeometry
        screen.geometry!.materials = [screenMaterial]
        screenMaterial.lightingModel = .constant
        screenMaterial.emission.contents = nil
        screenMaterial.diffuse.mipFilter = .linear
        screenMaterial.diffuse.minificationFilter = .linear
        screenMaterial.diffuse.magnificationFilter = .linear
        screenMaterial.diffuse.maxAnisotropy = 16

        let scene = SCNScene()
        scene.rootNode.addChildNode(tilt)
        scene.lightingEnvironment.contents = Phone3D.studio()
        scene.lightingEnvironment.intensity = 1.6
        cameraNode.camera = SCNCamera()
        scene.rootNode.addChildNode(cameraNode)
        renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = scene
        renderer.pointOfView = cameraNode
        renderer.autoenablesDefaultLighting = false
    }

    /// The phone's turn from facing the camera, as CoreMotion's attitude has it relative to the rest pose:
    /// about its x axis by `pitch`, then its own y axis by `roll`.
    /// A layer over `url` selecting `variant` in the first variant set authored on a root prim (found in the
    /// model's text form, `usdcat`), written to a temporary folder; SceneKit's USD import composes it.
    private static func selecting(_ variant: String, in url: URL) throws -> URL {
        let text = try run("/usr/bin/usdcat", [url.path], quiet: true)
        let pattern = #"(?m)^over "([^"]+)" \(\s*\n(?:[^\n]*\n){0,3}?\s*variants = \{\s*\n\s*string (\w+) = "#
        let regex = try NSRegularExpression(pattern: pattern)
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let prim = Range(match.range(at: 1), in: text).map({ String(text[$0]) }),
              let set = Range(match.range(at: 2), in: text).map({ String(text[$0]) }) else {
            throw ShellError(description: "\(url.lastPathComponent): no variant set to pick \"\(variant)\" from")
        }
        // The root layer's units and up axis: a layer over another doesn't inherit them.
        var header = ["defaultPrim = \"\(prim)\""]
        for key in ["metersPerUnit", "upAxis"] {
            if let r = text.range(of: #"(?m)^\s*"# + key + #" = [^\n]+"#, options: .regularExpression) {
                header.append(text[r].trimmingCharacters(in: .whitespaces))
            }
        }
        let layer = [
            "#usda 1.0", "(",
        ] + header.map { "    " + $0 } + [
            "    subLayers = [@\(url.path)@]", ")", "",
            "over \"\(prim)\" (", "    variants = {", "        string \(set) = \"\(variant)\"", "    }", ")", "{", "}", "",
        ]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("showcase-models", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let out = directory.appendingPathComponent("\(url.deletingPathExtension().lastPathComponent)-\(variant).usda")
        try layer.joined(separator: "\n").write(to: out, atomically: true, encoding: .utf8)
        return out
    }

    private static func repaint(_ phone: SCNNode, as hex: String) {
        var counts: [ObjectIdentifier: (SCNMaterial, Int)] = [:]
        phone.enumerateHierarchy { node, _ in
            guard let g = node.geometry else { return }
            let v = g.sources(for: .vertex).first?.vectorCount ?? 0
            for m in g.materials { counts[ObjectIdentifier(m), default: (m, 0)].1 += v }
        }
        func rgb(_ m: SCNMaterial) -> (Double, Double, Double)? {
            guard let c = (m.diffuse.contents as? NSColor)?.usingColorSpace(.sRGB) else { return nil }
            return (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
        }
        func luma(_ c: (Double, Double, Double)) -> Double { 0.2126 * c.0 + 0.7152 * c.1 + 0.0722 * c.2 }
        let v = UInt32(hex.replacingOccurrences(of: "#", with: ""), radix: 16) ?? 0
        let target = (Double((v >> 16) & 255) / 255, Double((v >> 8) & 255) / 255, Double(v & 255) / 255)
        guard let body = counts.values.filter({ rgb($0.0) != nil }).max(by: { $0.1 < $1.1 })?.0, let base = rgb(body) else { return }
        for (material, _) in counts.values {
            guard let c = rgb(material) else { continue }
            let saturation = max(c.0, c.1, c.2) - min(c.0, c.1, c.2)
            guard material === body || saturation > 0.04 else { continue }
            let k = material === body ? 1 : min(3, luma(c) / max(luma(base), 0.01))
            material.diffuse.contents = NSColor(srgbRed: min(1, target.0 * k), green: min(1, target.1 * k), blue: min(1, target.2 * k), alpha: 1)
        }
    }

    private static func orientation(pitch: Double, roll: Double) -> simd_quatf {
        simd_quatf(angle: Float(pitch * .pi / 180), axis: [1, 0, 0]) * simd_quatf(angle: Float(roll * .pi / 180), axis: [0, 1, 0])
    }

    /// Where a point on the display (0…1 from its top-left) lands, relative to the display's center at rest, in the
    /// output's pixels (y up), for a display `pixelHeight` tall at rest.
    func project(_ unit: CGPoint, pitch: Double, roll: Double, pixelHeight: Double) -> CGPoint {
        let h = Double(screenSize.height)
        let local = SIMD3<Float>(Float((unit.x - 0.5) * screenSize.width), Float((0.5 - unit.y) * screenSize.height), 0)
        let p = Phone3D.orientation(pitch: pitch, roll: roll).act(local)
        let d = Phone3D.distance * h
        let k = pixelHeight / h * d / (d - Double(p.z))
        return CGPoint(x: Double(p.x) * k, y: Double(p.y) * k)
    }

    /// The phone with `screen` on its display, turned by the pose, as an image the size of the display at rest
    /// (`pixelSize`) grown by `margin`, centered on the display's center; premultiplied, transparent around it.
    func render(screen: CIImage, context: CIContext, pitch: Double, roll: Double, pixelSize: CGSize) -> CIImage? {
        // Supersampled 2× and scaled down by Lanczos.
        let outWidth = (pixelSize.width * Phone3D.margin.width).rounded(), outHeight = (pixelSize.height * Phone3D.margin.height).rounded()
        let width = Int(outWidth * Phone3D.supersampling), height = Int(outHeight * Phone3D.supersampling)
        guard width > 0, height > 0 else { return nil }
        let screenTexture = self.screenTexture(for: screen, context: context)
        screenMaterial.diffuse.contents = screenTexture

        let h = Double(screenSize.height)
        let d = Phone3D.distance * h
        let pixelsPerUnit = pixelSize.height * Phone3D.supersampling / h
        // An explicit transaction: a command-line tool has no run loop to commit SceneKit's implicit ones, and
        // the renderer draws the presentation tree (the pose stayed at rest).
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0
        let camera = cameraNode.camera!
        camera.projectionDirection = .vertical
        camera.fieldOfView = CGFloat(2 * atan(Double(height) / 2 / pixelsPerUnit / d) * 180 / .pi)
        camera.zNear = d * 0.6
        camera.zFar = d * 1.6
        cameraNode.simdPosition = [0, 0, Float(d)]
        tilt.simdOrientation = Phone3D.orientation(pitch: pitch, roll: roll)
        SCNTransaction.commit()
        SCNTransaction.flush()

        // SceneKit draws nothing into a pass it's handed until it has rendered the scene once its own way (the
        // USDZ's materials and the environment are set up then): one small snapshot first.
        if !isWarm {
            _ = renderer.snapshot(atTime: 0, with: CGSize(width: 64, height: 64), antialiasingMode: .multisampling4X)
            isWarm = true
        }
        let targets = self.targets(width: width, height: height)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targets.color
        pass.colorAttachments[0].resolveTexture = targets.resolve
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .multisampleResolve
        pass.depthAttachment.texture = targets.depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        let buffer = queue.makeCommandBuffer()!
        renderer.render(withViewport: CGRect(x: 0, y: 0, width: width, height: height), commandBuffer: buffer, passDescriptor: pass)
        buffer.commit()
        buffer.waitUntilCompleted()
        guard let image = CIImage(mtlTexture: targets.resolve, options: [.colorSpace: linearSRGB]) else { return nil }
        // Metal's rows run top-down, Core Image's bottom-up.
        let upright = image.transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(height)))
        let result = upright.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: 1 / Phone3D.supersampling,
                                                                                     kCIInputAspectRatioKey: 1.0])
        return result
    }

    private func screenTexture(for screen: CIImage, context: CIContext) -> MTLTexture {
        let w = Int(screen.extent.width), h = Int(screen.extent.height)
        if screenTexture == nil || screenTexture!.width != w || screenTexture!.height != h {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: true)
            descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
            descriptor.storageMode = .private
            screenTexture = device.makeTexture(descriptor: descriptor)
        }
        let texture = screenTexture!
        let buffer = queue.makeCommandBuffer()!
        // Top row first, as Metal stores it.
        let flipped = screen.transformed(by: CGAffineTransform(translationX: -screen.extent.minX, y: -screen.extent.minY))
            .transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(h)))
        context.render(flipped, to: texture, commandBuffer: buffer, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: linearSRGB)
        let blit = buffer.makeBlitCommandEncoder()!
        blit.generateMipmaps(for: texture)
        blit.endEncoding()
        buffer.commit()
        return texture
    }

    private func targets(width: Int, height: Int) -> (color: MTLTexture, resolve: MTLTexture, depth: MTLTexture) {
        if targetRing.first.map({ $0.width != width || $0.height != height }) == true { targetRing = []; samplesTarget = nil }
        func make(_ format: MTLPixelFormat, samples: Int, usage: MTLTextureUsage) -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
            d.textureType = samples > 1 ? .type2DMultisample : .type2D
            d.sampleCount = samples
            d.usage = usage
            d.storageMode = .private
            return device.makeTexture(descriptor: d)!
        }
        // 4× multisampled on top of the 2× supersampling: the edges of a turned phone stepped with the latter alone.
        let shared = samplesTarget ?? (color: make(.rgba16Float, samples: Phone3D.samples, usage: .renderTarget),
                                       depth: make(.depth32Float, samples: Phone3D.samples, usage: .renderTarget))
        samplesTarget = shared
        ringIndex = (ringIndex + 1) % 5
        if ringIndex >= targetRing.count {
            targetRing.append(make(.rgba16Float, samples: 1, usage: [.renderTarget, .shaderRead]))
            ringIndex = targetRing.count - 1
        }
        return (shared.color, targetRing[ringIndex], shared.depth)
    }

    /// An equirectangular studio for the metal and glass to reflect: dim surroundings, brighter above, a large soft
    /// key above front-left, a fill front-right, a rim light behind and a faint floor bounce.
    private static func studio() -> CGImage {
        let w = 1024, h = 512
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        func box(_ u: Double, _ v: Double, _ cu: Double, _ cv: Double, _ su: Double, _ sv: Double) -> Double {
            var du = abs(u - cu); du = min(du, 1 - du)
            let dx = max(0, du / su - 1), dy = max(0, abs(v - cv) / sv - 1)
            return exp(-(dx * dx + dy * dy) * 40)
        }
        for y in 0..<h { for x in 0..<w {
            let u = Double(x) / Double(w), v = Double(y) / Double(h)
            var l = 0.10 + 0.10 * (1 - v)
            l += 0.95 * box(u, v, 0.40, 0.30, 0.07, 0.10)
            l += 0.70 * box(u, v, 0.62, 0.35, 0.05, 0.12)
            l += 0.55 * box(u, v, 0.95, 0.40, 0.06, 0.25)
            l += 0.25 * box(u, v, 0.5, 0.75, 0.3, 0.05)
            let c = UInt8(min(255, l * 255))
            let i = (y * w + x) * 4
            pixels[i] = c; pixels[i + 1] = c; pixels[i + 2] = c
        } }
        let provider = CGDataProvider(data: Data(pixels) as CFData)!
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
    }
}

private extension simd_float4x4 {
    init(translation t: SIMD3<Float>) {
        self = matrix_identity_float4x4
        columns.3 = SIMD4(t, 1)
    }
}
