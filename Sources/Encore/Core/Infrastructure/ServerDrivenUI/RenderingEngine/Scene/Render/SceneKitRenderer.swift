// The SceneKit renderer for scene-v1: builds real geometry for every node instance, applies the
// core's poses and tints each frame, and draws the effect presets. It never decides timing;
// SceneCore does, so the picture always matches the parity log.

#if canImport(UIKit) && canImport(SceneKit)
import SceneKit
import UIKit
import simd

@MainActor
final class SceneKitRenderer {
    let core: SceneCore
    let scene = SCNScene()
    let cameraRig = SCNNode()
    let cameraNode = SCNNode()
    let haptics = SceneHaptics()
    var offers: [SceneOfferArt]
    /// Receives `emit` payloads, already allowlisted by the core.
    var onEmit: ((SceneJSON) -> Void)?
    var onState: ((String) -> Void)?
    /// Every state the machine entered this play, in order, for `sdk_scene_session`.
    private(set) var enteredStates: [String] = []
    /// A `handOff` fired: its instances, the 2D element they go to, and the flight's duration and ease (§10).
    var onHandOff: ((_ targets: [String], _ elementId: String, _ duration: Double, _ ease: SceneEase) -> Void)?
    var onError: ((String) -> Void)?
    /// Sees every core output first (a harness that mounts the 2D layer).
    var onOutput: ((SceneOutput) -> Void)?
    /// The view's aspect (width / height), for the camera's `fit`.
    var aspect: Double = 390.0 / 844.0

    private(set) var nodes: [String: SCNNode] = [:]
    private var baseOffsets: [String: SCNVector3] = [:]
    private var slotMaterials: [String: [String: SCNMaterial]] = [:]
    private struct AppliedMaterial {
        var tint: SceneColor?
        var texture: String?
        var opacity: Double?
        var emission: SceneColor?
    }

    private var appliedMaterial: [String: AppliedMaterial] = [:]
    /// Per card instance: the back's tile material, built with the card so its program is warmed in `load`.
    var tileMaterials: [String: SCNMaterial] = [:]
    /// Foil wrappers and their seals (§25.4), whose art and maps arrive after build.
    private var foilSlots: [(key: String, rank: Int, spec: SceneMaterial, wrapper: SCNMaterial, seal: SCNMaterial?, crimp: CGFloat)] = []
    /// The offers an `element` texture binds to (§25.5), and their context; set by the host before load.
    var elementOffers: [Offer] = []
    var elementOfferContext: OfferContext = .empty
    /// The variant's hosted fonts and its presentation: `element` faces draw once they settle (amendment 5).
    var assetFonts: SDUIAssetFonts = .empty
    var fontPresentation: String?
    /// How long the load beat waits on fonts, inside its own 3 s: a presentation's before-mount gate usually
    /// settled them already, and then this wait is nothing.
    static let fontDeadline: TimeInterval = 2.5
    /// This host's textures; dropped in `teardown`.
    let textureCache: SceneTextureCache
    let gpuTextures = SceneGPUTextures()
    /// False for an offscreen prewarm: card faces are left as placeholders instead of drawn on main.
    var drawsFaces = true
    /// Each card slab's dimensions, by geometry: the dissolve and the sheen lay planes on its face.
    var cardSizes: [ObjectIdentifier: SceneCardMesh.Size] = [:]

