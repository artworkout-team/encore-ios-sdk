// Strict parser from `SceneJSON` to `SceneModel` (scene-v1 §0: an unknown key anywhere inside
// `scene` makes the scene invalid, and the element draws its fallback). Never throws past `parse`.

import Foundation

/// Why a scene could not be used. `reason` is the `fallback <reason>` log detail.
struct SceneParseError: Error, Equatable, Sendable {
    var reason: String
    var path: String
}

enum SceneParser {
    /// The engine's scene vocabulary level. Level 2 is Level 2's keys, every one known to the strict parse.
    static let engineLevel = 2

    /// Level 2's capabilities compiled into this build. A level 2 key whose capability changes logged state
    /// (`requiredOnly`) is refused unless its capability is here; the others parse always and draw plainer without it.
    static let level2Capabilities: Set<String> = ["attach", "ballistic", "cameraPath", "deform", "lightRig", "materialFx", "mesh", "morph", "skin"]
    /// Level 2 capabilities that change logged state (poses, parents, the camera): never drawn plainer.
    static let requiredOnly: Set<String> = ["attach", "ballistic", "cameraPath", "mesh"]

    /// The named capabilities this renderer draws (amendment 4), sorted, sent as `sceneCaps`.
    /// Not `iridescence`: parsed but not drawn. `clearcoat` is its factor.
    static let capabilities = (["bloom", "clearcoat", "dissolveSheen", "emissive", "motionBlur", "normalMap", "pbrLighting"]
        + level2Capabilities).sorted()

    /// Mesh caps (level 2 §3): per scene, per file, per part.
    static let meshCaps = (meshes: 8, bytesEach: 512 * 1024, parts: 16, verticesPerPart: 8192, trianglesPerPart: 16384,
                           verticesPerScene: 32768, joints: 16, morphs: 8)

    static let builtins: Set<String> = ["offerCount", "lastCard", "time"]
    /// Existing SDUI offer bindings a scene may use (§7). Reward-value bindings are refused at level 1.
    static let textBindings: Set<String> = ["offerAdvertiserName", "offerPerk", "offerDescription"]
    static let urlBindings: Set<String> = ["offerLogoImage", "offerHeroImage"]
    static let colorBindings: Set<String> = ["offerDominantColor"]
    static let hapticKinds: Set<String> = ["selection", "light", "medium", "heavy", "rigid", "soft", "success", "warning", "error"]

    // The vocabulary tables are switches, not static dictionaries: a dictionary literal of sets costs its
    // one-time initialiser in code, and every lookup here is by one known key.

    /// The params a primitive takes, or nil for an unknown primitive.
    static func primitiveParams(_ primitive: String) -> Set<String>? {
        switch primitive {
        case "group": return []
        case "plane": return ["width", "height", "cornerRadius", "reflection", "reflectionFalloff"]
        case "card": return ["width", "height", "thickness", "cornerRadius"]
        case "box": return ["width", "height", "depth", "chamfer", "lid"]
        case "pack.pillow": return ["width", "height", "thickness", "crimp", "sealEdge"]
        case "ring": return ["radius", "pipe"]
        case "mesh": return ["mesh", "part", "skin"]
        default: return nil
        }
    }

    /// The material slots a primitive has, or nil for an unknown primitive.
    static func primitiveSlots(_ primitive: String) -> Set<String>? {
        switch primitive {
        case "group": return []
        case "plane", "pack.pillow", "ring", "mesh": return ["material"]
        case "card": return ["face", "back", "rim"]
        case "box": return ["body", "lid"]
        default: return nil
        }
    }

    /// Children a primitive exposes by itself (selectable as `pack[front].seal`).
    static func primitiveChildren(_ primitive: String) -> [String]? {
        primitive == "pack.pillow" ? ["seal"] : nil
    }

    /// A one-shot effect preset's params, or nil for an unknown preset.
    static func oneShotPresets(_ preset: String) -> Set<String>? {
        switch preset {
        case "particles.burst":
            return ["count", "color", "speed", "spread", "life", "size", "streaks", "rising", "emitter", "offset", "stretch", "sizeJitter",
                    "line", "direction", "spreadAngle", "gravity", "colors", "emitFor", "sprite", "box", "opacity", "blend"]
        case "particles.confetti": return ["count", "colors", "life", "drift"]
        case "flare": return ["color", "from", "to", "life", "width", "height", "grow", "depth"]
        case "glow": return ["color", "size", "opacity", "life", "rise", "fade", "depth", "from", "grow", "aspect", "follow"]
        case "camera.motionBlur": return ["intensity", "life"]
        case "ring": return ["color", "from", "to", "life"]
        case "screenFlash": return ["color", "peak", "life"]
        case "shake": return ["amplitude", "duration"]
        case "punch": return ["degrees", "in", "out"]
        case "dissolve.tiles": return ["grid", "origin", "stagger", "life", "whiteFraction"]
        default: return nil
        }
    }

    /// A `while` effect preset's params, or nil for an unknown preset.
    static func whilePresets(_ preset: String) -> Set<String>? {
        switch preset {
        case "particles.trail": return ["rate", "life", "color", "size"]
        case "glow": return ["color", "size", "opacity", "follow"]
        case "rays": return ["count", "color", "speed", "opacity", "rise"]
        case "sheen": return ["period", "cap"]
        case "tearLine": return ["progress", "hotSpot"]
        case "camera.motionBlur": return ["intensity"]
        case "afterimage": return ["count", "lag", "opacity"]
        default: return nil
        }
    }

    /// `allowFixtureURLs` is for test harnesses only (§19.4): it admits `fixture://` texture urls, which a
    /// harness maps to local files. Served scenes keep `https://` only.
    /// `capabilities` is the level 2 set compiled in; tests pass a smaller one to check the parse stays strict without it.
    static func parse(_ json: SceneJSON, allowFixtureURLs: Bool = false,
                      capabilities: Set<String> = level2Capabilities) -> Result<SceneModel, SceneParseError> {
        let parser = Builder(allowFixtureURLs: allowFixtureURLs, capabilities: capabilities)
        do {
            var model = try parser.scene(json)
            model.fingerprint = json.encoded() ?? Data()
            return .success(model)
        } catch let error as SceneParseError {
            return .failure(error)
        } catch {
            return .failure(SceneParseError(reason: "decode", path: "scene"))
        }
    }
}

// MARK: - Builder

private final class Builder {
    fileprivate let allowFixtureURLs: Bool
    private let capabilities: Set<String>
    private var level = 1

    init(allowFixtureURLs: Bool, capabilities: Set<String>) {
        self.allowFixtureURLs = allowFixtureURLs
        self.capabilities = capabilities
    }

    /// A level 2 key at `path`, gated by `capability`: refused in a level 1 scene, and refused when its capability
    /// changes logged state and is not compiled in.
    func level2(_ capability: String, _ path: String) throws {
        guard level >= 2 else { throw fail(path, "level") }
        if SceneParser.requiredOnly.contains(capability), !capabilities.contains(capability) { throw fail(path, "unknownKey") }
    }

    fileprivate var meshes: [String: SceneMeshAsset] = [:]
    fileprivate var materialsById: [String: SceneMaterial] = [:]
    fileprivate var defsById: [String: SceneNodeDef] = [:]
    /// Selector checks that must wait for every node id (bones and camera targets may name nodes declared later).
    fileprivate var deferredSelectors: [(String, String)] = []

    private var varNames: Set<String> = ["tiltX", "tiltY"]
    private var paletteNames: Set<String> = []
    private var clipIds: Set<String> = []
    private var stateNames: Set<String> = []
    private var nodeIds: Set<String> = []
    private var inlineMaterials: [String: SceneMaterial] = [:]
    private var textureIds: Set<String> = []

    func fail(_ path: String, _ reason: String = "decode") -> SceneParseError {
        SceneParseError(reason: reason, path: path)
    }

    func object(_ json: SceneJSON?, _ path: String, _ allowed: Set<String>) throws -> [String: SceneJSON] {
        guard let o = json?.objectValue else { throw fail(path) }
        for key in o.keys where !allowed.contains(key) {
            throw fail("\(path).\(key)", "unknownKey")
        }
        return o
    }

    func number(_ json: SceneJSON?, _ path: String, _ fallback: Double? = nil, range: ClosedRange<Double>? = nil) throws -> Double {
        guard let json else {
            if let fallback { return fallback }
            throw fail(path)
        }
        guard case .number(let n) = json, n.isFinite else { throw fail(path) }
        if let range, !range.contains(n) { throw fail(path, "range") }
        return n
    }

    func bool(_ json: SceneJSON?, _ path: String, _ fallback: Bool) throws -> Bool {
        guard let json else { return fallback }
        guard case .bool(let b) = json else { throw fail(path) }
        return b
    }

    func string(_ json: SceneJSON?, _ path: String) throws -> String {
        guard let s = json?.stringValue, !s.isEmpty else { throw fail(path) }
        return s
    }

    func vec3(_ json: SceneJSON?, _ path: String, _ fallback: SceneVec3) throws -> SceneVec3 {
        guard let json else { return fallback }
        guard let a = json.arrayValue, a.count == 3,
              let x = a[0].numberValue, let y = a[1].numberValue, let z = a[2].numberValue,
              case .number = a[0] else { throw fail(path) }
        return SceneVec3(x, y, z)
    }

    func color(_ json: SceneJSON?, _ path: String) throws -> SceneColor {
        guard let s = json?.stringValue, let c = SceneColor.hex(s) else { throw fail(path) }
        return c
    }

    // MARK: Keyed reads

    // `o[key]` read at `base.key`: one shared lookup and path, so each field read is a call with constants.
    @inline(never) func number(_ o: [String: SceneJSON], _ key: String, at base: String, _ fallback: Double? = nil,
                               range: ClosedRange<Double>? = nil) throws -> Double {
        try number(o[key], "\(base).\(key)", fallback, range: range)
    }

    @inline(never) func bool(_ o: [String: SceneJSON], _ key: String, at base: String, _ fallback: Bool) throws -> Bool {
        try bool(o[key], "\(base).\(key)", fallback)
    }

