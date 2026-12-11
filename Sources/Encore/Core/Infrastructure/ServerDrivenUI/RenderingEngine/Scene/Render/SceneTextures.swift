// Texture plumbing (scene-v1 §25): the per-host cache, colours, tints, linear maps and the environment cube.
// Every image comes from the scene's assets; nothing is drawn here except a tint applied to an asset.

#if canImport(UIKit)
import UIKit
import MetalKit
import Metal
import CoreImage

/// The offer data a card shows, resolved from the existing SDUI bindings (§7).
struct SceneOfferArt: Sendable {
    var advertiserName: String
    var perk: String
    var logoURL: String?
    var dominantHex: String?
}

/// Base-colour images as Metal textures, built off the main thread during the load beat. SceneKit turns a `UIImage`
/// into a texture on the main thread the first time a material shows it (8-35 ms for a card face swap); a ready
/// `MTLTexture` is bound as is. A missing one leaves the `UIImage`, so nothing ever draws blank.
final class SceneGPUTextures: @unchecked Sendable {
    private let lock = NSLock()
    /// Keyed by image identity, holding the image so the identity can't be reused while the entry lives.
    private var textures: [ObjectIdentifier: (image: UIImage, texture: MTLTexture)] = [:]
    private let loader: MTKTextureLoader?

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        loader = device.map(MTKTextureLoader.init)
    }

    /// What a material's diffuse shows for `image`: its Metal texture once built, else the image.
    func contents(for image: UIImage) -> Any {
        lock.lock(); defer { lock.unlock() }
        return textures[ObjectIdentifier(image)]?.texture ?? image
    }

    /// Builds a mipmapped sRGB texture for each image off main, then calls `completion` on main. `bleeding` names the
    /// images still to bleed (`bled`); nil bleeds every one. Url art arrives bled from its decode, so only faces drawn
    /// in the load beat pay for it here.
    func prepare(_ images: [UIImage], bleeding: Set<ObjectIdentifier>? = nil, completion: @escaping @MainActor () -> Void) {
        guard let loader, !images.isEmpty else { return MainDelivery.run(completion) }
        let options: [MTKTextureLoader.Option: Any] = [
            .SRGB: true, .generateMipmaps: true, .allocateMipmaps: true,
            .textureUsage: NSNumber(value: MTLTextureUsage([.shaderRead, .pixelFormatView]).rawValue),
            .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue),
        ]
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            for image in images {
                // A SwiftUI-drawn face can be wide-colour (16-bit float), which the loader refuses: redrawn as 8-bit sRGB.
                guard let source = image.cgImage,
                      let cg = bleeding.map({ $0.contains(ObjectIdentifier(image)) }) ?? true ? Self.bled(source) ?? Self.srgb8(source) : source,
                      let texture = (try? loader.newTexture(cgImage: cg, options: options))
                        ?? Self.srgb8(cg).flatMap({ try? loader.newTexture(cgImage: $0, options: options) }) else {
                    #if DEBUG
                    Logger.warn(.presentation, "[SCENE] no GPU texture for \(image.cgImage.map { "\($0.bitsPerComponent)bpc \($0.colorSpace?.name as String? ?? "?")" } ?? "no CGImage")")
                    #endif
                    continue
                }
                lock.lock()
                textures[ObjectIdentifier(image)] = (image, Self.decodedAsSRGB(texture))
                lock.unlock()
            }
            DispatchQueue.main.async { MainDelivery.run(completion) }
        }
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        textures.removeAll()
    }

    /// Whether the GPU decodes `format` from sRGB when a shader samples it.
    static func isSRGB(_ format: MTLPixelFormat) -> Bool {
        [.rgba8Unorm_srgb, .bgra8Unorm_srgb, .bgr10_xr_srgb, .bgra10_xr_srgb, .r8Unorm_srgb, .rg8Unorm_srgb].contains(format)
    }

    /// `texture` as an sRGB texture. These are base-colour images, sRGB-encoded whatever the loader picks, and the
    /// loader can hand back a plain `rgba8Unorm` despite `.SRGB`; SceneKit then reads the bytes as linear and encodes
    /// them again on output, so a face drew lifted and greyed. A view reinterprets the same bytes; nothing is copied.
    static func decodedAsSRGB(_ texture: MTLTexture) -> MTLTexture {
        let format: MTLPixelFormat
        switch texture.pixelFormat {
        case .rgba8Unorm: format = .rgba8Unorm_srgb
        case .bgra8Unorm: format = .bgra8Unorm_srgb
        default: return texture
        }
        return texture.makeTextureView(pixelFormat: format) ?? texture
    }

    /// `image` as straight-alpha sRGB bytes whose clear texels carry their nearest visible neighbour's colour, or
    /// `image` itself when it is opaque. The loader stores straight alpha and SceneKit applies it in the shader, so the
    /// GPU filters and mipmaps colour unweighted by alpha: a clear texel's black bled into every soft edge (a
    /// half-alpha blue edge drew 129 where SceneKit's own upload drew 182). Bleeding colour into the clear texels
    /// (alpha stays 0) makes that filtering exact at the edge.
    static func bled(_ image: CGImage) -> CGImage? {
        switch image.alphaInfo {
        case .none, .noneSkipLast, .noneSkipFirst: return image
        default: break
        }
        let w = image.width, h = image.height
        guard w > 0, h > 0, w * h <= SceneTextures.maxPixels, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        if !hasClearTexel(image) { return image }
        let count = w * h
        let data = NSMutableData(length: count * 4)
        guard let data, let ctx = CGContext(data: data.mutableBytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = data.mutableBytes.assumingMemoryBound(to: UInt8.self)
        // Unpremultiply, then flood colour outward from the visible texels, breadth first (each clear texel takes the
        // colour of the first visible neighbour to reach it). O(pixels), raw buffers: this runs inside the load beat.
        let queue = UnsafeMutablePointer<Int32>.allocate(capacity: count)
        let filled = UnsafeMutablePointer<Bool>.allocate(capacity: count)
        defer { queue.deallocate(); filled.deallocate() }
        filled.initialize(repeating: false, count: count)
        var tail = 0
        for i in 0..<count {
            let a = Int(px[i &* 4 &+ 3])
            guard a > 0 else { continue }
            filled[i] = true
            queue[tail] = Int32(i); tail += 1
            if a < 255 {
                for c in 0..<3 { px[i &* 4 &+ c] = UInt8(min(255, (Int(px[i &* 4 &+ c]) &* 255 &+ a / 2) / a)) }
            }
        }
        if tail > 0, tail < count {
            var head = 0
            @inline(__always) func reach(_ n: Int, from i: Int) {
                guard !filled[n] else { return }
                filled[n] = true
                px[n &* 4] = px[i &* 4]; px[n &* 4 &+ 1] = px[i &* 4 &+ 1]; px[n &* 4 &+ 2] = px[i &* 4 &+ 2]
                queue[tail] = Int32(n); tail += 1
            }
            while head < tail {
                let i = Int(queue[head]); head += 1
                let x = i % w
                if x > 0 { reach(i - 1, from: i) }
                if x < w - 1 { reach(i + 1, from: i) }
                if i >= w { reach(i - w, from: i) }
                if i + w < count { reach(i + w, from: i) }
            }
        }
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// False only when an 8-bit RGBA image's own bytes show no fully clear texel, so there is nothing to bleed and no
    /// redraw is needed (most art with an alpha channel is opaque). Any other layout answers true.
    static func hasClearTexel(_ image: CGImage) -> Bool {
        let alphaAt: Int
        switch image.alphaInfo {
        case .last, .premultipliedLast: alphaAt = 3
        case .first, .premultipliedFirst: alphaAt = 0
        default: return true
        }
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32, let data = image.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return true }
        let row = image.bytesPerRow, w = image.width
        guard CFDataGetLength(data) >= row * image.height else { return true }
        for y in 0..<image.height {
            let base = y &* row &+ alphaAt
            for x in 0..<w where bytes[base &+ x &* 4] == 0 { return true }
        }
        return false
    }

    /// `image` redrawn into an 8-bit premultiplied sRGB bitmap.
    static func srgb8(_ image: CGImage) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }
}