    /// A card node's slab and its size (the node's own geometry, else its first child's).
    func cardSlab(_ node: SCNNode) -> (geometry: SCNGeometry, size: SceneCardMesh.Size)? {
        for geometry in [node.geometry, node.childNodes.first?.geometry].compactMap({ $0 }) {
            if let size = cardSizes[ObjectIdentifier(geometry)] { return (geometry, size) }
        }
        return nil
    }
    /// Maps an offer's logo URL (including `fixture://`) to where its bytes are.
    /// Served logos are http(s) only, never a file on the device; a test harness maps `fixture://` itself.
    var resolveLogoURL: (String) -> URL? = { raw in
        URL(string: raw).flatMap { ["https", "http"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
    }
    /// Maps a `url` texture to where it is fetched from. Served scenes are `https://` only; a test harness maps
    /// `fixture://` to its files (§19.4).
    var resolveTextureURL: (String) -> URL? = { $0.hasPrefix("https://") ? URL(string: $0) : nil }
    private var logos: [Int: UIImage] = [:]
    var effects: [Int: SceneLiveEffect] = [:]
    private var textures: [Int: SceneMapRef] = [:]
    private var tiltMaterials: [SCNMaterial] = []
    var shakeOffset = SIMD3<Float>(0, 0, 0)
    var fovOffset: Double = 0
    var motionBlur: Double = 0.001
    /// One display frame (the host sets it from the screen's rate): motion blur's per-frame implicit animation.
    var frameInterval: Double = 1.0 / 60
    /// Card instances whose back has dissolved: their face now sits on the back's (+z) side.
    var dissolved: Set<String> = []

    static let packLight = 1
    static let cardLight = 2

    /// `mesh` nodes, built without geometry; `prepareTextures` attaches each part's once its file is checked.
    private var meshNodes: [(key: String, def: SceneNodeDef)] = []
    private var meshParts: [String: [String: SceneMeshPartData]] = [:]
    /// Why a mesh file was refused, if one was: the host then draws the 2D default (§3: never a crash, never half a scene).
    private(set) var meshFailure: String?
    private var meshesAttached = false
    /// A `mesh` node still has no geometry: the scene can't start (it would play with pieces missing).
    var meshesPending: Bool { !meshNodes.isEmpty && (!meshesAttached || meshFailure != nil) }
    /// The morph weights last applied, by instance and morph name.
    private var appliedMorphs: [String: Double] = [:]
    /// Deformed instances (§4) and the progress, radius and angle last handed to their shader.
    private var deformed: [String: SceneDeform] = [:]
    private var appliedDeform: [String: [Double]] = [:]
    /// Dissolving materials (§8) by their noise texture, and the progress and offset last applied by slot key.
    private var dissolving: [(material: SCNMaterial, noise: String)] = []
    private var appliedFx: [String: [Double]] = [:]
    /// Slots a `dissolve` or `uvOffset` track names, so the per-frame pass skips every other slot.
    private lazy var fxSlots: Set<String> = Set(core.model.animatedPaths.compactMap { path in
        let parts = path.split(separator: ".").map(String.init)
        return parts.count == 3 && parts[0] == "material" && (parts[2] == "dissolve" || parts[2] == "uvOffset") ? parts[1] : nil
    })

    /// Installs a material's dissolve when this build draws it.
    private func installDissolve(_ spec: SceneMaterial, on m: SCNMaterial) {
        guard let d = spec.dissolve, SceneParser.level2Capabilities.contains("materialFx") else { return }
        SceneDissolveShader.install(d, textured: spec.baseColorTexture != nil, on: m)
        dissolving.append((m, d.noise))
    }

    init(core: SceneCore, offers: [SceneOfferArt]) {
        self.core = core
        self.offers = offers
        textureCache = SceneTextureCache(capBytes: core.model.budget.textureMB << 20)
        core.output = { [weak self] output in
            // The core steps from the main-thread display link; any other caller hops to main instead of trapping.
            guard Thread.isMainThread else {
                DispatchQueue.main.async { [weak self] in self?.handle(output) }
                return
            }
            // swiftlint:disable:next no_assume_isolated
            MainActor.assumeIsolated { self?.handle(output) }
        }
        buildStage()
        for def in core.model.nodes { build(def, parentKey: nil, into: scene.rootNode) }
        update()
    }

    // MARK: - Stage

    private func buildStage() {
        let camera = SCNCamera()
        camera.zNear = 0.05
        camera.zFar = 60
        camera.wantsHDR = true
        camera.bloomIntensity = CGFloat(core.model.camera.bloom)
        camera.bloomThreshold = 0.97
        camera.bloomBlurRadius = 10
        // Never 0: switching motion blur on from zero rebuilds the post chain and stalls that frame.
        camera.motionBlurIntensity = 0.001
        // Vignette and ambient occlusion only when the scene asks (§25.12): each is a full-screen pass (M12).
        camera.wantsExposureAdaptation = false
        if let v = core.model.camera.vignette {
            camera.vignettingIntensity = CGFloat(v[0])
            camera.vignettingPower = CGFloat(v[1])
        }
        if let ao = core.model.camera.ambientOcclusion {
            camera.screenSpaceAmbientOcclusionIntensity = CGFloat(ao[0])
            camera.screenSpaceAmbientOcclusionRadius = CGFloat(ao[1])
            camera.screenSpaceAmbientOcclusionBias = CGFloat(ao[2])
        }
        cameraNode.camera = camera
        cameraRig.addChildNode(cameraNode)
        scene.rootNode.addChildNode(cameraRig)
        scene.background.contents = core.model.environment.clearBackground ? UIColor.clear : UIColor.black

        applyEnvironment()
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 320
        ambient.light?.color = UIColor(white: 0.7, alpha: 1)
        ambient.light?.categoryBitMask = Self.cardLight
        scene.rootNode.addChildNode(ambient)
        SceneFoil.packLights(mask: Self.packLight).forEach(scene.rootNode.addChildNode)
        let cardKey = SCNNode()
        cardKey.light = SCNLight()
        cardKey.light?.type = .omni
        cardKey.light?.intensity = 260
        cardKey.light?.categoryBitMask = Self.cardLight
        cardKey.position = SCNVector3(-3.5, 3.5, 1.0)
        scene.rootNode.addChildNode(cardKey)
    }

    /// The reflection environment (§25.1): the scene's cube texture once `prepareTextures` has decoded it.
    private var environmentCube: MTLTexture?

    func applyEnvironment() {
        defer { addStars() }
        guard let cube = environmentCube else { return }
        scene.lightingEnvironment.contents = cube
        scene.lightingEnvironment.intensity = CGFloat(core.model.environment.intensity)
    }

    /// §23.1: the starfield, once, behind the stage (the reference's: born across a box at z -4, each star
    /// twinkling in and out twice over its life, pre-warmed so the first frame is full).
    private func addStars() {
        guard let spec = core.model.environment.stars, spec.rate > 0, scene.rootNode.childNode(withName: "env.stars", recursively: false) == nil else { return }
        // The star is the scene's `dot` sprite: wait for it, so the field never starts as white squares.
        var image: Any = UIColor.white
        if let id = core.model.sprites["dot"] {
            guard let dot = textureCache.get(SceneTextures.key(id)) else { return }
            image = dot
        }
        let stars = SCNParticleSystem()
        stars.particleImage = image
        stars.birthRate = CGFloat(spec.rate)
        stars.particleLifeSpan = CGFloat(spec.life)
        stars.particleLifeSpanVariation = CGFloat(spec.life / 3)
        stars.particleSize = CGFloat(spec.size)
        stars.particleSizeVariation = CGFloat(spec.size * 0.75)
        stars.emitterShape = SCNBox(width: 12, height: 9, length: 4, chamferRadius: 0)
        stars.birthLocation = .volume
        stars.particleVelocity = 0.02
        stars.particleColor = UIColor(white: 1, alpha: CGFloat(spec.opacity))
        stars.blendMode = .additive
        stars.warmupDuration = CGFloat(spec.life)
        let twinkle = CAKeyframeAnimation()
        twinkle.values = [0, 1, 0.3, 1, 0]
        twinkle.duration = 1
        stars.propertyControllers = [.opacity: SCNParticlePropertyController(animation: twinkle)]
        let node = SCNNode()
        node.name = "env.stars"
        node.position = SCNVector3(0, 0, -4)
        node.addParticleSystem(stars)
        scene.rootNode.addChildNode(node)
    }

    // MARK: - Nodes

    private func build(_ def: SceneNodeDef, parentKey: String?, into parent: SCNNode) {
        let keys = core.instances.filter { $0.def?.id == def.id && $0.parentKey == parentKey }.map(\.key)
        for key in keys {
            let node = SCNNode()
            node.name = key
            let rank = core.instance(key)?.offerIndex ?? 0
            switch def.primitive {
            case "plane":
                let plane = SCNPlane(width: def.number("width", 1), height: def.number("height", 1))
                plane.cornerRadius = def.number("cornerRadius", 0)
                plane.materials = [material(def.materials["material"], key: key, slot: "material", rank: rank)]
                if let d = def.deform, SceneParser.level2Capabilities.contains("deform") {
                    // A grid along the bend axis, so the surface has vertices to bend.
                    if d.axis == 0 { plane.widthSegmentCount = d.segments } else { plane.heightSegmentCount = d.segments }
                    plane.materials.forEach { SceneDeformShader.install(d, extent: d.axis == 0 ? plane.width : plane.height, on: $0) }
                    deformed[key] = d
                }
                node.geometry = plane
                node.categoryBitMask = Self.cardLight
                // §24.2: a faint mirror of the nodes above the plane's surface, faded with distance from it, on
                // a dark floor. A child, so it fades and leaves with the plane.
                let strength = min(max(def.number("reflection", 0), 0), 1)
                if strength > 0 {
                    let floor = SCNFloor()
                    floor.reflectivity = strength
                    floor.reflectionFalloffEnd = max(0.01, def.number("reflectionFalloff", 0.2))
                    floor.reflectionResolutionScaleFactor = 0.25
                    let black = SCNMaterial()
                    black.lightingModel = .constant
                    black.diffuse.contents = UIColor.black
                    // Drawn first and never in the depth buffer: a node that dips below the floor's level stays whole
                    // (match round 3, N11: the dollied pack was cut off at the floor line).
                    black.writesToDepthBuffer = false
                    floor.materials = [black]
                    let mirror = SCNNode(geometry: floor)
                    mirror.name = "\(key)#reflection"
                    // The plane's own frame is turned to face up (a -90° x turn), so the floor turns back.
                    mirror.eulerAngles.x = .pi / 2
                    mirror.position = SCNVector3(0, 0, -0.0005)
                    mirror.renderingOrder = -2
                    node.addChildNode(mirror)
                }
            case "card":
                let back = material(def.materials["back"], key: key, slot: "back", rank: rank)
                let face = material(def.materials["face"], key: key, slot: "face", rank: rank)
                let rim = material(def.materials["rim"], key: key, slot: "rim", rank: rank)
                // A slab rounded as its face art is, so no square rim shows past the corners. The face points to −z at
                // rotation 0 (§3.1); elements are the +z cap (back), the −z cap (face), then the walls (rim).
                let size = SceneCardMesh.size(width: def.number("width", 1), height: def.number("height", 1.4),
                                              thickness: def.number("thickness", 0.014), cornerRadius: def.number("cornerRadius", 0.078))
                let slab = SceneCardMesh.slab(width: size.width, height: size.height, thickness: size.thickness, cornerRadius: size.radius)
                slab.materials = [back, face, rim]
                cardSizes[ObjectIdentifier(slab)] = size
                tileMaterials[key] = Self.tileMaterial(like: back)
                node.geometry = slab
                node.categoryBitMask = Self.cardLight
            case "box":
                let box = SCNBox(width: def.number("width", 1), height: def.number("height", 1), length: def.number("depth", 1),
                                 chamferRadius: def.number("chamfer", 0))
                box.materials = [material(def.materials["body"], key: key, slot: "body", rank: rank)]
                node.geometry = box
                node.categoryBitMask = Self.packLight
            case "pack.pillow":
                buildPillow(def, key: key, node: node, rank: rank)
            case "mesh":
                // Geometry arrives with the file (`attachMeshes`); the material is the node's own, as for any slot.
                _ = material(def.materials["material"], key: key, slot: "material", rank: rank)
                node.categoryBitMask = Self.packLight
                meshNodes.append((key, def))
            case "ring":
                let torus = SCNTorus(ringRadius: def.number("radius", 1), pipeRadius: def.number("pipe", 0.02))
                torus.materials = [material(def.materials["material"], key: key, slot: "material", rank: rank)]
                node.geometry = torus
                node.categoryBitMask = Self.cardLight
            default:
                break
            }
            applyLighting(def, key: key, node: node)
            parent.addChildNode(node)
            nodes[key] = node
            for child in def.children { build(child, parentKey: key, into: node) }
        }
    }

    /// `lightRig`: the rig a node is drawn by, for it and its primitive's own parts (a pack's seal), not its children.
    /// `unlit` draws its materials as they are, outside both rigs.
    private func applyLighting(_ def: SceneNodeDef, key: String, node: SCNNode) {
        guard let rig = def.lighting, SceneParser.level2Capabilities.contains("lightRig") else { return }
        let own = [node] + (SceneParser.primitiveChildren(def.primitive) ?? []).compactMap { nodes["\(key).\($0)"] }
        for n in own {
            switch rig {
            case "pack": n.categoryBitMask = Self.packLight
            case "card": n.categoryBitMask = Self.cardLight
            default:
                n.categoryBitMask = 0
                // The slot materials, not the geometry's: a mesh's geometry arrives with its file, wearing these.
                (n.name.flatMap { slotMaterials[$0]?.values.map { $0 } } ?? n.geometry?.materials ?? []).forEach { $0.lightingModel = .constant }
            }
        }
    }

    private func buildPillow(_ def: SceneNodeDef, key: String, node: SCNNode, rank: Int) {
        let width = def.number("width", 1), height = def.number("height", 1.43)
        let crimp = def.number("crimp", 0.09), thickness = def.number("thickness", 0.12)
        let mesh = ScenePillowMesh.pillow(width: Float(width), height: Float(height), thickness: Float(thickness) * 0.75,
                                          crimp: Float(crimp), columns: 40, rows: 64)
        let geometry = SCNGeometry(
            sources: [SCNGeometrySource(vertices: mesh.positions.map { SCNVector3($0.x, $0.y, $0.z) }),
                      SCNGeometrySource(normals: mesh.normals.map { SCNVector3($0.x, $0.y, $0.z) }),
                      SCNGeometrySource(textureCoordinates: mesh.uvs.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) })],
            elements: [SCNGeometryElement(indices: mesh.indices, primitiveType: .triangles)])
        let materialId = def.materials["material"]
        let spec = materialId.flatMap { core.model.materials[$0] }
        let wrapper: SCNMaterial
        let seal: SCNMaterial
        if let spec, spec.kind == .foil {
            // §25.4: printed foil under a clear film, toothed crimps, a tilt streak, from the scene's maps. Built on
            // what is cached; the rest lands with `refreshTextures`.
            let fraction = SceneFoil.crimpFraction(crimp: crimp, height: height)
            let art = textureImage(spec.baseColorTexture, key: key, rank: rank)
            wrapper = SceneFoil.wrapper(art: art, maps: foilMaps(spec), spec: spec)
            seal = SceneFoil.sealStrip(art: art, maps: foilMaps(spec), spec: spec, fraction: fraction)
            foilSlots.append((key, rank, spec, wrapper, seal, fraction))
            if spec.anisotropy > 0, spec.lightFollowsTilt { tiltMaterials += [wrapper, seal] } else { wrapper.shaderModifiers?[.fragment] = nil }
            installDissolve(spec, on: wrapper)
            installDissolve(spec, on: seal)
        } else {
            wrapper = material(materialId, key: key, slot: "material", rank: rank)
            seal = wrapper
        }
        geometry.materials = [wrapper]
        slotMaterials[key, default: [:]]["material"] = wrapper
        node.geometry = geometry
        node.categoryBitMask = Self.packLight
        node.castsShadow = true

        let sealDepth: CGFloat = 0.008
        let sealGeo = SCNBox(width: width, height: crimp, length: sealDepth, chamferRadius: 0)
        // The strip's print faces the viewer; its other faces are plain foil in `sealEdge` (§25.14, proposed).
        let edge = SCNMaterial()
        edge.lightingModel = .physicallyBased
        edge.diffuse.contents = def.params["sealEdge"].flatMap { SceneTextures.color($0) } ?? UIColor(white: 0.08, alpha: 1)
        edge.metalness.contents = 0.8
        edge.roughness.contents = 0.4
        sealGeo.materials = [seal, edge, edge, edge, edge, edge]
        let sealNode = SCNNode(geometry: sealGeo)
        let sealKey = "\(key).seal"
        sealNode.name = sealKey
        sealNode.categoryBitMask = Self.packLight
        // The seal pivots on its own centre; its pose from the core is relative to this offset.
        let offset = SCNVector3(0, Float(height - crimp) / 2, 0.0055 - Float(sealDepth) / 2)
        sealNode.position = offset
        baseOffsets[sealKey] = offset
        slotMaterials[sealKey, default: [:]]["material"] = seal
        node.addChildNode(sealNode)
        nodes[sealKey] = sealNode
    }