    @inline(never) func string(_ o: [String: SceneJSON], _ key: String, at base: String) throws -> String {
        try string(o[key], "\(base).\(key)")
    }

    @inline(never) func vec3(_ o: [String: SceneJSON], _ key: String, at base: String, _ fallback: SceneVec3) throws -> SceneVec3 {
        try vec3(o[key], "\(base).\(key)", fallback)
    }

    @inline(never) func textureRef(_ o: [String: SceneJSON], _ key: String, at base: String) throws -> String? {
        try textureRef(o[key], "\(base).\(key)")
    }

    @inline(never) func object(_ o: [String: SceneJSON], _ key: String, at base: String, _ allowed: Set<String>) throws -> [String: SceneJSON] {
        try object(o[key], "\(base).\(key)", allowed)
    }

    @inline(never) func ease(_ o: [String: SceneJSON], _ key: String, at base: String) throws -> SceneEase? {
        try ease(o[key], "\(base).\(key)")
    }

    // MARK: Envelope

    func scene(_ json: SceneJSON) throws -> SceneModel {
        let o = try object(json, "scene", [
            "id", "level", "persistKey", "offers", "load", "budget", "camera", "environment",
            "palettes", "vars", "textures", "materials", "nodes", "clips", "machine", "a11y", "style", "sprites",
            "requires", "bestEffort", "meshes",
        ])
        let id = try string(o, "id", at: "scene")
        guard id.count <= 64, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else {
            throw fail("scene.id")
        }
        // An integer of 1 or more (§0), as on Android: 0, a negative or a fraction is refused, not clamped to 1.
        // Clamped to 1000 before the Int conversion, so no value can trap it.
        let rawLevel = try number(o, "level", at: "scene")
        guard rawLevel >= 1, rawLevel.rounded(.down) == rawLevel else { throw fail("scene.level", "level") }
        let level = Int(min(rawLevel, 1000))
        guard level <= SceneParser.engineLevel else { throw fail("scene.level", "level") }
        self.level = level
        // Capability lists (amendment 4): both required, string arrays (possibly empty). Which capabilities a scene
        // needs is the server's call; on device a parse never depends on what they name.
        let requires = try names(o, "requires")
        let bestEffort = try names(o, "bestEffort")
        if let p = o["persistKey"], p.stringValue == nil { throw fail("scene.persistKey") }

        var offerLimit = 3
        var bestLast = true
        if let offers = o["offers"] {
            let oo = try object(offers, "scene.offers", ["limit", "order"])
            offerLimit = Int(try number(oo, "limit", at: "scene.offers", 3, range: 1...20))
            if let order = oo["order"] {
                switch order.stringValue {
                case "bestLast": bestLast = true
                case "bestFirst": bestLast = false
                default: throw fail("scene.offers.order")
                }
            }
        }
        var minSeconds = 1.2
        var cachedPoster = false
        if let load = o["load"] {
            let lo = try object(load, "scene.load", ["minSeconds", "poster"])
            minSeconds = try number(lo, "minSeconds", at: "scene.load", 1.2, range: 0...5)
            if let p = lo["poster"] {
                guard p.stringValue == "cached" else { throw fail("scene.load.poster") }
                cachedPoster = true
            }
        }
        var budget = SceneBudget()
        if let b = o["budget"] {
            let bo = try object(b, "scene.budget", ["particles", "nodes", "textureMB", "downloadKB", "minDeviceRamMB"])
            let ram = try number(bo, "minDeviceRamMB", at: "scene.budget", 3072, range: 1024...16384)
            guard ram.rounded(.down) == ram else { throw fail("scene.budget.minDeviceRamMB", "range") }
            budget.minDeviceRamMB = Int(ram)
            budget.downloadKB = Int(min(try number(bo, "downloadKB", at: "scene.budget", 1536, range: 1...100_000), 2048))
            budget.particles = Int(min(try number(bo, "particles", at: "scene.budget", 400, range: 0...100_000), 600))
            budget.nodes = Int(min(try number(bo, "nodes", at: "scene.budget", 200, range: 1...100_000), 300))
            budget.textureMB = Int(min(try number(bo, "textureMB", at: "scene.budget", 48, range: 1...100_000), 64))
        }
        var camera = SceneCamera()
        if let c = o["camera"] {
            let co = try object(c, "scene.camera", ["fov", "position", "lookAt", "fit", "bloom", "vignette", "ambientOcclusion",
                                                     "target", "follow", "distance"])
            try cameraConstraints(co, into: &camera)
            if let v = co["vignette"] {
                let vo = try object(v, "scene.camera.vignette", ["intensity", "power"])
                camera.vignette = [try number(vo, "intensity", at: "scene.camera.vignette", 0, range: 0...2),
                                   try number(vo, "power", at: "scene.camera.vignette", 1, range: 0...4)]
            }
            if let a = co["ambientOcclusion"] {
                let ao = try object(a, "scene.camera.ambientOcclusion", ["intensity", "radius", "bias"])
                camera.ambientOcclusion = [try number(ao, "intensity", at: "scene.camera.ambientOcclusion", 0, range: 0...4),
                                           try number(ao, "radius", at: "scene.camera.ambientOcclusion", 0.25, range: 0...4),
                                           try number(ao, "bias", at: "scene.camera.ambientOcclusion", 0.03, range: 0...1)]
            }
            camera.fov = try number(co, "fov", at: "scene.camera", 38, range: 5...120)
            camera.position = try vec3(co, "position", at: "scene.camera", camera.position)
            camera.lookAt = try vec3(co, "lookAt", at: "scene.camera", camera.lookAt)
            if let fit = co["fit"] {
                guard let f = fit.stringValue, ["width", "height", "contain"].contains(f) else { throw fail("scene.camera.fit") }
                camera.fit = f
            }
            camera.bloom = try number(co, "bloom", at: "scene.camera", 0, range: 0...4)
        }
        var environment = SceneEnvironment()
        if let e = o["environment"] {
            let eo = try object(e, "scene.environment", ["preset", "intensity", "stars", "texture", "scale", "background"])
            if let bg = eo["background"] {
                guard let v = bg.stringValue, ["black", "clear"].contains(v) else { throw fail("scene.environment.background") }
                environment.clearBackground = v == "clear"
            }
            if let st = eo["stars"] {
                let so = try object(st, "scene.environment.stars", ["rate", "life", "size", "opacity"])
                environment.stars = SceneStars(
                    rate: try number(so, "rate", at: "scene.environment.stars", 40, range: 0...200),
                    life: try number(so, "life", at: "scene.environment.stars", 6, range: 0.5...20),
                    size: try number(so, "size", at: "scene.environment.stars", 0.02, range: 0.001...0.2),
                    opacity: try number(so, "opacity", at: "scene.environment.stars", 0.8, range: 0...1))
            }
            if let p = eo["preset"] {
                // §25.6: the procedural presets are gone; light comes from an environment texture.
                guard let s = p.stringValue, ["none"].contains(s) else {
                    throw fail("scene.environment.preset")
                }
                environment.preset = s
            }
            environment.intensity = try number(eo, "intensity", at: "scene.environment", 1, range: 0...8)
            environment.scale = try number(eo, "scale", at: "scene.environment", 1, range: 0.01...64)
            if let tex = eo["texture"] { environment.texture = try string(tex, "scene.environment.texture") }
        }

        var palettes: [String: [SceneColor]] = [:]
        if let p = o["palettes"] {
            guard let po = p.objectValue else { throw fail("scene.palettes") }
            for (name, list) in po {
                guard let arr = list.arrayValue, !arr.isEmpty else { throw fail("scene.palettes.\(name)") }
                palettes[name] = try arr.enumerated().map { try color($0.element, "scene.palettes.\(name)[\($0.offset)]") }
            }
        }
        paletteNames = Set(palettes.keys)

        var vars: [String: Double] = ["tiltX": 0, "tiltY": 0]
        if let v = o["vars"] {
            guard let vo = v.objectValue else { throw fail("scene.vars") }
            for (name, value) in vo {
                guard Self.isIdentifier(name), !SceneParser.builtins.contains(name) else { throw fail("scene.vars.\(name)") }
                switch value {
                case .number(let n) where n.isFinite: vars[name] = n
                case .bool(let b): vars[name] = b ? 1 : 0
                default: throw fail("scene.vars.\(name)")
                }
            }
        }
        varNames.formUnion(vars.keys)

        var textures: [String: SceneTexture] = [:]
        if let t = o["textures"] {
            guard let to = t.objectValue else { throw fail("scene.textures") }
            for (tid, tex) in to { textures[tid] = try texture(tex, "scene.textures.\(tid)") }
        }
        textureIds = Set(textures.keys)
        if let m = o["meshes"] {
            try level2("mesh", "scene.meshes")
            meshes = try meshAssets(m)
        }
        // §25.1: every url texture's bytes count toward the scene's download cap (level 2: and every mesh's).
        let downloadBytes = textures.values.compactMap(\.bytes).reduce(0, +) + meshes.values.map(\.bytes).reduce(0, +)
        if downloadBytes > budget.downloadKB * 1024 { throw fail("scene.budget.downloadKB") }
        var sprites: [String: String] = [:]
        if let sp = o["sprites"] {
            guard let so = sp.objectValue else { throw fail("scene.sprites") }
            for (name, ref) in so { sprites[name] = try textureRef(ref, "scene.sprites.\(name)") }
        }
        for (tid, t) in textures {
            for (key, ref) in t.variants {
                guard textureIds.contains(ref) else { throw fail("scene.textures.\(tid).variants.\(key)") }
            }
        }
        if let env = environment.texture, textures[env]?.url == nil { throw fail("scene.environment.texture") }

        var materials: [String: SceneMaterial] = [:]
        if let m = o["materials"] {
            guard let mo = m.objectValue else { throw fail("scene.materials") }
            for (mid, mat) in mo { materials[mid] = try material(mat, "scene.materials.\(mid)") }
        }

        // Clip and state names first, so forward references from nodes and actions resolve.
        let clipsJSON = try o["clips"].map { j -> [String: SceneJSON] in
            guard let co = j.objectValue else { throw fail("scene.clips") }
            return co
        } ?? [:]
        clipIds = Set(clipsJSON.keys)
        guard let machineJSON = o["machine"]?.objectValue else { throw fail("scene.machine") }
        stateNames = Set(machineJSON["states"]?.objectValue?.keys.map { $0 } ?? [])

        guard let nodesJSON = o["nodes"]?.arrayValue else { throw fail("scene.nodes") }
        let nodes = try nodesJSON.enumerated().map { try node($0.element, "scene.nodes[\($0.offset)]", materials: materials) }
        for (key, mat) in inlineMaterials { materials[key] = mat }
        for (selector, path) in deferredSelectors { try checkSelector(selector, path) }
        try checkCameraNodes(camera)
        for def in defsById.values where !def.skinBones.isEmpty { try checkBones(def) }
        try checkDrawnVertices(nodes, offerLimit: offerLimit)
        self.materialsById = materials

        var clips: [String: SceneClip] = [:]
        for (cid, clip) in clipsJSON { clips[cid] = try self.clip(cid, clip, "scene.clips.\(cid)") }

        try checkCameraTracks(camera, clips)
        let machine = try self.machine(o["machine"])
        var a11y: SceneA11y?
        if let a = o["a11y"] {
            let ao = try object(a, "scene.a11y", ["label", "states"])
            var events: [String: String] = [:]
            if let states = ao["states"] {
                guard let so = states.objectValue else { throw fail("scene.a11y.states") }
                for (name, entry) in so {
                    guard stateNames.contains(name) else { throw fail("scene.a11y.states.\(name)") }
                    let eo = try object(entry, "scene.a11y.states.\(name)", ["event"])
                    let event = try string(eo, "event", at: "scene.a11y.states.\(name)")
                    try checkEvent(event, "scene.a11y.states.\(name).event")
                    events[name] = event
                }
            }
            a11y = SceneA11y(label: ao["label"]?.stringValue, stateEvents: events)
        }

        return SceneModel(
            id: id, level: level, persistKey: o["persistKey"]?.stringValue, offerLimit: offerLimit,
            bestLast: bestLast, loadMinSeconds: minSeconds, budget: budget, camera: camera,
            environment: environment, palettes: palettes, vars: vars, textures: textures,
            materials: materials, nodes: nodes, clips: clips, machine: machine, a11y: a11y, sprites: sprites,
            cachedPoster: cachedPoster, requires: requires, bestEffort: bestEffort, meshes: meshes)
    }