/// A per-host texture cache (P1-4): keyed on everything that changes the pixels, least recently used
/// first out under a byte cap, and dropped with the host, so one scene's art never shows in another.
@MainActor
final class SceneTextureCache {
    private var images: [String: (image: UIImage, bytes: Int)] = [:]
    private var order: [String] = []
    private var bytes = 0
    let capBytes: Int

    init(capBytes: Int) {
        self.capBytes = max(capBytes, 4 << 20)
    }

    func get(_ key: String) -> UIImage? {
        guard let hit = images[key] else { return nil }
        if let i = order.firstIndex(of: key) { order.remove(at: i) }
        order.append(key)
        return hit.image
    }

    func put(_ image: UIImage, key: String) {
        let cost = Int(image.size.width * image.scale * image.size.height * image.scale) * 4
        if let old = images.removeValue(forKey: key) {
            bytes -= old.bytes
            order.removeAll { $0 == key }
        }
        images[key] = (image, cost)
        order.append(key)
        bytes += cost
        while bytes > capBytes, order.count > 1, let oldest = order.first {
            order.removeFirst()
            bytes -= images.removeValue(forKey: oldest)?.bytes ?? 0
        }
    }

    var totalBytes: Int { bytes }

    func removeAll() {
        images = [:]
        order = []
        bytes = 0
    }
}