    /// A fresh SCNMaterial for one instance's slot, so a tint on one card never shows on another.
    func material(_ id: String?, key: String, slot: String, rank: Int) -> SCNMaterial {
        let m = SCNMaterial()
        defer { slotMaterials[key, default: [:]][slot] = m }
        guard let id, let spec = core.model.materials[id] else {
            m.lightingModel = .constant
            m.diffuse.contents = UIColor(white: 0.5, alpha: 1)
            return m
        }
        let image = textureImage(spec.baseColorTexture, key: key, rank: rank)
        switch spec.kind {
        case .foil:
            SceneFoil.wrapper(art: image, maps: foilMaps(spec), spec: spec, into: m)
            foilSlots.append((key, rank, spec, m, nil, 0))
            if spec.anisotropy > 0, spec.lightFollowsTilt { tiltMaterials.append(m) } else { m.shaderModifiers?[.fragment] = nil }
            installDissolve(spec, on: m)
            return m
        case .pbr:
            m.lightingModel = .physicallyBased
            m.diffuse.contents = image ?? spec.baseColorFactor.map(SceneTextures.uiColor) ?? UIColor.white
            applyMaps(spec, to: m, key: key, rank: rank)
            m.metalness.contents = textureImage(spec.metalnessTexture, key: key, rank: rank) ?? spec.metallic
            m.clearCoat.contents = spec.clearcoat
            if let e = spec.emissive { m.emission.contents = SceneTextures.uiColor(e) }
        case .unlit:
            m.lightingModel = .constant
            if let image {
                m.diffuse.contents = image
                if let c = spec.baseColorFactor { m.multiply.contents = SceneTextures.uiColor(c) }
            } else {
                m.diffuse.contents = (spec.baseColorFactor ?? core.tierColor(key)).map(SceneTextures.uiColor) ?? UIColor.white
            }
            switch spec.blend {
            case "add": m.blendMode = .add
            case "screen": m.blendMode = .screen
            case "multiply": m.blendMode = .multiply
            default: m.blendMode = .alpha
            }
            m.transparency = CGFloat(spec.opacity)
            m.writesToDepthBuffer = spec.depthWrite && spec.blend == "normal"
            if let sheen = spec.sheen, sheen.count == 3 {
                m.shaderModifiers = [.fragment: Self.printSheen]
                m.setValue(NSNumber(value: sheen[0]), forKey: "sheenStrength")
                m.setValue(NSNumber(value: sheen[1]), forKey: "sheenWidth")
                m.setValue(NSNumber(value: sheen[2]), forKey: "sheenTurn")
            }
        }
        for p in [m.diffuse, m.emission, m.normal, m.roughness, m.metalness, m.ambientOcclusion] {
            p.mipFilter = spec.mipmaps ? .linear : .none
            p.maxAnisotropy = spec.mipmaps ? 8 : 1
        }
        installDissolve(spec, on: m)
        return m
    }

    /// §25.3: a pbr material's url maps, where supplied; scalars stand in for the rest.
    private func applyMaps(_ spec: SceneMaterial, to m: SCNMaterial, key: String, rank: Int) {
        m.roughness.contents = textureImage(spec.roughnessTexture, key: key, rank: rank) ?? spec.roughness
        m.normal.contents = textureImage(spec.normalTexture, key: key, rank: rank)
        m.ambientOcclusion.contents = textureImage(spec.occlusionTexture, key: key, rank: rank)
        m.clearCoatNormal.contents = textureImage(spec.clearcoatNormalTexture, key: key, rank: rank)
        m.clearCoatRoughness.contents = textureImage(spec.clearcoatRoughnessTexture, key: key, rank: rank) ?? spec.clearcoatRoughness
    }