    /// A required list of capability names: a string array of at most 32, each at most 32 characters.
    private func names(_ o: [String: SceneJSON], _ key: String) throws -> [String] {
        guard let list = o[key]?.arrayValue, list.count <= 32 else { throw fail("scene.\(key)") }
        return try list.map { item in
            guard let name = item.stringValue, !name.isEmpty, name.count <= 32 else { throw fail("scene.\(key)") }
            return name
        }
    }

    static func isIdentifier(_ s: String) -> Bool {
        guard let first = s.first, first.isASCII, first.isLetter else { return false }
        return s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    // MARK: Assets

    /// §25.1, §25.5: a `url` asset or an `element`. The procedural generators are gone (§25.6).
    func texture(_ json: SceneJSON, _ path: String) throws -> SceneTexture {
        let o = try object(json, path, ["url", "bytes", "size", "colorSpace", "element", "scale", "tint", "tintMode", "variants", "values"])
        var t = SceneTexture()
        if let cs = o["colorSpace"] {
            guard let v = cs.stringValue, ["srgb", "linear"].contains(v) else { throw fail("\(path).colorSpace") }
            t.colorSpace = v
        }
        if let size = o["size"] {
            guard let a = size.arrayValue, a.count == 2, let w = a[0].numberValue, let h = a[1].numberValue,
                  (1...4096).contains(w), (1...4096).contains(h) else { throw fail("\(path).size") }
            t.size = [w, h]
        }
        if let tint = o["tint"] {
            _ = try colorOrBinding(tint, "\(path).tint")
            t.tint = tint
        }
        if let mode = o["tintMode"] {
            guard let m = mode.stringValue, ["multiply", "screen", "replaceLuma", "select"].contains(m) else { throw fail("\(path).tintMode") }
            t.tintMode = m
        }
        if let v = o["variants"] {
            guard t.tintMode == "select", let vo = v.objectValue else { throw fail("\(path).variants") }
            for (hex, ref) in vo {
                guard let color = SceneColor.hex(hex), let id = ref.stringValue else { throw fail("\(path).variants.\(hex)") }
                t.variants[color.hexString] = id
            }
        }

        if let v = o["values"] {
            guard o["element"] != nil, let vo = v.objectValue else { throw fail("\(path).values") }
            for (k, value) in vo {
                switch value {
                // A `$` value is a colour reference resolved per card (`$tier`, `$palettes.name[i]`), never offer data.
                case .string(let s) where s.hasPrefix("$"):
                    guard s == "$tier" || s.hasPrefix("$palettes.") else { throw fail("\(path).values.\(k)", "binding") }
                    t.values[k] = value
                case .string, .number, .array: t.values[k] = value
                default: throw fail("\(path).values.\(k)")
                }
            }
        }
        if let element = o["element"] {
            // §25.5: an SDUI subtree, drawn per card with its offer's bindings; its point size is required.
            guard o["url"] == nil, o["bytes"] == nil, element.objectValue?.count == 1, t.size != nil else { throw fail(path) }
            t.element = element
            t.scale = try number(o, "scale", at: path, 3, range: 1...4)
            try elementBindings(element, "\(path).element", local: Set(t.values.keys))
            return t
        }
        guard o["scale"] == nil else { throw fail("\(path).scale", "unknownKey") }
        let url = try string(o, "url", at: path)
        guard url.hasPrefix("https://") || (allowFixtureURLs && url.hasPrefix("fixture://")) else { throw fail("\(path).url") }
        // `bytes` is required and at least 1: it caps the download (N-i1).
        guard o["bytes"] != nil else { throw fail("\(path).bytes") }
        t.url = url
        t.bytes = Int(try number(o, "bytes", at: path, 1, range: 1...2_000_000))
        return t
    }

    /// An `element` texture's offer data uses the existing SDUI bindings only (§7); a colour binding may also name
    /// one of the texture's own `values`.
    func elementBindings(_ json: SceneJSON, _ path: String, local: Set<String>) throws {
        switch json {
        case .object(let o):
            for (key, value) in o {
                switch key {
                case "textBinding":
                    guard let n = value.stringValue, SceneParser.textBindings.contains(n) else { throw fail("\(path).\(key)", "binding") }
                case "urlBinding":
                    guard let n = value.stringValue, SceneParser.urlBindings.contains(n) else { throw fail("\(path).\(key)", "binding") }
                case "binding":
                    guard let n = value.stringValue, SceneParser.colorBindings.contains(n) || local.contains(n) else {
                        throw fail("\(path).\(key)", "binding")
                    }
                default: try elementBindings(value, "\(path).\(key)", local: local)
                }
            }
        case .array(let a):
            for (i, v) in a.enumerated() { try elementBindings(v, "\(path)[\(i)]", local: local) }
        default: break
        }
    }

    func textureRef(_ json: SceneJSON?, _ path: String) throws -> String? {
        guard let json else { return nil }
        let id = try string(json, path)
        guard textureIds.contains(id) else { throw fail(path) }
        return id
    }

    /// One existing SDUI binding object: `textBinding`, `urlBinding` or `binding` (§7).
    func binding(_ json: SceneJSON, _ path: String) throws {
        let o = try object(json, path, ["textBinding", "urlBinding", "binding"])
        guard o.count == 1, let key = o.keys.first, let name = o[key]?.stringValue else { throw fail(path) }
        let allowed: Set<String>
        switch key {
        case "textBinding": allowed = SceneParser.textBindings
        case "urlBinding": allowed = SceneParser.urlBindings
        default: allowed = SceneParser.colorBindings
        }
        guard allowed.contains(name) else { throw fail(path, "binding") }
    }

    /// A colour, `$tier`, or `{ "binding": "offerDominantColor" }`; nil when resolved per instance.
    func colorOrBinding(_ json: SceneJSON, _ path: String) throws -> SceneColor? {
        if json.objectValue != nil {
            try binding(json, path)
            return nil
        }
        if json.stringValue == "$tier" { return nil }
        return try color(json, path)
    }

    func material(_ json: SceneJSON, _ path: String) throws -> SceneMaterial {
        let o = try object(json, path, ["pbr", "unlit", "foil"])
        guard o.count == 1 else { throw fail(path) }
        // `foil` (§25.4) takes the pbr keys; the renderer adds the printed-foil look.
        let isFoil = o["foil"] != nil
        if let pbr = o["pbr"] ?? o["foil"] {
            let kindName = isFoil ? "foil" : "pbr"
            let p = try object(pbr, "\(path).\(kindName)", [
                "baseColorTexture", "baseColorFactor", "metallicFactor", "roughnessFactor", "normalTexture",
                "occlusionTexture", "roughnessTexture", "metalnessTexture", "emissiveFactor", "clearcoat", "anisotropy", "iridescence",
                "dissolve",
            ])
            var m = SceneMaterial(kind: isFoil ? .foil : .pbr)
            m.roughnessTexture = try textureRef(p, "roughnessTexture", at: "\(path).\(kindName)")
            m.metalnessTexture = try textureRef(p, "metalnessTexture", at: "\(path).\(kindName)")
            m.baseColorTexture = try textureRef(p, "baseColorTexture", at: "\(path).pbr")
            if let c = p["baseColorFactor"] { m.baseColorFactor = try colorOrBinding(c, "\(path).pbr.baseColorFactor") }
            m.metallic = try number(p, "metallicFactor", at: "\(path).pbr", 0, range: 0...1)
            m.roughness = try number(p, "roughnessFactor", at: "\(path).pbr", 0.5, range: 0...1)
            m.normalTexture = try textureRef(p, "normalTexture", at: "\(path).pbr")
            m.occlusionTexture = try textureRef(p, "occlusionTexture", at: "\(path).pbr")
            if let e = p["emissiveFactor"] { m.emissive = try color(e, "\(path).pbr.emissiveFactor") }
            if let cc = p["clearcoat"] {
                let c = try object(cc, "\(path).pbr.clearcoat", ["factor", "roughness", "normalTexture", "roughnessTexture"])
                m.clearcoat = try number(c, "factor", at: "\(path).pbr.clearcoat", 0, range: 0...1)
                m.clearcoatRoughness = try number(c, "roughness", at: "\(path).pbr.clearcoat", 0, range: 0...1)
                m.clearcoatNormalTexture = try textureRef(c, "normalTexture", at: "\(path).pbr.clearcoat")
                m.clearcoatRoughnessTexture = try textureRef(c, "roughnessTexture", at: "\(path).pbr.clearcoat")
            }
            if let an = p["anisotropy"] {
                let a = try object(an, "\(path).pbr.anisotropy", ["strength", "direction", "lightFollowsTilt"])
                m.anisotropy = try number(a, "strength", at: "\(path).pbr.anisotropy", 0, range: 0...1)
                m.anisotropyDirection = try number(a, "direction", at: "\(path).pbr.anisotropy", 0, range: -360...360)
                m.lightFollowsTilt = try bool(a, "lightFollowsTilt", at: "\(path).pbr.anisotropy", false)
            }
            if let ir = p["iridescence"] {
                let i = try object(ir, "\(path).pbr.iridescence", ["factor", "thickness"])
                m.iridescence = try number(i, "factor", at: "\(path).pbr.iridescence", 0, range: 0...1)
                if let t = i["thickness"] {
                    guard let a = t.arrayValue, a.count == 2, a.allSatisfy({ $0.numberValue != nil }) else {
                        throw fail("\(path).pbr.iridescence.thickness")
                    }
                }
            }
            if let d = p["dissolve"] { m.dissolve = try dissolve(d, "\(path).\(kindName).dissolve") }
            return m
        }
        let u = try object(o, "unlit", at: path, ["texture", "color", "blend", "opacity", "depthWrite", "sheen", "mipmaps", "dissolve"])
        var m = SceneMaterial(kind: .unlit)
        m.baseColorTexture = try textureRef(u, "texture", at: "\(path).unlit")
        if let c = u["color"] { m.baseColorFactor = try colorOrBinding(c, "\(path).unlit.color") }
        if let b = u["blend"] {
            guard let s = b.stringValue, ["normal", "add", "screen", "multiply"].contains(s) else { throw fail("\(path).unlit.blend") }
            m.blend = s
        }
        m.opacity = try number(u, "opacity", at: "\(path).unlit", 1, range: 0...1)
        m.depthWrite = try bool(u, "depthWrite", at: "\(path).unlit", true)
        m.mipmaps = try bool(u, "mipmaps", at: "\(path).unlit", true)
        if let sh = u["sheen"] {
            let so = try object(sh, "\(path).unlit.sheen", ["strength", "width", "turn"])
            m.sheen = [try number(so, "strength", at: "\(path).unlit.sheen", 0.12, range: 0...1),
                       try number(so, "width", at: "\(path).unlit.sheen", 0.018, range: 0.001...1),
                       try number(so, "turn", at: "\(path).unlit.sheen", 0.9, range: -4...4)]
        }
        if let d = u["dissolve"] { m.dissolve = try dissolve(d, "\(path).unlit.dissolve") }
        return m
    }

    // MARK: Nodes

    func node(_ json: SceneJSON, _ path: String, materials: [String: SceneMaterial]) throws -> SceneNodeDef {
        let o = try object(json, path, [
            "id", "primitive", "params", "position", "rotation", "scale", "opacity", "visible",
            "material", "materials", "impostor", "hit", "instances", "children", "deform", "lighting",
        ])
        let id = try string(o, "id", at: path)
        guard Self.isIdentifier(id), id != "root", id != "camera", !nodeIds.contains(id) else { throw fail("\(path).id") }
        nodeIds.insert(id)
        let primitive = try string(o, "primitive", at: path)
        guard let allowedParams = SceneParser.primitiveParams(primitive),
              let slots = SceneParser.primitiveSlots(primitive) else {
            throw fail("\(path).primitive", "unknownKey")
        }
        if primitive == "mesh" { try level2("mesh", "\(path).primitive") }
        let params = try object(o["params"] ?? .object([:]), "\(path).params", allowedParams)
        var skinBones: [String] = []
        if primitive == "mesh" { skinBones = try meshParams(params, "\(path).params") }
        for (key, value) in params where primitive != "mesh" {
            if key == "lid" {
                let lid = try object(value, "\(path).params.lid", ["height", "hinge"])
                _ = try number(lid, "height", at: "\(path).params.lid", 0.2, range: 0...10)
                if let h = lid["hinge"], !["back", "front", "left", "right"].contains(h.stringValue ?? "") {
                    throw fail("\(path).params.lid.hinge")
                }
            } else if key == "sealEdge" {
                _ = try color(value, "\(path).params.sealEdge")
            } else {
                _ = try number(value, "\(path).params.\(key)", range: 0...100)
            }
        }

        var scale = SceneVec3.one
        if let s = o["scale"] {
            if case .number(let n) = s, n.isFinite { scale = SceneVec3(n, n, n) } else { scale = try vec3(s, "\(path).scale", .one) }
        }

        var slotMaterials: [String: String] = [:]
        if let m = o["material"] {
            let mid = try materialRef(m, "\(path).material", materials: materials, synthetic: "\(id)#material")
            for slot in slots { slotMaterials[slot] = mid }
        }
        if let ms = o["materials"] {
            guard let mo = ms.objectValue else { throw fail("\(path).materials") }
            for (slot, m) in mo {
                guard slots.contains(slot) else { throw fail("\(path).materials.\(slot)", "unknownKey") }
                slotMaterials[slot] = try materialRef(m, "\(path).materials.\(slot)", materials: materials, synthetic: "\(id)#\(slot)")
            }
        }
        let impostor = try textureRef(o, "impostor", at: path)
        if (primitive == "pack.pillow" || primitive == "box") && impostor == nil { throw fail("\(path).impostor") }

        var instances: SceneInstances?
        if let i = o["instances"] {
            let io = try object(i, "\(path).instances", ["count", "forEachOffer", "layout"])
            var inst = SceneInstances(count: nil, forEachOffer: try bool(io, "forEachOffer", at: "\(path).instances", false))
            if let c = io["count"] { inst.count = Int(try number(c, "\(path).instances.count", range: 1...64)) }
            guard (inst.count != nil) != inst.forEachOffer else { throw fail("\(path).instances") }
            if let layout = io["layout"] {
                let lo = try object(layout, "\(path).instances.layout", ["ring"])
                let ring = try object(lo, "ring", at: "\(path).instances.layout", ["radius", "offsetVar", "shade"])
                if let sh = ring["shade"] {
                    let so = try object(sh, "\(path).instances.layout.ring.shade", ["min", "power"])
                    inst.ringShade = [try number(so, "min", at: "\(path).instances.layout.ring.shade", 0.3, range: 0...1),
                                      try number(so, "power", at: "\(path).instances.layout.ring.shade", 1, range: 0.1...8)]
                }
                inst.ringRadius = try number(ring, "radius", at: "\(path).instances.layout.ring", 1, range: 0...100)
                if let v = ring["offsetVar"] {
                    let name = try string(v, "\(path).instances.layout.ring.offsetVar")
                    guard varNames.contains(name) else { throw fail("\(path).instances.layout.ring.offsetVar") }
                    inst.ringOffsetVar = name
                }
            }
            instances = inst
        }
        var deform: SceneDeform?
        if let d = o["deform"] { deform = try self.deform(d, "\(path).deform", primitive: primitive) }
        var lighting: String?
        if let l = o["lighting"] {
            try level2("lightRig", "\(path).lighting")
            guard let v = l.stringValue, ["card", "pack", "unlit"].contains(v) else { throw fail("\(path).lighting") }
            lighting = v
        }
        let children = try (o["children"]?.arrayValue ?? []).enumerated().map {
            try node($0.element, "\(path).children[\($0.offset)]", materials: materials)
        }
        if o["children"] != nil, o["children"]?.arrayValue == nil { throw fail("\(path).children") }

        let def = SceneNodeDef(
            id: id, primitive: primitive, params: params,
            position: try vec3(o, "position", at: path, .zero),
            rotation: try vec3(o, "rotation", at: path, .zero),
            scale: scale, opacity: try number(o, "opacity", at: path, 1, range: 0...1),
            visible: try bool(o, "visible", at: path, true),
            materials: slotMaterials, impostor: impostor, hit: try bool(o, "hit", at: path, false),
            instances: instances, children: children, deform: deform, skinBones: skinBones, lighting: lighting)
        defsById[id] = def
        return def
    }

    func materialRef(_ json: SceneJSON, _ path: String, materials: [String: SceneMaterial], synthetic: String) throws -> String {
        if let id = json.stringValue {
            guard materials[id] != nil else { throw fail(path) }
            return id
        }
        inlineMaterials[synthetic] = try material(json, path)
        return synthetic
    }

    // MARK: Values

    func valueExpr(_ json: SceneJSON, _ path: String, allowKeep: Bool = false) throws -> SceneValueExpr {
        switch json {
        case .number(let n):
            guard n.isFinite else { throw fail(path) }
            return .number(n)
        case .bool(let b):
            return .number(b ? 1 : 0)
        case .array(let a):
            guard a.count == 3 else { throw fail(path) }
            return .vec(try a.enumerated().map { try valueExpr($0.element, "\(path)[\($0.offset)]") })
        case .string(let s):
            if s == "@" {
                guard allowKeep else { throw fail(path) }
                return .keep
            }
            if s.hasPrefix("#") { return .color(try color(json, path)) }
            if s.hasPrefix("$") {
                try checkRef(String(s.dropFirst()), path)
                return .ref(String(s.dropFirst()))
            }
            throw fail(path)
        default:
            throw fail(path)
        }
    }

    func checkRef(_ ref: String, _ path: String) throws {
        if varNames.contains(ref) || SceneParser.builtins.contains(ref) || ref == "tier" { return }
        if ref.hasPrefix("palettes.") {
            guard let parsed = ScenePaletteRef(ref), paletteNames.contains(parsed.name) else { throw fail(path) }
            if case .variable(let v) = parsed.index, !(varNames.contains(v) || SceneParser.builtins.contains(v)) {
                throw fail(path)
            }
            return
        }
        throw fail(path)
    }

    func ease(_ json: SceneJSON?, _ path: String) throws -> SceneEase? {
        guard let json else { return nil }
        if let s = json.stringValue {
            guard let e = SceneEase.named(s) else { throw fail(path) }
            return e
        }
        let o = try object(json, path, ["bezier", "spring", "backOut"])
        guard o.count == 1 else { throw fail(path) }
        if let b = o["bezier"] {
            guard let a = b.arrayValue, a.count == 4 else { throw fail(path) }
            let v = try a.enumerated().map { try number($0.element, "\(path).bezier[\($0.offset)]") }
            guard (0...1).contains(v[0]), (0...1).contains(v[2]) else { throw fail(path, "range") }
            return .bezier(v[0], v[1], v[2], v[3])
        }
        if let s = o["spring"] {
            let so = try object(s, "\(path).spring", ["response", "damping"])
            return .spring(
                response: try number(so, "response", at: "\(path).spring", range: 0.05...5),
                damping: try number(so, "damping", at: "\(path).spring", range: 0.05...1))
        }
        return .backOut(try number(o, "backOut", at: path, range: 0...4))
    }

    // MARK: Selectors and paths

    func checkSelector(_ raw: String, _ path: String) throws {
        guard let sel = SceneSelector(raw) else { throw fail(path) }
        for seg in sel.segments {
            if case .variable(let v) = seg.index, !(varNames.contains(v) || SceneParser.builtins.contains(v)) {
                throw fail(path)
            }
        }
        guard let first = sel.segments.first else { throw fail(path) }
        guard first.id == "root" || nodeIds.contains(first.id) else { throw fail(path) }
    }

    static let staticPaths: Set<String> = [
        "position", "position.x", "position.y", "position.z", "rotation", "rotation.x", "rotation.y", "rotation.z",
        "scale", "opacity", "visible", "camera.position", "camera.lookAt", "camera.fov", "camera.bloom",
    ]

    func checkPath(_ p: String, _ path: String) throws {
        if Self.staticPaths.contains(p) { return }
        if p.hasPrefix("var.") {
            guard varNames.contains(String(p.dropFirst(4))) else { throw fail(path) }
            return
        }
        let parts = p.split(separator: ".").map(String.init)
        if parts.count == 3, parts[0] == "material", ["color", "emission", "opacity"].contains(parts[2]) { return }
        if parts.count == 3, parts[0] == "material", ["dissolve", "uvOffset"].contains(parts[2]) { return try level2("materialFx", path) }
        if ["deform.progress", "deform.radius", "deform.angle"].contains(p) { return try level2("deform", path) }
        if parts.count == 2, parts[0] == "morph", Self.isIdentifier(parts[1]) { return try level2("morph", path) }
        throw fail(path, "unknownKey")
    }

    // MARK: Clips

    func clip(_ id: String, _ json: SceneJSON, _ path: String) throws -> SceneClip {
        let o = try object(json, path, ["duration", "timeScale", "loop", "tracks", "markers"])
        let duration = try number(o, "duration", at: path)
        guard duration > 0, duration <= 30 else { throw fail("\(path).duration", "range") }
        var timeScale = SceneValueExpr.number(1)
        if let ts = o["timeScale"] { timeScale = try valueExpr(ts, "\(path).timeScale") }
        guard let tracksJSON = o["tracks"]?.arrayValue else { throw fail("\(path).tracks") }
        let tracks = try tracksJSON.enumerated().map { (i, t) -> SceneTrack in
            let tp = "\(path).tracks[\(i)]"
            if t.objectValue?["ballistic"] != nil { return try ballisticTrack(t, tp, duration: duration) }
            let to = try object(t, tp, ["node", "path", "ease", "keys", "interp"])
            let node = try string(to, "node", at: tp)
            try checkSelector(node, "\(tp).node")
            let p = try string(to, "path", at: tp)
            try checkPath(p, "\(tp).path")
            try checkLevel2Target(p, node, "\(tp).path")
            var catmullRom = false
            if let i = to["interp"] {
                switch i.stringValue {
                case "linear": guard level >= 2 else { throw fail("\(tp).interp", "level") }
                case "catmullRom":
                    try level2("cameraPath", "\(tp).interp")
                    guard ["position", "rotation", "camera.position", "camera.lookAt"].contains(p) else { throw fail("\(tp).interp") }
                    catmullRom = true
                default: throw fail("\(tp).interp")
                }
            }
            guard let keysJSON = to["keys"]?.arrayValue, !keysJSON.isEmpty else { throw fail("\(tp).keys") }
            if catmullRom, keysJSON.count < 3 { throw fail("\(tp).keys") }
            var keys: [SceneKey] = []
            for (ki, k) in keysJSON.enumerated() {
                let kp = "\(tp).keys[\(ki)]"
                guard let ka = k.arrayValue, ka.count == 2 || ka.count == 3 else { throw fail(kp) }
                let t = try number(ka[0], "\(kp)[0]")
                guard t >= 0, t <= duration + 1e-9 else { throw fail(kp, "range") }
                if let last = keys.last, t <= last.t { throw fail(kp, "range") }
                let value = try keyValue(ka[1], path: p, "\(kp)[1]", allowKeep: !catmullRom)
                let e = ka.count == 3 ? try ease(ka[2], "\(kp)[2]") : nil
                keys.append(SceneKey(t: t, value: value, ease: e))
            }
            return SceneTrack(node: node, path: p, ease: try ease(to, "ease", at: tp) ?? .linear, keys: keys, catmullRom: catmullRom)
        }
        // One track per (node, path) in a clip; two would fight over the same value.
        var seen: Set<String> = []
        for (i, t) in tracks.enumerated() where !seen.insert("\(t.node)|\(t.path)").inserted {
            throw fail("\(path).tracks[\(i)]")
        }
        let markersJSON = o["markers"]?.arrayValue ?? []
        if o["markers"] != nil, o["markers"]?.arrayValue == nil { throw fail("\(path).markers") }
        let markers = try markersJSON.enumerated().map { (i, m) -> SceneMarker in
            let mp = "\(path).markers[\(i)]"
            let mo = try object(m, mp, ["t", "name", "do"])
            let t = try number(mo, "t", at: mp)
            guard t >= 0, t <= duration + 1e-9 else { throw fail("\(mp).t", "range") }
            var name: String?
            if let n = mo["name"] { name = try string(n, "\(mp).name") }
            return SceneMarker(t: t, name: name, actions: try actions(mo["do"] ?? .array([]), "\(mp).do"))
        }
        return SceneClip(
            id: id, duration: duration, timeScale: timeScale, loop: try bool(o, "loop", at: path, false),
            tracks: tracks, markers: markers)
    }

    // MARK: Actions

    func actions(_ json: SceneJSON, _ path: String) throws -> [SceneAction] {
        guard let a = json.arrayValue else { throw fail(path) }
        return try a.enumerated().map { try action($0.element, "\(path)[\($0.offset)]") }
    }

    func action(_ json: SceneJSON, _ path: String) throws -> SceneAction {
        guard let o = json.objectValue, let key = o.keys.sorted().first else { throw fail(path) }
        if key == "effect" || o["effect"] != nil {
            return .effect(try effect(json, path, whileItem: false))
        }
        if o["if"] != nil {
            let io = try object(json, path, ["if", "then", "else"])
            return .ifThen(
                try guardCondition(io["if"], "\(path).if"),
                try actions(io["then"] ?? .array([]), "\(path).then"),
                try actions(io["else"] ?? .array([]), "\(path).else"))
        }
        guard o.count == 1 else { throw fail(path, "unknownKey") }
        let value = o[key] ?? .null
        let p = "\(path).\(key)"
        switch key {
        case "play", "stop":
            let clip = try string(value, p)
            guard clipIds.contains(clip) else { throw fail(p) }
            return key == "play" ? .play(clip) : .stop(clip)
        case "set", "add", "mul", "min", "max":
            guard let vo = value.objectValue, !vo.isEmpty else { throw fail(p) }
            var entries: [(String, SceneValueExpr)] = []
            for name in vo.keys.sorted() {
                guard varNames.contains(name), let v = vo[name] else { throw fail("\(p).\(name)") }
                entries.append((name, try valueExpr(v, "\(p).\(name)")))
            }
            return .varOp(op: key, entries: entries)
        case "haptic":
            let h = try haptic(value, p)
            if case .texture = h { throw fail(p) }
            return .haptic(h)
        case "material":
            let mo = try object(value, p, ["node", "slot", "color", "texture"])
            let node = try string(mo, "node", at: p)
            try checkSelector(node, "\(p).node")
            let slot = try string(mo, "slot", at: p)
            let color = try mo["color"].map { try valueExpr($0, "\(p).color") }
            return .material(node: node, slot: slot, color: color, texture: try textureRef(mo, "texture", at: p))
        case "emit":
            guard let eo = value.objectValue, eo["type"]?.stringValue != nil else { throw fail(p) }
            return .emit(value)
        case "attach":
            try level2("attach", p)
            let ao = try object(value, p, ["node", "to", "keepWorld"])
            let node = try string(ao, "node", at: p)
            try checkSelector(node, "\(p).node")
            let to = try string(ao, "to", at: p)
            if to != "root" { try checkSelector(to, "\(p).to") }
            // Never onto itself or its own descendant: the parent chain would loop.
            if to != "root", let a = SceneSelector(node)?.segments.last?.id, let b = SceneSelector(to)?.segments.last?.id,
               a == b || isDescendant(b, of: a) {
                throw fail("\(p).to")
            }
            return .attach(node: node, to: to == "root" ? nil : to, keepWorld: try bool(ao, "keepWorld", at: p, true))
        case "handOff":
            let ho = try object(value, p, ["node", "to", "duration", "ease"])
            let node = try string(ho, "node", at: p)
            try checkSelector(node, "\(p).node")
            let to = try object(ho, "to", at: p, ["elementId"])
            return .handOff(
                node: node, elementId: try string(to, "elementId", at: "\(p).to"),
                duration: try number(ho, "duration", at: p, 0.5, range: 0...5),
                ease: try ease(ho, "ease", at: p) ?? .linear)
        default:
            throw fail(p, "unknownKey")
        }
    }

    func effect(_ json: SceneJSON, _ path: String, whileItem: Bool) throws -> SceneEffectSpec {
        let o = try object(json, path, ["effect", "node", "params"])
        let preset = try string(o, "effect", at: path)
        guard let allowed = whileItem ? SceneParser.whilePresets(preset) : SceneParser.oneShotPresets(preset) else { throw fail("\(path).effect", "unknownKey") }
        var node: String?
        if let n = o["node"] {
            node = try string(n, "\(path).node")
            try checkSelector(node ?? "", "\(path).node")
        }
        let params = try object(o["params"] ?? .object([:]), "\(path).params", allowed)
        for (key, value) in params {
            let pp = "\(path).params.\(key)"
            switch value {
            case .string(let s) where s.hasPrefix("$"): try checkRef(String(s.dropFirst()), pp)
            case .string(let s) where key == "progress":
                guard varNames.contains(s) else { throw fail(pp) }
            case .string(let s) where key == "color": _ = try color(.string(s), pp)
            case .string(let s) where key == "emitter":
                guard ["point", "edges", "ring"].contains(s) else { throw fail(pp) }
            case .string(let s) where key == "blend":
                guard ["alpha", "add"].contains(s) else { throw fail(pp) }
            case .string(let s) where key == "sprite":
                guard ["glow", "flare", "sparkle", "streak", "shard", "dot", "smoke", "sheen"].contains(s) else { throw fail(pp) }
            case .string(let s) where key == "origin":
                guard ["bottomRight", "bottomLeft", "topRight", "topLeft", "center"].contains(s) else { throw fail(pp) }
            case .number, .bool: break
            case .array(let items):
                for item in items {
                    switch item {
                    case .number: break
                    case .string(let s) where s.hasPrefix("$"): try checkRef(String(s.dropFirst()), pp)
                    case .string(let s): _ = try color(.string(s), pp)
                    default: throw fail(pp)
                    }
                }
            case .object(let mo) where key == "progress":
                _ = try mapRef(.object(mo), pp)
            default: throw fail(pp)
            }
        }
        return SceneEffectSpec(preset: preset, node: node, params: params)
    }

    func haptic(_ json: SceneJSON, _ path: String) throws -> SceneHaptic {
        if let s = json.stringValue {
            guard SceneParser.hapticKinds.contains(s) else { throw fail(path) }
            return .impact(kind: s, intensity: 1)
        }
        guard let o = json.objectValue, o.count == 1, let key = o.keys.first, let value = o[key] else { throw fail(path) }
        if key == "pattern" {
            guard let entries = value.arrayValue, !entries.isEmpty, entries.count <= 8 else { throw fail("\(path).pattern") }
            return .pattern(try entries.enumerated().map { (i, e) in
                let ep = "\(path).pattern[\(i)]"
                let eo = try object(e, ep, ["t", "kind", "intensity"])
                let kind = try string(eo, "kind", at: ep)
                guard SceneParser.hapticKinds.contains(kind) else { throw fail("\(ep).kind") }
                return (
                    t: try number(eo, "t", at: ep, range: 0...2), kind: kind,
                    intensity: try number(eo, "intensity", at: ep, 1, range: 0...1))
            })
        }
        if key == "texture" {
            let to = try object(value, "\(path).texture", ["intensity", "sharpness"])
            return .texture(
                intensity: try mapRef(to["intensity"], "\(path).texture.intensity"),
                sharpness: try number(to, "sharpness", at: "\(path).texture", 0.5, range: 0...1))
        }
        guard SceneParser.hapticKinds.contains(key) else { throw fail(path, "unknownKey") }
        return .impact(kind: key, intensity: try number(value, "\(path).\(key)", range: 0...1))
    }

    func mapRef(_ json: SceneJSON?, _ path: String) throws -> SceneMapRef {
        let o = try object(json, path, ["var", "map"])
        let v = try string(o, "var", at: path)
        guard varNames.contains(v) else { throw fail("\(path).var") }
        guard let m = o["map"]?.arrayValue, m.count == 4 else { throw fail("\(path).map") }
        return SceneMapRef(variable: v, map: try m.enumerated().map { try number($0.element, "\(path).map[\($0.offset)]") })
    }

    // MARK: Machine

    func machine(_ json: SceneJSON?) throws -> SceneMachine {
        let o = try object(json, "scene.machine", ["initial", "states", "on"])
        let initial = try string(o, "initial", at: "scene.machine")
        guard stateNames.contains(initial) else { throw fail("scene.machine.initial") }
        guard let so = o["states"]?.objectValue, !so.isEmpty else { throw fail("scene.machine.states") }
        var states: [String: SceneState] = [:]
        for (name, s) in so {
            let sp = "scene.machine.states.\(name)"
            let st = try object(s, sp, ["enter", "while", "on"])
            let whileItems = try (st["while"]?.arrayValue ?? []).enumerated().map { try whileItem($0.element, "\(sp).while[\($0.offset)]") }
            if st["while"] != nil, st["while"]?.arrayValue == nil { throw fail("\(sp).while") }
            states[name] = SceneState(
                name: name, enter: try actions(st["enter"] ?? .array([]), "\(sp).enter"),
                whileItems: whileItems, on: try onMap(st["on"], "\(sp).on"))
        }
        return SceneMachine(initial: initial, states: states, on: try onMap(o["on"], "scene.machine.on"))
    }

    func onMap(_ json: SceneJSON?, _ path: String) throws -> [String: [SceneTransition]] {
        guard let json else { return [:] }
        guard let o = json.objectValue else { throw fail(path) }
        var out: [String: [SceneTransition]] = [:]
        for (event, value) in o {
            let ep = "\(path).\(event)"
            try checkEvent(event, ep)
            let list = value.arrayValue ?? [value]
            out[event] = try list.enumerated().map { (i, t) in
                let tp = "\(ep)[\(i)]"
                let to = try object(t, tp, ["guard", "do", "to"])
                var target: String?
                if let s = to["to"] {
                    target = try string(s, "\(tp).to")
                    guard stateNames.contains(target ?? "") else { throw fail("\(tp).to") }
                }
                return SceneTransition(
                    guardCondition: try to["guard"].map { try guardCondition($0, "\(tp).guard") },
                    actions: try actions(to["do"] ?? .array([]), "\(tp).do"), to: target)
            }
        }
        return out
    }

    static let plainEvents: Set<String> = [
        "tap", "dragBegan", "dragEnded", "dragSnapped", "strokeBegan", "strokeTick", "strokeComplete",
        "strokeHealed", "pressBegan", "pressEnded",
    ]

    func checkEvent(_ event: String, _ path: String) throws {
        if Self.plainEvents.contains(event) { return }
        guard let colon = event.firstIndex(of: ":") else { throw fail(path, "unknownKey") }
        let kind = String(event[..<colon])
        let arg = String(event[event.index(after: colon)...])
        switch kind {
        case "tap": try checkSelector(arg, path)
        case "clipEnd": guard clipIds.contains(arg) else { throw fail(path) }
        case "marker", "sdui": guard !arg.isEmpty else { throw fail(path) }
        case "after": guard let s = Double(arg), s >= 0, s <= 600 else { throw fail(path) }
        default: throw fail(path, "unknownKey")
        }
    }

    func guardCondition(_ json: SceneJSON?, _ path: String) throws -> SceneGuard {
        guard let o = json?.objectValue else { throw fail(path) }
        if let all = o["all"] {
            guard o.count == 1, let a = all.arrayValue else { throw fail(path) }
            return .all(try a.enumerated().map { try guardCondition($0.element, "\(path).all[\($0.offset)]") })
        }
        if let any = o["any"] {
            guard o.count == 1, let a = any.arrayValue else { throw fail(path) }
            return .any(try a.enumerated().map { try guardCondition($0.element, "\(path).any[\($0.offset)]") })
        }
        if let not = o["not"] {
            guard o.count == 1 else { throw fail(path) }
            return .not(try guardCondition(not, "\(path).not"))
        }
        let ops: Set<String> = ["eq", "ne", "lt", "lte", "gt", "gte"]
        _ = try object(json, path, ops.union(["var"]))
        let v = try string(o, "var", at: path)
        guard varNames.contains(v) || SceneParser.builtins.contains(v) else { throw fail("\(path).var") }
        let present = o.keys.filter { ops.contains($0) }
        guard present.count == 1, let op = present.first, let value = o[op] else { throw fail(path) }
        return .compare(variable: v, op: op, value: try valueExpr(value, "\(path).\(op)"))
    }

    func whileItem(_ json: SceneJSON, _ path: String) throws -> SceneWhileItem {
        guard let o = json.objectValue else { throw fail(path) }
        if o["effect"] != nil { return .effect(try effect(json, path, whileItem: true)) }
        guard o.count == 1, let key = o.keys.first, let value = o[key] else { throw fail(path, "unknownKey") }
        let p = "\(path).\(key)"
        switch key {
        case "play":
            let clip = try string(value, p)
            guard clipIds.contains(clip) else { throw fail(p) }
            return .play(clip)
        case "haptic":
            return .haptic(try haptic(value, p))
        case "input":
            return .input(try input(value, p))
        case "driver":
            let d = try object(value, p, ["follow", "oscillate"])
            guard d.count == 1 else { throw fail(p) }
            if let f = d["follow"] {
                let fo = try object(f, "\(p).follow", ["var", "node", "path", "map"])
                let v = try string(fo, "var", at: "\(p).follow")
                guard varNames.contains(v) else { throw fail("\(p).follow.var") }
                let node = try string(fo, "node", at: "\(p).follow")
                try checkSelector(node, "\(p).follow.node")
                let path2 = try string(fo, "path", at: "\(p).follow")
                try checkPath(path2, "\(p).follow.path")
                try checkLevel2Target(path2, node, "\(p).follow.path")
                guard let m = fo["map"]?.arrayValue, m.count == 4 else { throw fail("\(p).follow.map") }
                return .driver(.follow(
                    variable: v, node: node, path: path2,
                    map: try m.enumerated().map { try number($0.element, "\(p).follow.map[\($0.offset)]") }))
            }
            let oo = try object(d, "oscillate", at: p, ["node", "path", "amplitude", "period"])
            let node = try string(oo, "node", at: "\(p).oscillate")
            try checkSelector(node, "\(p).oscillate.node")
            let path2 = try string(oo, "path", at: "\(p).oscillate")
            try checkPath(path2, "\(p).oscillate.path")
            try checkLevel2Target(path2, node, "\(p).oscillate.path")
            return .driver(.oscillate(
                node: node, path: path2, amplitude: try number(oo, "amplitude", at: "\(p).oscillate"),
                period: try number(oo, "period", at: "\(p).oscillate", range: 0.01...600)))
        default:
            throw fail(p, "unknownKey")
        }
    }

    func input(_ json: SceneJSON, _ path: String) throws -> SceneInputSpec {
        let o = try object(json, path, ["tap", "drag", "stroke", "press", "tilt"])
        guard o.count == 1, let key = o.keys.first, let value = o[key] else { throw fail(path) }
        let p = "\(path).\(key)"
        switch key {
        case "tap":
            _ = try object(value, p, [])
            return .tap
        case "drag":
            let d = try object(value, p, ["var", "axis", "scale", "snap"])
            let v = try string(d, "var", at: p)
            guard varNames.contains(v) else { throw fail("\(p).var") }
            let axis = d["axis"]?.stringValue ?? "x"
            guard ["x", "y"].contains(axis) else { throw fail("\(p).axis") }
            var step = 0.0, ease = SceneEase.enter, duration = 0.35, maxFling = 6.0
            if let s = d["snap"] {
                let so = try object(s, "\(p).snap", ["step", "ease", "duration", "maxFling"])
                step = try number(so, "step", at: "\(p).snap", 1, range: 0...1000)
                ease = try self.ease(so["ease"], "\(p).snap.ease") ?? .enter
                duration = try number(so, "duration", at: "\(p).snap", 0.35, range: 0...5)
                maxFling = try number(so, "maxFling", at: "\(p).snap", 6, range: 0...1000)
            }
            return .drag(
                variable: v, axis: axis, scale: try number(d, "scale", at: p, 1),
                snapStep: step, snapEase: ease, snapDuration: duration, maxFling: maxFling)
        case "stroke":
            let s = try object(value, p, ["node", "from", "to", "var", "completeAt", "tickStep"])
            let node = try string(s, "node", at: p)
            try checkSelector(node, "\(p).node")
            func uv(_ j: SceneJSON?, _ jp: String) throws -> (Double, Double) {
                guard let a = j?.arrayValue, a.count == 2, let u = a[0].numberValue, let v = a[1].numberValue else { throw fail(jp) }
                return (u, v)
            }
            let v = try string(s, "var", at: p)
            guard varNames.contains(v) else { throw fail("\(p).var") }
            return .stroke(
                node: node, from: try uv(s["from"], "\(p).from"), to: try uv(s["to"], "\(p).to"), variable: v,
                completeAt: try number(s, "completeAt", at: p, 0.7, range: 0...1),
                tickStep: try number(s, "tickStep", at: p, 0.1, range: 0.01...1))
        case "press":
            let pr = try object(value, p, ["var"])
            let v = try string(pr, "var", at: p)
            guard varNames.contains(v) else { throw fail("\(p).var") }
            return .press(variable: v)
        default:
            let t = try object(value, p, ["maxDegrees"])
            return .tilt(maxDegrees: try number(t, "maxDegrees", at: p, 12, range: 1...90))
        }
    }
}

// MARK: - Level 2 (level 2)

extension Builder {
    /// `camera.target`, `camera.follow`, `camera.distance` (§5). Their nodes are checked once every node is known.
    func cameraConstraints(_ co: [String: SceneJSON], into camera: inout SceneCamera) throws {
        if let t = co["target"] {
            try level2("cameraPath", "scene.camera.target")
            let to = try object(t, "scene.camera.target", ["node", "offset"])
            camera.target = (try string(to, "node", at: "scene.camera.target"), try vec3(to, "offset", at: "scene.camera.target", .zero))
            if co["lookAt"] != nil { throw fail("scene.camera.lookAt") }
        }
        if let f = co["follow"] {
            try level2("cameraPath", "scene.camera.follow")
            let fo = try object(f, "scene.camera.follow", ["node", "offset", "lag"])
            guard fo["offset"] != nil else { throw fail("scene.camera.follow.offset") }
            camera.follow = (try string(fo, "node", at: "scene.camera.follow"), try vec3(fo, "offset", at: "scene.camera.follow", .zero),
                             try number(fo, "lag", at: "scene.camera.follow", 0, range: 0...2))
        }
        if let d = co["distance"] {
            try level2("cameraPath", "scene.camera.distance")
            guard let a = d.arrayValue, a.count == 2 else { throw fail("scene.camera.distance") }
            let lo = try number(a[0], "scene.camera.distance[0]"), hi = try number(a[1], "scene.camera.distance[1]")
            guard lo > 0, hi <= 100, lo <= hi else { throw fail("scene.camera.distance", "range") }
            camera.distance = (lo, hi)
        }
    }

