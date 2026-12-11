// Compiles a 3D variant's SceneKit programs offscreen before its sheet mounts. SceneKit keeps compiled programs for
// the process, so the sheet's load beat no longer pays the first compile (seconds on a cold launch) behind the user.

#if canImport(UIKit) && canImport(SceneKit)
import Metal
import SceneKit
import UIKit

@MainActor
enum ScenePrewarm {
    /// Scenes (by source fingerprint) already warmed in this process.
    private static var warmed: Set<Data> = []
    private static var running: [Data: SceneKitRenderer] = [:]

    /// Warms every scene in `root` that can play on this device now. Only a variant that draws a scene reaches here:
    /// a 2D variant, or one the preflight already swapped for its default, has no scene and warms nothing.
    static func start(_ root: SDUIElement) {
        for model in SceneGate.playable(in: root, plays: { ScenePreflight.device(model: $0) == nil }) {
            warm(model)
        }
    }

    /// Builds the scene with placeholder card faces, prepares it and draws it twice offscreen, off main.
    /// `completion` gets true once warmed (at once when already warm), false when it did not run or was cancelled.
    static func warm(_ model: SceneModel, resolve: @escaping (String) -> URL? = SDUIScene.textureURL,
                     completion: (@MainActor (Bool) -> Void)? = nil) {
        let key = model.fingerprint
        if warmed.contains(key) { completion?(true); return }
        guard running[key] == nil, let device = MTLCreateSystemDefaultDevice() else { completion?(false); return }
        SceneMemoryWarning.observe()
        let began = Date()
        // As many cards as the sheet can deal, or one when that many would be over the node budget: every card
        // shares the same programs.
        let full = max(1, model.offerLimit)
        let count = ScenePreflight.failure(model: model, offerCount: full) == "budget" ? 1 : full
        let blank = SceneOfferArt(advertiserName: "", perk: "", logoURL: nil, dominantHex: nil)
        let renderer = SceneKitRenderer(core: SceneCore(model: model, offerCount: count), offers: Array(repeating: blank, count: count))
        renderer.drawsFaces = false
        renderer.resolveTextureURL = resolve
        running[key] = renderer
        // On main once nothing draws the scene; a cancelled warm is torn down here too, never under a running draw.
        func finish(_ ok: Bool) {
            renderer.teardown()
            guard running[key] === renderer else { completion?(false); return }
            running[key] = nil
            if ok { warmed.insert(key) }
            Logger.debug(.presentation, "[SCENE] prewarm \(model.id) \(ok ? "done" : "skipped") in \(Int(Date().timeIntervalSince(began) * 1000)) ms")
            completion?(ok)
        }
        renderer.prepareTextures {
            guard running[key] === renderer, renderer.meshFailure == nil else { finish(false); return }
            // In front of the camera, as the load beat inserts it, so the offscreen draws reach every program.
            renderer.cameraNode.addChildNode(SceneWarmUp.build(for: renderer))
            // The load beat's lit environment probe, so its program compiles here too.
            if let probe = SceneWarmUp.environmentProbe(for: renderer) { renderer.cameraNode.addChildNode(probe) }
            let offscreen = SCNRenderer(device: device, options: nil)
            offscreen.scene = renderer.scene
            offscreen.pointOfView = renderer.cameraNode
            let box = OffscreenBox(renderer: offscreen, device: device, target: targetFormats)
            offscreen.prepare([renderer.scene]) { _ in
                // Nothing else touches this private scene, so its draws run off main.
                DispatchQueue.global(qos: .utility).async {
                    box.drawFrames()
                    MainDelivery.run { finish(true) }
                }
            }
        }
    }

    /// Drops a warm in flight (a memory warning). Its renderer is torn down as soon as no draw is using it.
    static func cancelAll() {
        running = [:]
    }

    /// Tests only: forget what was warmed.
    static func reset() {
        cancelAll()
        warmed = []
    }

    static var isWarming: Bool { !running.isEmpty }