    private func foilMaps(_ spec: SceneMaterial) -> SceneFoil.Maps {
        SceneFoil.Maps(normal: textureImage(spec.normalTexture, key: "", rank: 0),
                       roughness: textureImage(spec.roughnessTexture, key: "", rank: 0),
                       metalness: textureImage(spec.metalnessTexture, key: "", rank: 0),
                       occlusion: textureImage(spec.occlusionTexture, key: "", rank: 0),
                       clearcoatNormal: textureImage(spec.clearcoatNormalTexture, key: "", rank: 0),
                       clearcoatRoughness: textureImage(spec.clearcoatRoughnessTexture, key: "", rank: 0))
    }

    /// A texture's image for one card, from this host's cache, never drawn here: `prepareTextures` loads and
    /// draws them during the load beat, and until then a slot shows its placeholder (P1-8). `tint` is the slot's
    /// colour, which picks a `select` texture's variant (§25.2).
    /// The cached images a material's diffuse can show: every sRGB texture (a `select` texture's variants are
    /// textures too) and each offer's element face. Not the environment or linear data maps, and not a texture a
    /// material blends (add, screen, multiply): SceneKit composites a blended Metal texture unlike its UIImage (the
    /// gift rip's additive floor glow went near black), and those are static art, never a swap.
    func baseColorImages() -> [UIImage] {
        let blended = Set(core.model.materials.values.filter { $0.blend != "normal" }.compactMap(\.baseColorTexture))
        return core.model.textures.flatMap { id, texture -> [UIImage] in
            guard texture.colorSpace != "linear", core.model.environment.texture != id, !blended.contains(id) else { return [] }
            if texture.element != nil { return offers.indices.compactMap { textureCache.get(SceneTextures.key(id, rank: $0)) } }
            return textureCache.get(SceneTextures.key(id)).map { [$0] } ?? []
        }.filter { $0 !== Self.placeholder }
    }

    /// The offer faces drawn in this load beat: the only base-colour images not already bled at decode.
    func faceImages() -> [UIImage] {
        core.model.textures.filter { $0.value.element != nil }.flatMap { id, _ in
            offers.indices.compactMap { textureCache.get(SceneTextures.key(id, rank: $0)) }
        }
    }

    func textureImage(_ id: String?, key: String, rank: Int, tint: SceneColor? = nil) -> UIImage? {
        guard let id, let texture = core.model.textures[id] else { return nil }
        if texture.element != nil { return textureCache.get(SceneTextures.key(id, rank: rank)) }
        if texture.tintMode == "select" {
            let pick = (tint ?? resolveTint(texture, key: key, rank: rank)).flatMap { texture.variants[$0.hexString] }
            return textureCache.get(SceneTextures.key(pick ?? id))
        }
        guard let base = textureCache.get(SceneTextures.key(id)) else { return nil }
        guard let tint = resolveTint(texture, key: key, rank: rank), base !== Self.placeholder else { return base }
        let k = SceneTextures.key(id, rank: rank, tint: tint)
        if let hit = textureCache.get(k) { return hit }
        guard let cg = base.cgImage, let tinted = SceneTextures.tint(cg, with: tint, mode: texture.tintMode) else { return base }
        textureCache.put(tinted, key: k)
        return tinted
    }

    /// A slot's multiply: a `select` texture keeps its material's own colour (the variant carries the tint); any
    /// other texture takes the tint, else its material's colour.
    func slotMultiply(_ key: String, _ slot: String, texture: String?, tint: SceneColor?) -> UIColor {
        let authored = core.instance(key)?.def?.materials[slot].flatMap { core.model.materials[$0]?.baseColorFactor }
        if isSelectTexture(texture) { return authored.map(SceneTextures.uiColor) ?? .white }
        return (tint ?? authored).map(SceneTextures.uiColor) ?? .white
    }

    /// Shows `texture` (else the slot's authored one) in a slot with `tint`, as a `material` action would. For
    /// stills and tests, which pose a card without playing the flow.
    func showSlot(_ key: String, _ slot: String, tint: SceneColor?, texture: String? = nil) {
        guard let m = slotMaterials[key]?[slot], let inst = core.instance(key) else { return }
        let tid = texture ?? inst.def?.materials[slot].flatMap { core.model.materials[$0]?.baseColorTexture }
        if let image = textureImage(tid, key: key, rank: inst.offerIndex ?? 0, tint: tint) { m.diffuse.contents = image }
        m.multiply.contents = slotMultiply(key, slot, texture: tid, tint: tint)
    }

    /// Whether a slot's texture is a `select` texture, whose colour picks an image instead of multiplying it.
    func isSelectTexture(_ id: String?) -> Bool {
        id.flatMap { core.model.textures[$0] }?.tintMode == "select"
    }

    /// §25.2: a texture's own tint for one card: a colour, `$tier`, or the offer's dominant colour.
    private func resolveTint(_ texture: SceneTexture, key: String, rank: Int) -> SceneColor? {
        switch texture.tint {
        case .string(let s)? where s == "$tier": return core.tierColor(key)
        case .string(let s)?: return SceneColor.hex(s)
        case .object?: return dominantColor(rank)
        default: return nil
        }
    }

    /// The offer's brand colour: the served one, else its logo's dominant colour, as the 2D layer's binding.
    private func dominantColor(_ rank: Int) -> SceneColor? {
        if offers.indices.contains(rank), let hex = offers[rank].dominantHex, let c = SceneColor.hex(hex) { return c }
        return logos[rank].flatMap(DominantColorStore.dominantHex(from:)).flatMap(SceneTextures.colorFromExtractor)
    }

    /// The effect presets' named sprite (§25.7), else plain white.
    func sprite(_ name: String) -> Any {
        core.model.sprites[name].flatMap { textureCache.get(SceneTextures.key($0)) } ?? UIColor.white
    }

    /// §25.11: a soft diagonal band across an unlit print that slides with the surface's turn (view-space normal).
    static let printSheen = """
    #pragma arguments
    float sheenStrength;
    float sheenWidth;
    float sheenTurn;
    #pragma body
    float3 sn = normalize(_surface.normal);
    float2 suv = _surface.diffuseTexcoord;
    float sd = (suv.x + suv.y) * 0.5 - 0.5 + sn.x * sheenTurn;
    _output.color.rgb += sheenStrength * exp(-sd * sd / sheenWidth) * _output.color.a;
    """