    func checkCameraNodes(_ camera: SceneCamera) throws {
        if let t = camera.target { try checkSelector(t.node, "scene.camera.target.node") }
        if let f = camera.follow { try checkSelector(f.node, "scene.camera.follow.node") }
    }

    /// A target sets where the camera looks and a follow where it is, so a track on the same value would fight it.
    func checkCameraTracks(_ camera: SceneCamera, _ clips: [String: SceneClip]) throws {
        for (id, clip) in clips {
            for (i, t) in clip.tracks.enumerated() {
                if camera.target != nil, t.path == "camera.lookAt" { throw fail("scene.clips.\(id).tracks[\(i)].path") }
                if camera.follow != nil, t.path == "camera.position" { throw fail("scene.clips.\(id).tracks[\(i)].path") }
            }
        }
    }

    /// `scene.meshes` (§3): content-addressed files whose counts the SDK re-checks against the file before drawing.
    func meshAssets(_ json: SceneJSON) throws -> [String: SceneMeshAsset] {
        guard let mo = json.objectValue, mo.count <= SceneParser.meshCaps.meshes else { throw fail("scene.meshes") }
        var out: [String: SceneMeshAsset] = [:]
        for (id, m) in mo {
            let mp = "scene.meshes.\(id)"
            guard Self.isIdentifier(id) else { throw fail(mp) }
            let o = try object(m, mp, ["url", "bytes", "sha256", "parts"])
            let url = try string(o, "url", at: mp)
            guard url.hasPrefix("https://") || (allowFixtureURLs && url.hasPrefix("fixture://")) else { throw fail("\(mp).url") }
            let bytes = try number(o, "bytes", at: mp, range: 1...Double(SceneParser.meshCaps.bytesEach))
            guard bytes.rounded(.down) == bytes else { throw fail("\(mp).bytes", "range") }
            let sha = try string(o, "sha256", at: mp)
            guard sha.count == 64, sha.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else { throw fail("\(mp).sha256") }
            guard let po = o["parts"]?.objectValue, (1...SceneParser.meshCaps.parts).contains(po.count) else { throw fail("\(mp).parts") }
            var parts: [String: SceneMeshPart] = [:]
            for (name, part) in po {
                let pp = "\(mp).parts.\(name)"
                guard Self.isIdentifier(name) else { throw fail(pp) }
                let pj = try object(part, pp, ["vertices", "triangles", "joints", "morphs"])
                func count(_ key: String, _ range: ClosedRange<Double>) throws -> Int {
                    let n = try number(pj, key, at: pp, range: range)
                    guard n.rounded(.down) == n else { throw fail("\(pp).\(key)", "range") }
                    return Int(n)
                }
                let v = try count("vertices", 3...Double(SceneParser.meshCaps.verticesPerPart))
                let t = try count("triangles", 1...Double(SceneParser.meshCaps.trianglesPerPart))
                let joints = pj["joints"] == nil ? nil : try count("joints", 1...Double(SceneParser.meshCaps.joints))
                var morphs: [String] = []
                if let ms = pj["morphs"] {
                    guard let a = ms.arrayValue, (1...SceneParser.meshCaps.morphs).contains(a.count) else { throw fail("\(pp).morphs") }
                    morphs = try a.enumerated().map { i, n in
                        guard let name = n.stringValue, Self.isIdentifier(name) else { throw fail("\(pp).morphs[\(i)]") }
                        return name
                    }
                    guard Set(morphs).count == morphs.count else { throw fail("\(pp).morphs") }
                }
                parts[name] = SceneMeshPart(vertices: v, triangles: t, joints: joints, morphs: morphs)
            }
            out[id] = SceneMeshAsset(url: url, bytes: Int(bytes), sha256: sha, parts: parts)
        }
        return out
    }