/// A decoded url asset: an image, or the environment cube.
struct SceneDecodedAsset: @unchecked Sendable {
    var image: UIImage?
    var cube: MTLTexture?
    var bytes: Int
}

/// Url assets are immutable (§25.1), so the scenes of one sheet (the store carousel and the gift rip) fetch and
/// decode each one once, and the next sheet this session reuses them. Held to `byteCap` while a sheet is up and to
/// `idleByteCap` while none is (art `prefetch()` or a trigger decodes ahead of the tap included); emptied of finished
/// art on a memory warning (`SceneMemoryWarning`).
final class SceneAssetCache: @unchecked Sendable {
    static let shared: SceneAssetCache = {
        #if canImport(SceneKit)
        SceneMemoryWarning.observe()
        #endif
        return SceneAssetCache()
    }()
    /// What stays decoded while no sheet is up: one scene's art at its default texture budget.
    static let idleByteCap = 64 << 20
    private let lock = NSLock()
    private var tasks: [String: Task<SceneDecodedAsset?, Never>] = [:]
    /// Decoded bytes of each finished asset, oldest first, held under the current cap: one sheet's scenes fit
    /// (a scene's own `budget.textureMB` defaults to 64), and nothing grows past it however many sheets decode.
    private var finished: [(key: String, bytes: Int)] = []
    /// Sheets that may draw a scene, open now.
    private var openSheets = 0
    let byteCap: Int
    let idleByteCap: Int

    init(byteCap: Int = 128 << 20, idleByteCap: Int = SceneAssetCache.idleByteCap) {
        self.byteCap = byteCap
        // Never more while idle than with a sheet up.
        self.idleByteCap = min(idleByteCap, byteCap)
    }

    /// A sheet that may draw a scene began: art may grow to `byteCap` until it closes.
    func sheetOpened() {
        lock.lock(); defer { lock.unlock() }
        openSheets += 1
    }

    /// That sheet ended: once none is up, finished art trims to `idleByteCap`. An unmatched call changes nothing.
    func sheetClosed() {
        lock.lock()
        openSheets = max(0, openSheets - 1)
        let idle = openSheets == 0
        lock.unlock()
        if idle { trim(to: idleByteCap) }
    }