    /// The formats a scene host's view draws in: a pipeline is compiled per target format, so the offscreen draws
    /// use the same ones. Read once from a view built as the host builds its own.
    private static let targetFormats: OffscreenBox.Target = {
        let view = SCNView(frame: .zero, options: [SCNView.Option.preferredRenderingAPI.rawValue: SCNRenderingAPI.metal.rawValue])
        return OffscreenBox.Target(color: view.colorPixelFormat, depth: view.depthPixelFormat, stencil: view.stencilPixelFormat)
    }()
}

/// The one memory-warning response for 3D scenes, in order: stop any prewarm still running (so it adds no art), drop
/// the finished decoded art (a load a mounted sheet awaits keeps running, or that sheet draws placeholders), then
/// empty the mesh cache. Registered the first time scene art is cached or a prewarm starts.
enum SceneMemoryWarning {
    private static let observer: NSObjectProtocol = NotificationCenter.default.addObserver(
        forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil
    ) { _ in respond() }

    /// Idempotent and thread-safe: the observer is a lazily built static.
    static func observe() {
        _ = observer
    }

    static func respond() {
        MainDelivery.run { ScenePrewarm.cancelAll() }
        SceneAssetCache.shared.trim(to: 0)
        Task { await SceneMeshCache.shared.removeAll() }
    }
}

/// The offscreen renderer, handed to a background queue: only that queue draws with it.
private final class OffscreenBox: @unchecked Sendable {
    struct Target {
        var color: MTLPixelFormat
        var depth: MTLPixelFormat
        var stencil: MTLPixelFormat
    }

    let renderer: SCNRenderer
    let device: MTLDevice
    let target: Target
    /// The host's 2x multisampling (`SceneHostView`), so the draws compile the pipelines the sheet will use.
    static let sampleCount = 2

    init(renderer: SCNRenderer, device: MTLDevice, target: Target) {
        self.renderer = renderer
        self.device = device
        self.target = target
    }

    /// Two frames into small targets in the view's formats; a target it can't build falls back to a snapshot.
    func drawFrames() {
        guard let queue = device.makeCommandQueue(), let pass = makePass() else {
            for frame in 0..<2 {
                _ = renderer.snapshot(atTime: Double(frame) / 60, with: CGSize(width: 64, height: 128), antialiasingMode: .multisampling2X)
            }
            return
        }
        for frame in 0..<2 {
            guard let buffer = queue.makeCommandBuffer() else { return }
            renderer.render(atTime: Double(frame) / 60, viewport: CGRect(x: 0, y: 0, width: 64, height: 128),
                            commandBuffer: buffer, passDescriptor: pass)
            buffer.commit()
            buffer.waitUntilCompleted()
        }
    }

    private func texture(_ format: MTLPixelFormat, samples: Int) -> MTLTexture? {
        // Private storage only: memoryless is refused on the simulator and older GPUs, and Metal aborts on a refused
        // descriptor rather than returning nil.
        guard format != .invalid, samples == 1 || device.supportsTextureSampleCount(samples) else { return nil }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: 64, height: 128, mipmapped: false)
        d.usage = [.renderTarget]
        d.storageMode = .private
        if samples > 1 {
            d.textureType = .type2DMultisample
            d.sampleCount = samples
        }
        return device.makeTexture(descriptor: d)
    }

    private func makePass() -> MTLRenderPassDescriptor? {
        let samples = Self.sampleCount
        guard let color = texture(target.color, samples: samples), let resolve = texture(target.color, samples: 1) else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = color
        pass.colorAttachments[0].resolveTexture = resolve
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .multisampleResolve
        // A pass that doesn't mirror the view's attachments would not match its pipelines: one we can't mirror (a
        // separate stencil, a depth target that won't build) takes the snapshot instead.
        guard target.stencil == .invalid || target.stencil == target.depth else { return nil }
        if target.depth != .invalid {
            guard let depth = texture(target.depth, samples: samples) else { return nil }
            pass.depthAttachment.texture = depth
            pass.depthAttachment.loadAction = .clear
            pass.depthAttachment.storeAction = .dontCare
            if target.stencil == target.depth {
                pass.stencilAttachment.texture = depth
                pass.stencilAttachment.loadAction = .clear
                pass.stencilAttachment.storeAction = .dontCare
            }
        }
        return pass
    }
}
#endif