    /// A `mesh` node's params: the mesh and part it draws, and its skin's bones (checked once every node is known).
    func meshParams(_ params: [String: SceneJSON], _ path: String) throws -> [String] {
        let mesh = try string(params, "mesh", at: path)
        let partName = try string(params, "part", at: path)
        guard let asset = meshes[mesh] else { throw fail("\(path).mesh") }
        guard let part = asset.parts[partName] else { throw fail("\(path).part") }
        guard let skin = params["skin"] else { return [] }
        let so = try object(skin, "\(path).skin", ["bones"])
        guard let joints = part.joints, let list = so["bones"]?.arrayValue, list.count == joints else { throw fail("\(path).skin.bones") }
        return try list.enumerated().map { i, b in
            let sel = try string(b, "\(path).skin.bones[\(i)]")
            deferredSelectors.append((sel, "\(path).skin.bones[\(i)]"))
            return sel
        }
    }

    /// Every bone is a group node, never instanced without an index, and never scaled per axis (normals skin with the
    /// same matrices).
    func checkBones(_ def: SceneNodeDef) throws {
        // Bones resolve once per scene, so instanced copies would all follow one bone set (the validator's rule too).
        if def.instances != nil || defsById.values.contains(where: { $0.instances != nil && isDescendant(def.id, of: $0.id) }) {
            throw fail("\(def.id).params.skin")
        }
        for (i, sel) in def.skinBones.enumerated() {
            let path = "\(def.id).params.skin.bones[\(i)]"
            guard let segments = SceneSelector(sel)?.segments, let bone = segments.last.flatMap({ defsById[$0.id] }) else { throw fail(path) }
            guard bone.primitive == "group", !needsIndex(segments) else { throw fail(path) }
            if bone.scale.x != bone.scale.y || bone.scale.y != bone.scale.z { throw fail(path) }
        }
    }