    /// Decoded bytes held now (finished assets).
    var heldBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return finished.reduce(0) { $0 + $1.bytes }
    }

    /// Assets held or loading now.
    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return tasks.count
    }

    func asset(_ key: String, load: @escaping @Sendable () async -> SceneDecodedAsset?) async -> SceneDecodedAsset? {
        lock.lock()
        if let running = tasks[key] {
            lock.unlock()
            return await running.value
        }
        let task = Task.detached(priority: .userInitiated) { await load() }
        tasks[key] = task
        lock.unlock()
        let value = await task.value
        lock.lock()
        if let value {
            // Oldest out first, never the one just finished; a host already holding an evicted asset keeps it.
            if tasks[key] != nil, !finished.contains(where: { $0.key == key }) { finished.append((key, value.bytes)) }
            var held = finished.reduce(0) { $0 + $1.bytes }
            let cap = openSheets > 0 ? byteCap : idleByteCap
            while held > cap, finished.count > 1, let oldest = finished.first, oldest.key != key {
                finished.removeFirst()
                tasks[oldest.key] = nil
                held -= oldest.bytes
            }
        } else {
            tasks[key] = nil
        }
        lock.unlock()
        return value
    }

    /// Drops finished assets, oldest first, until at most `cap` bytes stay. Loads still running are kept.
    func trim(to cap: Int) {
        lock.lock(); defer { lock.unlock() }
        var held = finished.reduce(0) { $0 + $1.bytes }
        while held > cap, let oldest = finished.first {
            finished.removeFirst()
            tasks[oldest.key] = nil
            held -= oldest.bytes
        }
    }

    /// Drops everything and cancels what is still loading (a download stops: `SceneCappedDownload` honours it).
    func removeAll() {
        lock.lock()
        let running = Array(tasks.values)
        tasks = [:]
        finished = []
        lock.unlock()
        running.forEach { $0.cancel() }
    }
}

enum SceneTextures {
    /// The cache key of a texture for one card: the texture id, the card's rank when the image differs per card
    /// (an element face, or a tint that resolves per card), and the resolved tint.
    static func key(_ id: String, rank: Int? = nil, tint: SceneColor? = nil) -> String {
        "\(id)|\(rank.map(String.init) ?? "-")|\(tint?.hexString ?? "-")"
    }

    static func uiColor(_ c: SceneColor) -> UIColor {
        UIColor(red: CGFloat(c.r), green: CGFloat(c.g), blue: CGFloat(c.b), alpha: CGFloat(c.a))
    }

    static func color(_ json: SceneJSON?) -> UIColor? {
        json?.stringValue.flatMap(SceneColor.hex).map(uiColor)
    }

    /// `FFRRGGBB` (the dominant-colour extractor's ARGB) or `#RRGGBB` as a colour.
    static func colorFromExtractor(_ raw: String) -> SceneColor? {
        if raw.hasPrefix("#") { return SceneColor.hex(raw) }
        guard raw.count == 8 else { return SceneColor.hex("#" + raw) }
        return SceneColor.hex("#" + raw.dropFirst(2))
    }

    /// The most pixels a served image may decode to. The `bytes` cap bounds the compressed file only, and a small
    /// PNG can declare a huge canvas; this is checked from the header, before any decode.
    static let maxPixels = 4096 * 4096
    /// The largest environment cube face, in pixels: the cube decodes to 16 bytes a pixel.
    static let maxCubeFace = 512