    static let placeholder: UIImage = {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4), format: format).image { ctx in
            UIColor(white: 0.5, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }()

    /// Puts every slot's texture (or its swap) in place once the cache is filled, in every material that uses it.
    func refreshTextures() {
        appliedMaterial = appliedMaterial.mapValues { var a = $0; a.texture = nil; a.tint = nil; return a }
        for (key, slots) in slotMaterials {
            guard let inst = core.instance(key), let def = inst.def else { continue }
            let rank = inst.offerIndex ?? 0
            for (slot, m) in slots {
                guard foilSlots.contains(where: { $0.wrapper === m || $0.seal === m }) == false,
                      let mid = def.materials[slot], let spec = core.model.materials[mid] else { continue }
                if spec.kind == .pbr { applyMaps(spec, to: m, key: key, rank: rank) }
                if spec.kind == .pbr, let metal = textureImage(spec.metalnessTexture, key: key, rank: rank) { m.metalness.contents = metal }
                let tid = core.materialTexture(key, slot: slot) ?? spec.baseColorTexture
                guard let image = textureImage(tid, key: key, rank: rank, tint: core.materialColor(key, slot: slot)) else { continue }
                m.diffuse.contents = gpuTextures.contents(for: image)
            }
        }
        for slot in foilSlots {
            let art = textureImage(slot.spec.baseColorTexture, key: slot.key, rank: slot.rank)
            let maps = foilMaps(slot.spec)
            SceneFoil.apply(art: art, maps: maps, spec: slot.spec, to: slot.wrapper)
            if let seal = slot.seal { SceneFoil.applySeal(art: art, maps: maps, spec: slot.spec, fraction: slot.crimp, to: seal) }
        }
        for (m, noise) in dissolving { SceneDissolveShader.setNoise(textureCache.get(SceneTextures.key(noise)), on: m) }
    }

    /// Loads every `url` texture and the environment, then draws every `element` texture once per offer (after
    /// that offer's logo is in), fills the cache and repaints on main. The load beat waits for it (M15, P2-13).
    func prepareTextures(completion: @escaping @MainActor () -> Void) {
        let sorted = core.model.textures.sorted(by: { $0.key < $1.key })
        let urlTextures = sorted.filter { $0.value.url != nil }
        let elements = sorted.filter { $0.value.element != nil }
        let ranks = elements.isEmpty ? [] : Array(offers.indices)
        // Fonts settle beside the art and before any face draws, so a face never bakes the fallback for a font in time.
        let fonts = assetFonts, presentation = fontPresentation
        let fontsSettled: Task<Void, Never>? = fonts.usable.isEmpty && fonts.misses.isEmpty ? nil : Task.detached {
            _ = await SDUIAssetFontLoader.shared.settle(fonts, presentation: presentation, deadline: Self.fontDeadline)
        }
        let meshes = core.model.meshes.sorted(by: { $0.key < $1.key })
        guard !urlTextures.isEmpty || !ranks.isEmpty || fontsSettled != nil || !meshes.isEmpty else { return completion() }
        let counter = SceneCountdown(urlTextures.count + ranks.count + meshes.count + (fontsSettled == nil ? 0 : 1)) { [weak self] in
            guard let self else { return completion() }
            // Every base-colour image a slot or a swap can show, as a Metal texture before the beat ends.
            self.gpuTextures.prepare(self.baseColorImages(), bleeding: Set(self.faceImages().map(ObjectIdentifier.init))) { [weak self] in
                self?.refreshTextures()
                self?.applyEnvironment()
                completion()
            }
        }
        if let fontsSettled {
            Task { @MainActor in
                await fontsSettled.value
                counter.done()
            }
        }
        for (id, texture) in urlTextures { loadURLTexture(id, texture, counter: counter) }
        // Meshes attach once their own files are in: a slow logo must not leave a scene without geometry at the deadline.
        let meshCounter = SceneCountdown(meshes.count) { [weak self] in self?.attachMeshes() }
        for (id, asset) in meshes { loadMesh(id, asset, counters: [meshCounter, counter]) }
        // A face's own static images (a sunburst, a badge) load before any face draws: a face is rasterised once,
        // so an image still loading then would never show on it. One that fails leaves the face without it.
        let faceImages = Self.primeFaceImages(Self.staticImageURLs(in: elements.compactMap(\.value.element)), resolve: resolveTextureURL)
        for rank in ranks {
            let raw = offers[rank].logoURL
            let url = raw.flatMap(resolveLogoURL)
            Task.detached(priority: .userInitiated) {
                var logo: UIImage?
                if let url {
                    let data = url.isFileURL ? try? Data(contentsOf: url) : try? await SDUIImageLoader.load(url).0
                    logo = data.flatMap { SceneTextures.logo($0) }
                }
                await fontsSettled?.value
                await faceImages?.value
                await MainActor.run { [weak self] in
                    guard let self else { return counter.done() }
                    if let logo {
                        self.logos[rank] = logo
                        // The face and the 2D layer's logo for this offer draw from it on their first frame (no flash).
                        for candidate in [url, raw.flatMap(URL.init(string:))].compactMap({ $0 }) { SDUIImageLoader.prime(logo, for: candidate) }
                        if rank < self.elementOffers.count, let shown = self.elementOffers[rank].displayLogoUrl.flatMap(URL.init(string:)) {
                            SDUIImageLoader.prime(logo, for: shown)
                        }
                    }
                    for (id, texture) in elements { self.drawElement(id, texture, rank: rank) }
                    counter.done()
                }
            }
        }
    }

    /// The static `asyncImage.url`s inside `elements` (bindings and `${}` urls are the offer's, primed as logos).
    nonisolated static func staticImageURLs(in elements: [SceneJSON]) -> [String] {
        var urls: [String] = []
        func walk(_ json: SceneJSON) {
            if let object = json.objectValue {
                if let raw = object["asyncImage"]?.objectValue?["url"]?.stringValue, !raw.contains("${"), !urls.contains(raw) {
                    urls.append(raw)
                }
                object.values.forEach(walk)
            } else if let array = json.arrayValue {
                array.forEach(walk)
            }
        }
        elements.forEach(walk)
        return urls
    }

    /// Fetches each url and primes the image loader with it under the url the face will ask for.
    static func primeFaceImages(_ urls: [String], resolve: @escaping (String) -> URL?) -> Task<Void, Never>? {
        let resolved = urls.compactMap(resolve)
        guard !resolved.isEmpty else { return nil }
        return Task.detached(priority: .userInitiated) {
            for url in resolved {
                let data = url.isFileURL ? try? Data(contentsOf: url) : try? await SDUIImageLoader.load(url).0
                guard let image = data.flatMap(UIImage.init(data:)) else { continue }
                await MainActor.run { SDUIImageLoader.prime(image, for: url) }
            }
        }
    }

    /// Draws one `element` texture for the card at `rank` into the cache.
    private func drawElement(_ id: String, _ texture: SceneTexture, rank: Int) {
        guard let element = texture.element, let size = texture.size, size.count == 2 else { return }
        // A prewarm needs only a texture in the slot (the program is the same whatever it shows), never a drawn face.
        guard drawsFaces else { return textureCache.put(Self.placeholder, key: SceneTextures.key(id, rank: rank)) }
        let key = core.instances.first { $0.primitive == "card" && $0.offerIndex == rank }?.key
        var values: [String: String] = [:]
        for (name, value) in texture.values {
            switch value {
            case .string(let s) where s.hasPrefix("$"):
                if let c = core.resolveColor(s, context: key) { values[name] = String(c.hexString.dropFirst().prefix(6)) }
            case .string(let s): values[name] = s.hasPrefix("#") ? String(s.dropFirst()) : s
            case .number(let n): values[name] = String(n)
            case .array(let a) where !a.isEmpty:
                let entry = a[min(rank, a.count - 1)]
                if let s = entry.stringValue { values[name] = s.hasPrefix("#") ? String(s.dropFirst()) : s }
            default: break
            }
        }
        if values["offerDominantColor"] == nil, let c = dominantColor(rank) { values["offerDominantColor"] = String(c.hexString.dropFirst().prefix(6)) }
        let image = SceneElementFace.render(element, size: CGSize(width: size[0], height: size[1]), scale: CGFloat(texture.scale),
                                            offers: elementOffers, rank: rank, values: values, offerContext: elementOfferContext,
                                            fonts: assetFonts)
        textureCache.put(image ?? Self.placeholder, key: SceneTextures.key(id, rank: rank))
    }

    /// Decoded bytes of the url textures accepted so far.
    private var urlTextureBytes = 0

    private func loadURLTexture(_ id: String, _ texture: SceneTexture, counter: SceneCountdown) {
        let url = texture.url.flatMap { resolveTextureURL($0) }
        let limit = texture.bytes ?? 0
        let decodedCap = core.model.budget.textureMB << 20
        let linear = texture.colorSpace == "linear"
        let isEnvironment = core.model.environment.texture == id
        let scale = core.model.environment.scale
        Task.detached(priority: .userInitiated) {
            var asset: SceneDecodedAsset?
            if let url {
                asset = await Self.decodedAsset(url, limit: limit, linear: linear, environmentScale: isEnvironment ? scale : nil)
            }
            // The decoded size counts against the texture budget, not the transfer (N-i1).
            if let a = asset, a.bytes > decodedCap {
                Logger.warn(.presentation, "[SCENE] texture \(url?.lastPathComponent ?? "") does not decode within the texture budget")
                asset = nil
            }
            let image = asset?.image, cube = asset?.cube, decodedBytes = asset?.bytes ?? 0
            await MainActor.run { [weak self] in
                guard let self else { return counter.done() }
                // All url textures together stay within `budget.textureMB`, not only each one (round 6, N-i1).
                let accepted = (image != nil || cube != nil) && self.urlTextureBytes + decodedBytes <= decodedCap
                if accepted {
                    self.urlTextureBytes += decodedBytes
                } else {
                    Logger.warn(.presentation, "[SCENE] texture \(texture.url ?? "") failed to load or is over the scene's texture budget")
                }
                if isEnvironment {
                    self.environmentCube = accepted ? cube : nil
                } else {
                    // A failed fetch caches the placeholder, so a slot or a swap to it settles instead of retrying (P1-2).
                    self.textureCache.put(accepted ? image ?? Self.placeholder : Self.placeholder, key: SceneTextures.key(id))
                }
                counter.done()
            }
        }
    }

    /// Fetches and checks one `.emesh` off main (its declared bytes cap the download).
    private func loadMesh(_ id: String, _ asset: SceneMeshAsset, counters: [SceneCountdown]) {
        let url = resolveTextureURL(asset.url)
        Task.detached(priority: .userInitiated) {
            let result = await SceneMeshCache.shared.parts(url, asset: asset)
            await MainActor.run { [weak self] in
                switch result {
                case .success(let parts): self?.meshParts[id] = parts
                case .failure(let refusal):
                    Logger.warn(.presentation, "[SCENE] mesh \(id) refused: \(refusal.reason)")
                    if self?.meshFailure == nil { self?.meshFailure = "mesh \(id): \(refusal.reason)" }
                }
                counters.forEach { $0.done() }
            }
        }
    }

    /// Starts every mesh file of `model` loading with its textures, as soon as the scene is known.
    nonisolated static func prefetchMeshes(_ model: SceneModel, resolve: @escaping @Sendable (String) -> URL?) {
        for asset in model.meshes.values {
            let url = resolve(asset.url)
            Task.detached(priority: .userInitiated) { _ = await SceneMeshCache.shared.parts(url, asset: asset) }
        }
    }

    /// Gives every `mesh` node its part's geometry, morph targets and skin, before SceneKit prepares the scene.
    private func attachMeshes() {
        guard meshFailure == nil, !meshesAttached else { return }
        defer { meshesAttached = meshFailure == nil }
        // One geometry per part, shared (as copies, each with its node's material) by every instance that draws it.
        var built: [String: SCNGeometry] = [:]
        for (key, def) in meshNodes {
            guard let node = nodes[key], let mesh = def.params["mesh"]?.stringValue, let partName = def.params["part"]?.stringValue,
                  let part = meshParts[mesh]?[partName],
                  let geometry = (built["\(mesh)|\(partName)"] ?? SceneMeshGeometry.geometry(part)).flatMap({ g -> SCNGeometry? in
                      built["\(mesh)|\(partName)"] = g
                      return g.copy() as? SCNGeometry
                  }) else {
                meshFailure = meshFailure ?? "mesh node \(key)"
                continue
            }
            if let m = slotMaterials[key]?["material"] { geometry.materials = [m] }
            if let d = def.deform, SceneParser.level2Capabilities.contains("deform") {
                geometry.materials.forEach { SceneDeformShader.install(d, extent: SceneMeshGeometry.extent(part, axis: d.axis), on: $0) }
                deformed[key] = d
            }
            node.geometry = geometry
            node.morpher = SceneMeshGeometry.morpher(part)
            if !def.skinBones.isEmpty, SceneParser.level2Capabilities.contains("skin") {
                // A skinned mesh is never under instances (the parser's rule), so its bones resolve once.
                let bones = def.skinBones.compactMap { core.resolve($0).first.flatMap { nodes[$0] } }
                node.skinner = SceneMeshGeometry.skinner(part, geometry: geometry, bones: bones, meshNode: node)
            }
        }
    }

    /// One url asset, fetched and decoded once and kept in `SceneAssetCache`: shared by a sheet's scenes and by `prefetch`,
    /// and reused by the next sheet this session.
    nonisolated static func decodedAsset(_ url: URL, limit: Int, linear: Bool, environmentScale: Double?) async -> SceneDecodedAsset? {
        let key = "\(url.absoluteString)|\(limit)|\(linear)|\(environmentScale.map { "cube\($0)" } ?? "image")"
        return await SceneAssetCache.shared.asset(key) {
            guard let data = await Self.fetch(url, limit: limit) else { return nil }
            if let scale = environmentScale {
                let cube = SceneTextures.environmentCube(data, scale: scale)
                return cube.map { SceneDecodedAsset(cube: $0, bytes: $0.width * $0.width * 6 * 8) }
            }
            guard let cg = SceneTextures.decode(data, linear: linear) else { return nil }
            // Colour art is bled here, once per decode and before the load beat, so its GPU upload pays nothing for it.
            // A bled bitmap is already decoded; display preparation would premultiply its clear texels back to black.
            if !linear, let bled = SceneGPUTextures.bled(cg), bled !== cg {
                return SceneDecodedAsset(image: UIImage(cgImage: bled), bytes: cg.width * cg.height * 4)
            }
            let decoded = UIImage(cgImage: cg)
            // Decoded here, off main; before iOS 15 the first draw decodes it (scenes play only from iOS 17).
            let ready: UIImage
            if #available(iOS 15.0, *) { ready = decoded.preparingForDisplay() ?? decoded } else { ready = decoded }
            return SceneDecodedAsset(image: ready, bytes: cg.width * cg.height * 4)
        }
    }

    /// Starts every url asset of `model` decoding as soon as the scene is known (when its variant is decoded),
    /// so a scene on the sheet's first screen has its art by the time it mounts (match round 4, N9).
    nonisolated static func prefetch(_ model: SceneModel, resolve: @escaping @Sendable (String) -> URL?) {
        #if DEBUG
        prefetchObserver?(model.id)
        #endif
        for (id, texture) in model.textures {
            guard let raw = texture.url, let url = resolve(raw) else { continue }
            let isEnvironment = model.environment.texture == id
            let limit = texture.bytes ?? 0, linear = texture.colorSpace == "linear", scale = model.environment.scale
            Task.detached(priority: .userInitiated) {
                _ = await decodedAsset(url, limit: limit, linear: linear, environmentScale: isEnvironment ? scale : nil)
            }
        }
    }

    #if DEBUG
    /// Tests only: sees each scene whose art starts loading.
    nonisolated(unsafe) static var prefetchObserver: ((String) -> Void)?
    #endif

    /// Fetches at most `limit` bytes: a body that runs past the declared size is cancelled mid-transfer.
    /// The body arrives in the network's own chunks (round 6 P2-5). Accepted bodies go to the scene's own disk cache
    /// (`SceneCappedDownload.cache`, HTTP freshness), so a later sheet or launch skips the download; a refused one never does.
    nonisolated static func fetch(_ url: URL, limit: Int) async -> Data? {
        guard limit > 0 else { return nil }
        if url.isFileURL {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max
            guard size <= limit else {
                Logger.warn(.presentation, "[SCENE] texture \(url.lastPathComponent) is \(size) bytes, over its declared \(limit)")
                return nil
            }
            return try? Data(contentsOf: url)
        }
        return await SceneCappedDownload(limit: limit).run(url)
    }

    /// The image a texture id shows for an offer rank, as the renderer will draw it (warm-up).
    func warmTexture(_ id: String, rank: Int) -> UIImage? {
        let key = core.instances.first { $0.primitive == "card" && $0.offerIndex == rank }?.key ?? ""
        return textureImage(id, key: key, rank: rank)
    }

    /// The face material of a card instance (the dissolve puts it on the back's side).
    func slotMaterial(_ key: String, _ slot: String) -> SCNMaterial? {
        slotMaterials[key]?[slot]
    }

    // MARK: - Per frame

    /// Applies the core's poses, tints and camera, then advances every live effect.
    private var wasBlurring = false

    func update() {
        // SceneKit blurs only motion it animates itself: while the camera's blur is on, each frame's new pose is
        // handed over as a one-frame implicit animation, so the blur sees the velocity (match round 5, #17).
        let blurring = motionBlur > 0.01
        // While blurring, one outer transaction holds the per-node one-frame animations below: a top-level commit
        // waits on the render thread, and one per node stalled the frame up to 100 ms. Nested commits don't wait.
        if blurring {
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0
        }
        if blurring != wasBlurring {
            wasBlurring = blurring
            // Movable only while the blur is on: a movable node also changes how SceneKit shades and shadows it.
            for node in nodes.values { node.movabilityHint = blurring ? .movable : .fixed }
        }
        for (key, node) in nodes {
            let pose = core.pose(key)
            let base = baseOffsets[key] ?? SCNVector3Zero
            if blurring {
                SCNTransaction.begin()
                SCNTransaction.animationDuration = frameInterval
                SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .linear)
            }
            node.position = SCNVector3(base.x + Float(pose.position.x), base.y + Float(pose.position.y), base.z + Float(pose.position.z))
            node.simdOrientation = Self.orientation(pose.rotation)
            node.scale = SCNVector3(Float(pose.scale.x), Float(pose.scale.y), Float(pose.scale.z))
            if blurring { SCNTransaction.commit() }
            node.opacity = CGFloat(pose.opacity)
            node.isHidden = !pose.visible
            applyRingShade(key)
            if let morpher = node.morpher { applyMorphs(key, morpher) }
            if let d = deformed[key] { applyDeform(key, d, node) }
            guard let slots = slotMaterials[key] else { continue }
            for (slot, m) in slots {
                let slotKey = "\(key)|\(slot)"
                var applied = appliedMaterial[slotKey] ?? AppliedMaterial()
                let rank = core.instance(key)?.offerIndex ?? 0
                let tint = core.materialColor(key, slot: slot)
                let authored = core.instance(key)?.def?.materials[slot].flatMap { core.model.materials[$0]?.baseColorTexture }
                let tid = core.materialTexture(key, slot: slot) ?? authored
                // §25.2: a `select` texture shows the variant for its colour, untinted; any other is multiplied.
                let selects = isSelectTexture(tid)
                let showing = "\(tid ?? "")|\(selects ? tint?.hexString ?? "" : "")"
                if tint != applied.tint {
                    applied.tint = tint
                    m.multiply.contents = slotMultiply(key, slot, texture: tid, tint: tint)
                }
                // A `material` action's texture swap (the face shows the back while it spins, §16.14), or a select
                // texture's colour change. Recorded only once the image is in hand: one that lands later is retried.
                if (core.materialTexture(key, slot: slot) != nil || selects), applied.texture != showing,
                   let image = textureImage(tid, key: key, rank: rank, tint: tint) {
                    applied.texture = showing
                    m.diffuse.contents = gpuTextures.contents(for: image)
                }
                if let o = core.materialOpacity(key, slot: slot), applied.opacity != o {
                    applied.opacity = o
                    m.transparency = CGFloat(o)
                }
                if let e = core.materialEmission(key, slot: slot), applied.emission != e {
                    applied.emission = e
                    m.emission.contents = SceneTextures.uiColor(e)
                }
                appliedMaterial[slotKey] = applied
                if fxSlots.contains(slot) { applyMaterialFx(key, slot, m) }
            }
        }
        if blurring { SCNTransaction.commit() }
        applyCamera()
        let now = core.now
        for (id, effect) in effects where !effect.update(now) {
            effect.remove()
            effects[id] = nil
        }
        for (_, map) in textures { haptics.textureUpdate(intensity: mapped(map)) }
        let tx = Float(core.value(ofVar: "tiltX")), ty = Float(core.value(ofVar: "tiltY"))
        let light = simd_normalize(SIMD3<Float>(-0.35 + tx * 0.55, 0.55 - ty * 0.55, 0.75))
        SceneFoil.setStreakLight(SCNVector3(light.x, light.y, light.z), on: tiltMaterials)
    }

    private var ringShades: [String: Double] = [:]

    /// `material.<slot>.dissolve` and `.uvOffset` from the core (§8), set only when they change.
    private func applyMaterialFx(_ key: String, _ slot: String, _ m: SCNMaterial) {
        // A primitive's own child (a foil pack's seal) shares its owner's material, so it follows the owner's tracks
        // unless a track names the child itself.
        let owner = core.instance(key).flatMap { $0.def == nil ? $0.parentKey : nil } ?? key
        let dissolve = core.scalar(key, path: "material.\(slot).dissolve") ?? core.scalar(owner, path: "material.\(slot).dissolve")
        let offset = core.vector(key, path: "material.\(slot).uvOffset") ?? core.vector(owner, path: "material.\(slot).uvOffset")
        guard dissolve != nil || offset != nil else { return }
        let values: [Double] = [dissolve ?? -1, offset?.x ?? 0, offset?.y ?? 0]
        let slotKey = "\(key)|\(slot)"
        guard appliedFx[slotKey] != values, SceneParser.level2Capabilities.contains("materialFx") else { return }
        appliedFx[slotKey] = values
        if let dissolve { m.setValue(NSNumber(value: sceneClamp(dissolve, 0, 1)), forKey: "dissolveProgress") }
        if let offset {
            // The base colour scrolls; it wraps so the art repeats rather than smearing its edge texels.
            m.diffuse.wrapS = .repeat
            m.diffuse.wrapT = .repeat
            m.diffuse.contentsTransform = SCNMatrix4MakeTranslation(Float(offset.x), Float(offset.y), 0)
        }
    }

    /// `deform.*` tracks from the core, handed to the node's shader only when they change.
    private func applyDeform(_ key: String, _ d: SceneDeform, _ node: SCNNode) {
        let values = [core.scalar(key, path: "deform.progress") ?? d.progress, core.scalar(key, path: "deform.radius") ?? d.radius,
                      core.scalar(key, path: "deform.angle") ?? d.angle]
        guard appliedDeform[key] != values else { return }
        appliedDeform[key] = values
        for m in node.geometry?.materials ?? [] {
            m.setValue(NSNumber(value: sceneClamp(values[0], 0, 1)), forKey: "deformProgress")
            m.setValue(NSNumber(value: max(values[1], 1e-4)), forKey: "deformRadius")
            m.setValue(NSNumber(value: values[2]), forKey: "deformAngle")
        }
    }

    /// `morph.<name>` weights from the core, set only when they change.
    private func applyMorphs(_ key: String, _ morpher: SCNMorpher) {
        for (i, target) in morpher.targets.enumerated() {
            guard let name = target.name else { continue }
            let w = sceneClamp(core.scalar(key, path: "morph.\(name)") ?? 0, 0, 1)
            let k = "\(key)|\(name)"
            guard appliedMorphs[k] != w else { continue }
            appliedMorphs[k] = w
            morpher.setWeight(CGFloat(w), forTargetAt: i)
        }
    }

    /// §25.13: a ring instance's materials, shaded by its depth on the ring (the foil's streak too).
    private func applyRingShade(_ key: String) {
        guard let shade = core.instance(key)?.def?.instances?.ringShade, let depth = core.ringDepth(key) else { return }
        let value = ((shade[0] + (1 - shade[0]) * pow(max(depth, 0), shade[1])) * 100).rounded() / 100
        guard ringShades[key] != value else { return }
        ringShades[key] = value
        // The instance's own slots only: a child (a pack's seal strip) keeps its light, as in the reference.
        for m in slotMaterials[key]?.values.map({ $0 }) ?? [] {
            m.multiply.contents = UIColor(white: CGFloat(value), alpha: 1)
            m.setValue(NSNumber(value: value), forKey: "shade")
        }
    }

    func mapped(_ map: SceneMapRef) -> Double {
        let v = core.value(ofVar: map.variable)
        let span = map.map[1] - map.map[0]
        let u = span == 0 ? 0 : min(max((v - map.map[0]) / span, 0), 1)
        return map.map[2] + (map.map[3] - map.map[2]) * u
    }

    /// Euler degrees applied Y, then X, then Z (§3).
    static func orientation(_ r: SceneVec3) -> simd_quatf {
        let k = Float.pi / 180
        let qy = simd_quatf(angle: Float(r.y) * k, axis: SIMD3(0, 1, 0))
        let qx = simd_quatf(angle: Float(r.x) * k, axis: SIMD3(1, 0, 0))
        let qz = simd_quatf(angle: Float(r.z) * k, axis: SIMD3(0, 0, 1))
        return qy * qx * qz
    }

    private func applyCamera() {
        guard let camera = cameraNode.camera else { return }
        let p = core.cameraPosition
        let target = core.cameraLookAt
        cameraRig.simdPosition = SIMD3(Float(p.x), Float(p.y), Float(p.z))
        cameraRig.simdLook(at: SIMD3(Float(target.x), Float(target.y), Float(target.z)))
        cameraNode.simdPosition = shakeOffset
        // §16.1: `fit: width` makes `fov` the horizontal angle, `height` the vertical, `contain` the smaller side.
        camera.projectionDirection = Self.projectionDirection(fit: core.model.camera.fit, aspect: aspect)
        camera.fieldOfView = CGFloat(max(5, min(core.cameraFov - fovOffset, 120)))
        camera.bloomIntensity = CGFloat(core.cameraBloom)
        camera.motionBlurIntensity = CGFloat(motionBlur)
    }

    static func projectionDirection(fit: String, aspect: Double) -> SCNCameraProjectionDirection {
        switch fit {
        case "height": return .vertical
        case "contain": return aspect <= 1 ? .horizontal : .vertical
        default: return .horizontal
        }
    }

    // MARK: - Outputs

    private func handle(_ output: SceneOutput) {
        onOutput?(output)
        switch output {
        case .stateEntered(let name):
            enteredStates.append(name)
            onState?(name)
        case let .haptic(kind, intensity, delay): haptics.play(kind: kind, intensity: intensity, delay: delay)
        case let .hapticTextureStart(id, map, sharpness):
            textures[id] = map
            haptics.textureStart(sharpness: sharpness)
        case .hapticTextureStop(let id):
            textures[id] = nil
            haptics.textureStop()
        case .effectStart(let start): startEffect(start)
        case .effectStop(let id): effects[id]?.stop(at: core.now)
        case .emit(let payload): onEmit?(payload)
        case let .handOff(targets, elementId, duration, ease): onHandOff?(targets, elementId, duration, ease)
        case let .attach(key, to): reparent(key, under: to)
        case .error(let code): onError?(code)
        }
    }

    /// Level 2 §6: moves a pre-built node under its new parent. No node is created: the piece was built in the
    /// load beat and only changes parent, and `update` applies the core's new parent-relative pose this frame.
    private func reparent(_ key: String, under parent: String?) {
        guard let node = nodes[key], let target = parent.map({ nodes[$0] }) ?? scene.rootNode else { return }
        guard node.parent !== target else { return }
        node.removeFromParentNode()
        target.addChildNode(node)
        baseOffsets[key] = nil
    }

    // MARK: - Hit testing

    /// The instance key of the hit node under `point`, walking up to the node that is `hit: true`.
    func hitInstance(at point: CGPoint, in view: SCNView) -> String? {
        let hits = view.hitTest(point, options: [.searchMode: SCNHitTestSearchMode.all.rawValue, .ignoreHiddenNodes: true])
        for hit in hits {
            var node: SCNNode? = hit.node
            while let n = node {
                if let key = n.name, let inst = core.instance(key), inst.def?.hit == true { return key }
                node = n.parent
            }
        }
        return nil
    }

    /// Node-local normalized coordinates of `point` on an instance's plane (z = 0), for strokes.
    func localUV(of point: CGPoint, on key: String, in view: SCNView) -> (Double, Double)? {
        guard let node = nodes[key] else { return nil }
        let near = view.unprojectPoint(SCNVector3(Float(point.x), Float(point.y), 0))
        let far = view.unprojectPoint(SCNVector3(Float(point.x), Float(point.y), 1))
        let a = node.simdConvertPosition(SIMD3(near.x, near.y, near.z), from: nil)
        let b = node.simdConvertPosition(SIMD3(far.x, far.y, far.z), from: nil)
        let dz = b.z - a.z
        guard abs(dz) > 1e-6 else { return nil }
        let t = -a.z / dz
        let hit = a + (b - a) * t
        let (w, h) = extent(of: node)
        guard w > 0, h > 0 else { return nil }
        return (Double(hit.x / w + 0.5), Double(0.5 - hit.y / h))
    }

    func extent(of node: SCNNode) -> (Float, Float) {
        let (lo, hi) = node.boundingBox
        return (hi.x - lo.x, hi.y - lo.y)
    }

    /// Stops every particle system before the scene goes (removing a node with live particles crashes).
    func teardown() {
        textureCache.removeAll()
        gpuTextures.removeAll()
        scene.rootNode.enumerateHierarchy { node, _ in node.removeAllParticleSystems() }
        scene.removeAllParticleSystems()
        for (_, effect) in effects { effect.remove() }
        effects = [:]
        haptics.textureStop()
    }
}