    /// The cap counts drawn vertices, part times copies: every instance is posed on its own (the validator's rule).
    func checkDrawnVertices(_ nodes: [SceneNodeDef], offerLimit: Int) throws {
        var drawn = 0
        func walk(_ list: [SceneNodeDef], copies: Int) {
            for def in list {
                let count = def.instances.map { $0.forEachOffer ? offerLimit : ($0.count ?? 1) } ?? 1
                if def.primitive == "mesh", let mesh = def.params["mesh"]?.stringValue, let part = def.params["part"]?.stringValue {
                    drawn += (meshes[mesh]?.parts[part]?.vertices ?? 0) * copies * count
                }
                walk(def.children, copies: copies * count)
            }
        }
        walk(nodes, copies: 1)
        guard drawn <= SceneParser.meshCaps.verticesPerScene else { throw fail("scene.meshes", "range") }
    }

    /// True when a selector passes through an instanced node without naming one instance.
    func needsIndex(_ segments: [SceneSelector.Segment]) -> Bool {
        segments.contains { seg in
            if case .all = seg.index { return defsById[seg.id]?.instances != nil }
            return false
        }
    }

    func isDescendant(_ id: String, of ancestor: String) -> Bool {
        guard let def = defsById[ancestor] else { return false }
        func walk(_ d: SceneNodeDef) -> Bool { d.children.contains { $0.id == id || walk($0) } }
        return walk(def)
    }