    /// The pixel size an image's header declares, read without decoding it.
    static func pixelSize(_ source: CGImageSource) -> (width: Int, height: Int)? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0 else { return nil }
        return (w, h)
    }

    /// True when the header fits `maxPixels`; a header with no size is refused.
    static func fits(_ source: CGImageSource, maxPixels: Int) -> Bool {
        guard let size = pixelSize(source) else { return false }
        let (pixels, overflow) = size.width.multipliedReportingOverflow(by: size.height)
        return !overflow && pixels <= maxPixels
    }

    /// Decodes an image, or nil past `maxPixels`. `linear` keeps the bytes as they are (device RGB), so SceneKit
    /// samples a normal, roughness or occlusion map unconverted (§25.1).
    static func decode(_ data: Data, linear: Bool, maxPixels: Int = maxPixels) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), fits(source, maxPixels: maxPixels),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: true] as CFDictionary) else { return nil }
        guard linear else { return image }
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        // Drawing a device-RGB (untagged) source into a device-RGB context copies its bytes unchanged.
        ctx.draw(image.copy(colorSpace: CGColorSpaceCreateDeviceRGB()) ?? image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// A logo for a card face, downsampled to at most `maxSide` pixels: a served logo can be any size, and its
    /// decoded bitmap is also primed for the 2D layer.
    static func logo(_ data: Data, maxSide: Int = 1024) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), pixelSize(source) != nil else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: maxSide]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }

    /// §25.2: an asset tinted by a colour. `multiply` and `screen` blend per channel; `replaceLuma` maps the
    /// source's luminance onto the tint (its hue and saturation, the source's lightness), keeping alpha.
    static func tint(_ image: CGImage, with color: SceneColor, mode: String) -> UIImage? {
        let w = image.width, h = image.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let tr = color.r, tg = color.g, tb = color.b
        for i in stride(from: 0, to: px.count, by: 4) {
            let a = Double(px[i + 3]) / 255
            guard a > 0 else { continue }
            let r = Double(px[i]) / 255 / a, g = Double(px[i + 1]) / 255 / a, b = Double(px[i + 2]) / 255 / a
            var out: (Double, Double, Double)
            switch mode {
            case "screen": out = (1 - (1 - r) * (1 - tr), 1 - (1 - g) * (1 - tg), 1 - (1 - b) * (1 - tb))
            case "replaceLuma":
                let l = 0.2126 * r + 0.7152 * g + 0.0722 * b
                let tl = max(0.0001, 0.2126 * tr + 0.7152 * tg + 0.0722 * tb)
                out = (min(1, tr * l / tl), min(1, tg * l / tl), min(1, tb * l / tl))
            default: out = (r * tr, g * tg, b * tb)
            }
            px[i] = UInt8(min(255, out.0 * a * 255)); px[i + 1] = UInt8(min(255, out.1 * a * 255)); px[i + 2] = UInt8(min(255, out.2 * a * 255))
        }
        return ctx.makeImage().map { UIImage(cgImage: $0) }
    }

    /// The smallest environment face SceneKit can light with: its prefilter takes a view of 4 mip levels, and Metal
    /// aborts the process (it does not return nil) on a cube with fewer, as a 4 px face has.
    static let minCubeFace = 16

    /// §25.1: the environment, six square cube faces stacked (+x, -x, +y, -y, +z, -z), as a half-float cube
    /// map times `scale` (so a 16-bit asset carries radiance past white). nil without Metal.
    static func environmentCube(_ data: Data, scale: Double, maxFace: Int = maxCubeFace) -> MTLTexture? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let declared = pixelSize(source),
              declared.width >= minCubeFace, declared.width <= maxFace, declared.height == declared.width * 6,
              let device = MTLCreateSystemDefaultDevice(),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let size = image.width
        guard size >= minCubeFace, size <= maxFace, image.height == size * 6 else { return nil }
        var floats = [Float](repeating: 0, count: size * size * 6 * 4)
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
              let ctx = CGContext(data: &floats, width: size, height: size * 6, bitsPerComponent: 32, bytesPerRow: size * 16, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size * 6))
        let desc = MTLTextureDescriptor.textureCubeDescriptor(pixelFormat: .rgba16Float, size: size, mipmapped: false)
        desc.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        var face = [Float16](repeating: 1, count: size * size * 4)
        for f in 0..<6 {
            for i in 0..<(size * size) {
                let src = (f * size * size + i) * 4
                face[i * 4] = Float16(Double(floats[src]) * scale)
                face[i * 4 + 1] = Float16(Double(floats[src + 1]) * scale)
                face[i * 4 + 2] = Float16(Double(floats[src + 2]) * scale)
                face[i * 4 + 3] = 1
            }
            face.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                texture.replace(region: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0, slice: f,
                                withBytes: base, bytesPerRow: size * 8, bytesPerImage: size * size * 8)
            }
        }
        return texture
    }
}
#endif