/// Calls `then` on main after `count` `done()` calls.
@MainActor
final class SceneCountdown {
    private var remaining: Int
    private let then: @MainActor () -> Void

    init(_ count: Int, then: @escaping @MainActor () -> Void) {
        remaining = count
        self.then = then
    }

    func done() {
        remaining -= 1
        if remaining == 0 { then() }
    }
}
#endif

/// One capped download: chunks are appended as they arrive and the task is cancelled the moment the body runs
/// past `limit` (or the server announces more).
/// A scene's art is small and wanted within seconds: a stalled server is given up on well before the system's
/// one-minute default.
enum SceneCappedDownloadTimeouts {
    static let request: TimeInterval = 15
    static let resource: TimeInterval = 30
}

final class SceneCappedDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let diskCapacity = 64 << 20
    /// Scene art on disk across sheets and launches, apart from the app's `URLCache.shared`. Url assets are immutable
    /// (§25.1); the protocol cache policy still revalidates a stale entry, so a host that breaks that heals.
    static let cache = URLCache(memoryCapacity: 0, diskCapacity: diskCapacity,
                                directory: StorageLocation.current.caches?.appendingPathComponent("com.encorekit.scene", isDirectory: true))

    private let limit: Int
    private let lock = NSLock()
    private var data = Data()
    private var refused = false
    private var continuation: CheckedContinuation<Data?, Never>?

    init(limit: Int) {
        self.limit = limit
    }

    private var task: URLSessionDataTask?

    /// The shared asset configuration on the scene's own disk cache, with the scene's shorter timeouts.
    static func configuration() -> URLSessionConfiguration {
        let configuration = SDUIAssetSession.configuration(cache: cache)
        configuration.timeoutIntervalForRequest = SceneCappedDownloadTimeouts.request
        configuration.timeoutIntervalForResource = SceneCappedDownloadTimeouts.resource
        return configuration
    }

    func run(_ url: URL) async -> Data? {
        let session = URLSession(configuration: Self.configuration(), delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        // Cancelled (the sheet fell back past its deadline, or closed): the download stops instead of finishing for nothing.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                self.continuation = continuation
                let task = session.dataTask(with: url)
                self.task = task
                let cancelled = Task.isCancelled
                lock.unlock()
                task.resume()
                if cancelled { task.cancel() }
            }
        } onCancel: {
            lock.lock()
            let task = self.task
            lock.unlock()
            task?.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let ok = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
        guard ok, response.expectedContentLength <= Int64(limit) else {
            refuse("status or length")
            return completionHandler(.cancel)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        lock.lock()
        data.append(chunk)
        let over = data.count > limit
        lock.unlock()
        if over {
            refuse("ran past its declared \(limit) bytes")
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let result = (error == nil && !refused) ? data : nil
        let c = continuation
        continuation = nil
        lock.unlock()
        c?.resume(returning: result)
    }

    /// Only a body this download accepted is kept: a refused one (status, size) never reaches the disk cache.
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, willCacheResponse proposed: CachedURLResponse,
                    completionHandler: @escaping (CachedURLResponse?) -> Void) {
        lock.lock()
        let keep = !refused && proposed.data.count <= limit
        lock.unlock()
        completionHandler(keep ? proposed : nil)
    }

    private func refuse(_ why: String) {
        lock.lock()
        refused = true
        lock.unlock()
        Logger.warn(.presentation, "[SCENE] texture refused: \(why)")
    }
}