    /// `node.deform` (§4): a bend has an angle; a peel or curl a radius and an edge; segments only on a plane.
    func deform(_ json: SceneJSON, _ path: String, primitive: String) throws -> SceneDeform {
        try level2("deform", path)
        guard primitive == "plane" || primitive == "mesh" else { throw fail(path) }
        let o = try object(json, path, ["kind", "axis", "edge", "angle", "radius", "progress", "segments"])
        guard let kind = o["kind"]?.stringValue.flatMap(SceneDeform.Kind.init(rawValue:)) else { throw fail("\(path).kind") }
        guard let axis = o["axis"]?.stringValue, axis == "x" || axis == "y" else { throw fail("\(path).axis") }
        var d = SceneDeform(kind: kind, axis: axis == "x" ? 0 : 1)
        if kind == .bend {
            guard o["angle"] != nil, o["radius"] == nil, o["edge"] == nil else { throw fail(path) }
            d.angle = try number(o, "angle", at: path, range: -360...360)
        } else {
            guard o["angle"] == nil, let edge = o["edge"]?.stringValue, edge == "min" || edge == "max", o["radius"] != nil else { throw fail(path) }
            d.fromMax = edge == "max"
            d.radius = try number(o, "radius", at: path, range: 0...5)
            guard d.radius > 0 else { throw fail("\(path).radius", "range") }
        }
        d.progress = try number(o, "progress", at: path, 0, range: 0...1)
        if let seg = o["segments"] {
            guard primitive == "plane" else { throw fail("\(path).segments") }
            let n = try number(seg, "\(path).segments", range: 2...64)
            guard n.rounded(.down) == n else { throw fail("\(path).segments", "range") }
            d.segments = Int(n)
        }
        return d
    }

    /// A material's `dissolve` (§8): the noise texture it thresholds, and its glowing edge.
    func dissolve(_ json: SceneJSON, _ path: String) throws -> SceneDissolve {
        try level2("materialFx", path)
        let o = try object(json, path, ["noise", "progress", "edgeColor", "edgeWidth", "edgeIntensity"])
        guard let noise = try textureRef(o, "noise", at: path) else { throw fail("\(path).noise") }
        var d = SceneDissolve(noise: noise)
        d.progress = try number(o, "progress", at: path, 0, range: 0...1)
        if let c = o["edgeColor"] { d.edgeColor = try color(c, "\(path).edgeColor") }
        d.edgeWidth = try number(o, "edgeWidth", at: path, 0.05, range: 0...0.5)
        d.edgeIntensity = try number(o, "edgeIntensity", at: path, 1, range: 0...8)
        return d
    }

    /// A track with `ballistic` instead of keys (§7).
    func ballisticTrack(_ json: SceneJSON, _ tp: String, duration: Double) throws -> SceneTrack {
        try level2("ballistic", "\(tp).ballistic")
        let to = try object(json, tp, ["node", "path", "ballistic", "from", "until", "ease"])
        guard to["ease"] == nil else { throw fail("\(tp).ease", "unknownKey") }
        let node = try string(to, "node", at: tp)
        try checkSelector(node, "\(tp).node")
        let p = try string(to, "path", at: tp)
        guard p == "position" || p == "rotation" else { throw fail("\(tp).path") }
        let bp = "\(tp).ballistic"
        let bo = try object(to, "ballistic", at: tp, ["velocity", "gravity", "drag"])
        guard bo["velocity"] != nil else { throw fail("\(bp).velocity") }
        let limit = p == "position" ? 100.0 : 7200
        let velocity = try vec3(bo, "velocity", at: bp, .zero)
        guard [velocity.x, velocity.y, velocity.z].allSatisfy({ abs($0) <= limit }) else { throw fail("\(bp).velocity", "range") }
        if p == "rotation", bo["gravity"] != nil { throw fail("\(bp).gravity") }
        let gravity = try vec3(bo, "gravity", at: bp, .zero)
        guard [gravity.x, gravity.y, gravity.z].allSatisfy({ abs($0) <= 100 }) else { throw fail("\(bp).gravity", "range") }
        let drag = try number(bo, "drag", at: bp, 0, range: 0...20)
        // 0, or at least 0.01: a smaller drag loses digits to g/k.
        guard drag == 0 || drag >= 0.01 else { throw fail("\(bp).drag", "range") }
        let from = try number(to, "from", at: tp, 0, range: 0...duration)
        let until = try to["until"].map { _ in try number(to, "until", at: tp, range: 0...duration) }
        if let until, until <= from { throw fail("\(tp).until", "range") }
        return SceneTrack(node: node, path: p, ease: .linear, keys: [],
                          ballistic: SceneBallistic(velocity: velocity, gravity: gravity, drag: drag, from: from, until: until))
    }

    /// A key's value. Level 2 paths are range-checked as their static keys are; `uvOffset` is a `[u, v]` pair, carried as
    /// a vector with z = 0.
    func keyValue(_ json: SceneJSON, path p: String, _ kp: String, allowKeep: Bool) throws -> SceneValueExpr {
        if p.hasSuffix(".uvOffset") {
            if allowKeep, json.stringValue == "@" { return .keep }
            guard let a = json.arrayValue, a.count == 2 else { throw fail(kp) }
            let u = try number(a[0], "\(kp)[0]", range: -10...10), v = try number(a[1], "\(kp)[1]", range: -10...10)
            return .vec([.number(u), .number(v), .number(0)])
        }
        let value = try valueExpr(json, kp, allowKeep: allowKeep)
        let ranges: [String: ClosedRange<Double>] = ["deform.progress": 0...1, "deform.radius": 0...5, "deform.angle": -360...360]
        let range = ranges[p] ?? (p.hasPrefix("morph.") || p.hasSuffix(".dissolve") ? 0...1 : nil)
        if let range, case .number(let n) = value {
            guard range.contains(n), p != "deform.radius" || n > 0 else { throw fail(kp, "range") }
        }
        return value
    }

    /// A level 2 path names something its node has: a deform of the right kind, a declared morph, a dissolving material.
    func checkLevel2Target(_ p: String, _ selector: String, _ path: String) throws {
        // uvOffset scrolls whatever the slot shows, so like color and opacity it names no particular material.
        guard p.hasPrefix("deform.") || p.hasPrefix("morph.") || p.hasSuffix(".dissolve") else { return }
        guard let def = SceneSelector(selector)?.segments.last.flatMap({ defsById[$0.id] }) else { throw fail(path) }
        if p.hasPrefix("deform.") {
            guard let d = def.deform else { throw fail(path) }
            if p == "deform.angle", d.kind != .bend { throw fail(path) }
            if p == "deform.radius", d.kind == .bend { throw fail(path) }
        } else if p.hasPrefix("morph.") {
            let name = String(p.dropFirst("morph.".count))
            guard def.primitive == "mesh", let mesh = def.params["mesh"]?.stringValue, let part = def.params["part"]?.stringValue,
                  meshes[mesh]?.parts[part]?.morphs.contains(name) == true else { throw fail(path) }
        } else {
            let slot = p.split(separator: ".").map(String.init)[1]
            guard let mid = def.materials[slot], materialsById[mid]?.dissolve != nil else { throw fail(path) }
        }
    }
}

