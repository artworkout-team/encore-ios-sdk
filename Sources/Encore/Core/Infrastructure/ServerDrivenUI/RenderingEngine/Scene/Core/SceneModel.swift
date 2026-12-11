// The decoded `scene` vocabulary (scene-v1). Pure value types: no SceneKit or UIKit, so the
// same model drives the headless harness, the SceneKit renderer and the parity tests.

import Foundation

/// A whole scene document, already validated by `SceneParser`.
struct SceneModel: Sendable {
    var id: String
    var level: Int
    var persistKey: String?
    var offerLimit: Int
    var bestLast: Bool
    var loadMinSeconds: Double
    var budget: SceneBudget
    var camera: SceneCamera
    var environment: SceneEnvironment
    var palettes: [String: [SceneColor]]
    var vars: [String: Double]
    var textures: [String: SceneTexture]
    var materials: [String: SceneMaterial]
    var nodes: [SceneNodeDef]
    var clips: [String: SceneClip]
    var machine: SceneMachine
    var a11y: SceneA11y?
    /// §25.7 (proposed): the effect presets' named sprites (`glow`, `flare`, `sparkle`, ...), each a texture id.
    var sprites: [String: String] = [:]
    /// §25.17 (proposed, `load.poster: "cached"`): the host shows its last settled frame, kept across launches, until
    /// the scene draws, so a first-screen scene is never an empty slot.
    var cachedPoster = false
    /// A digest of the canonical source JSON, set by the parser: two models with one fingerprint are the same
    /// scene (keys memos without comparing whole models).
    var fingerprint: Data = Data()
    /// Capabilities the scene needs to be served, and those it draws best-effort (amendment 4).
    var requires: [String] = []
    var bestEffort: [String] = []
    /// Level 2 (`mesh`): server-converted geometry files, by id.
    var meshes: [String: SceneMeshAsset] = [:]
}

// MARK: - Level 2 (level 2)

/// A `.emesh` file (level 2 §3): fetched like a texture, checked against its descriptor before it draws.
struct SceneMeshAsset: Sendable, Equatable {
    var url: String
    var bytes: Int
    var sha256: String
    var parts: [String: SceneMeshPart]
}

/// A part's counts as the conversion tool wrote them; the file must match them exactly.
struct SceneMeshPart: Sendable, Equatable {
    var vertices: Int
    var triangles: Int
    var joints: Int?
    var morphs: [String]
}

/// A closed-form bend, peel or curl of a plane or mesh part (level 2 §4). `progress`, `radius` and `angle` are
/// the authored rest values; `deform.*` tracks override them.
struct SceneDeform: Sendable, Equatable {
    enum Kind: String, Sendable { case bend, peel, curl }
    var kind: Kind
    /// 0 for x, 1 for y: the direction the surface bends along.
    var axis: Int
    /// Peel and curl: the max edge lifts first (else the min edge).
    var fromMax: Bool = false
    var angle: Double = 0
    var radius: Double = 0.05
    var progress: Double = 0
    /// A plane's grid rows along `axis`.
    var segments: Int = 24
}

/// A track's flight in closed form (level 2 §7), from the value the path holds at `from`.
struct SceneBallistic: Sendable {
    var velocity: SceneVec3
    var gravity: SceneVec3
    var drag: Double
    var from: Double
    /// nil: the clip's duration.
    var until: Double?
}

/// A material's noise-threshold dissolve with a glowing edge (level 2 §8).
struct SceneDissolve: Sendable, Equatable {
    var noise: String
    var progress: Double = 0
    var edgeColor: SceneColor = SceneColor(r: 1, g: 1, b: 1, a: 1)
    var edgeWidth: Double = 0.05
    var edgeIntensity: Double = 1
}

struct SceneBudget: Sendable, Equatable {
    var particles: Int = 400
    var nodes: Int = 200
    var textureMB: Int = 48
    /// §25.1: the sum of every url texture's declared `bytes`, in KB (1.5 MB unless review raised it).
    var downloadKB: Int = 1536
    /// Amendment 1: a device with less total memory than this draws the variant's `ui.fallback` (`low_ram`).
    var minDeviceRamMB: Int = 3072
}

struct SceneCamera: Sendable {
    var fov: Double = 38
    var position: SceneVec3 = SceneVec3(0, 0, 4)
    var lookAt: SceneVec3 = SceneVec3(0, 0, 0)
    var fit: String = "width"
    var bloom: Double = 0
    /// Level 2 §5: look at a node (overrides `lookAt`), follow a node, keep a distance range.
    var target: (node: String, offset: SceneVec3)?
    var follow: (node: String, offset: SceneVec3, lag: Double)?
    var distance: (min: Double, max: Double)?
    /// §25.12 (proposed): the lens's post, opt-in: vignette `[intensity, power]`, ambient occlusion
    /// `[intensity, radius, bias]`.
    var vignette: [Double]?
    var ambientOcclusion: [Double]?
}

struct SceneEnvironment: Sendable, Equatable {
    var preset: String = "none"
    var intensity: Double = 1
    /// §25.1: the reflection environment, a `url` texture of six cube faces stacked (+x, -x, +y, -y, +z, -z),
    /// linear; its values are multiplied by `scale` (so a 16-bit asset carries radiance past white).
    var texture: String?
    var scale: Double = 1
    /// §25.15 (proposed): `clear` lets the 2D layer behind the scene show through (a stage drawn by the variant).
    var clearBackground = false
    /// §23.1: a twinkling starfield behind every beat, or nil.
    var stars: SceneStars?
}

struct SceneStars: Sendable, Equatable {
    /// Stars born per second, across a 12 x 9 x 4 volume behind the stage.
    var rate: Double = 40
    /// Each star's life in seconds; it fades in and out twice over it.
    var life: Double = 6
    /// Star diameter in scene units.
    var size: Double = 0.02
    var opacity: Double = 0.8
}

// MARK: - Values

struct SceneVec3: Sendable, Equatable {
    var x: Double
    var y: Double
    var z: Double
    init(_ x: Double, _ y: Double, _ z: Double) { self.x = x; self.y = y; self.z = z }
    static let zero = SceneVec3(0, 0, 0)
    static let one = SceneVec3(1, 1, 1)
    subscript(i: Int) -> Double {
        get { i == 0 ? x : (i == 1 ? y : z) }
        set { if i == 0 { x = newValue } else if i == 1 { y = newValue } else { z = newValue } }
    }
}

/// sRGB colour, channels 0..1. Interpolated per channel, linearly in sRGB (§1).
struct SceneColor: Sendable, Equatable {
    var r: Double
    var g: Double
    var b: Double
    var a: Double

    static let white = SceneColor(r: 1, g: 1, b: 1, a: 1)

    /// `#RRGGBB` or `#RRGGBBAA`.
    static func hex(_ raw: String) -> SceneColor? {
        guard raw.hasPrefix("#") else { return nil }
        let digits = String(raw.dropFirst())
        guard digits.count == 6 || digits.count == 8, let value = UInt64(digits, radix: 16) else { return nil }
        if digits.count == 6 {
            return SceneColor(
                r: Double((value >> 16) & 0xFF) / 255, g: Double((value >> 8) & 0xFF) / 255,
                b: Double(value & 0xFF) / 255, a: 1)
        }
        return SceneColor(
            r: Double((value >> 24) & 0xFF) / 255, g: Double((value >> 16) & 0xFF) / 255,
            b: Double((value >> 8) & 0xFF) / 255, a: Double(value & 0xFF) / 255)
    }
}

/// An authored value that may still hold a reference (`$name`, palette refs, bindings) or `@`.
indirect enum SceneValueExpr: Sendable, Equatable {
    case number(Double)
    case vec([SceneValueExpr])
    case color(SceneColor)
    case ref(String)
    case keep
    case text(String)
}

/// A resolved runtime value.
enum SceneValue: Sendable, Equatable {
    case number(Double)
    case vec(SceneVec3)
    case color(SceneColor)
    case text(String)

    var number: Double? {
        if case .number(let n) = self { return n }
        return nil
    }
}

// MARK: - Assets

/// A texture (§25.1): a `url` asset, or an `element` (an SDUI subtree drawn per offer, §25.5).
struct SceneTexture: Sendable, Equatable {
    var url: String?
    /// The declared size of a `url` texture: a download larger than this is refused (§16.8).
    var bytes: Int?
    /// `linear` for normal, roughness, metalness and occlusion maps: the bytes are used as they are.
    var colorSpace: String = "srgb"
    /// An SDUI element drawn with each card's offer bindings, at `size` points times `scale`.
    var element: SceneJSON?
    var size: [Double]?
    var scale: Double = 3
    /// §25.2: a colour, `$tier` or an offer binding, applied by `tintMode`.
    var tint: SceneJSON?
    var tintMode: String = "multiply"
    /// §25.2 (refined): `tintMode: "select"` shows the variant texture whose key is the slot's tint colour,
    /// untinted (a per-colour asset where no blend reproduces the art), else the texture tinted by multiply.
    var variants: [String: String] = [:]
    /// §25.5 (refined): extra values an `element` reads (`valueKey`, colour bindings), per card: a literal, a
    /// `$` reference resolved for the card (`$tier`), or an array read at the card's rank.
    var values: [String: SceneJSON] = [:]
}

struct SceneMaterial: Sendable, Equatable {
    /// `foil` (§25.4) is a pbr material drawn with the printed-foil look: toothed crimps and a film streak.
    enum Kind: Sendable, Equatable { case pbr, unlit, foil }
    var kind: Kind
    var baseColorTexture: String?
    var baseColorFactor: SceneColor?
    var metallic: Double = 0
    var roughness: Double = 0.5
    var normalTexture: String?
    var occlusionTexture: String?
    var roughnessTexture: String?
    var metalnessTexture: String?
    var clearcoatNormalTexture: String?
    var clearcoatRoughnessTexture: String?
    var emissive: SceneColor?
    var clearcoat: Double = 0
    var clearcoatRoughness: Double = 0
    var anisotropy: Double = 0
    var anisotropyDirection: Double = 0
    var lightFollowsTilt = false
    var iridescence: Double = 0
    var blend: String = "normal"
    /// §25.11 (proposed): an unlit print's diagonal sheen, `[strength, width, turn]`: a soft band added across
    /// the surface that slides as the surface turns (v1's card backs).
    var sheen: [Double]?
    /// §25.18 (proposed): `mipmaps: false` samples the art at its own resolution, unfiltered across mip levels (a
    /// print seen near its native size stays as crisp as the reference's default-sampled materials).
    var mipmaps = true
    var opacity: Double = 1
    var depthWrite = true
    /// Level 2 §8 (`materialFx`).
    var dissolve: SceneDissolve?
}

// MARK: - Nodes

struct SceneNodeDef: Sendable {
    var id: String
    var primitive: String
    var params: [String: SceneJSON]
    var position: SceneVec3
    var rotation: SceneVec3
    var scale: SceneVec3
    var opacity: Double
    var visible: Bool
    /// Slot name → material id. Inline materials are registered under a synthetic id by the parser.
    var materials: [String: String]
    var impostor: String?
    var hit: Bool
    var instances: SceneInstances?
    var children: [SceneNodeDef]
    /// Level 2 §4 (`deform`).
    var deform: SceneDeform?
    /// A `mesh` node's skin: its bones' selectors, one per joint (level 2 §3.2).
    var skinBones: [String] = []
    /// `lightRig`: `card`, `pack` or `unlit`; nil draws the primitive's own rig.
    var lighting: String?

    func number(_ key: String, _ fallback: Double) -> Double {
        params[key]?.numberValue ?? fallback
    }
}

struct SceneInstances: Sendable, Equatable {
    var count: Int?
    var forEachOffer: Bool
    var ringRadius: Double?
    var ringOffsetVar: String?
    /// §25.13 (proposed): each instance's light falls off toward the back of the ring, `[min, power]`: its
    /// materials are multiplied by `min + (1 - min) * depth^power`, depth 1 in front and 0 behind.
    var ringShade: [Double]?
}

// MARK: - Clips

struct SceneKey: Sendable, Equatable {
    var t: Double
    var value: SceneValueExpr
    var ease: SceneEase?
}

struct SceneTrack: Sendable {
    var node: String
    var path: String
    var ease: SceneEase
    var keys: [SceneKey]
    /// Level 2 §5: a uniform Catmull-Rom through the keys instead of straight segments.
    var catmullRom = false
    /// Level 2 §7: a closed-form flight instead of keys.
    var ballistic: SceneBallistic?
}

struct SceneMarker: Sendable {
    var t: Double
    var name: String?
    var actions: [SceneAction]
}

struct SceneClip: Sendable {
    var id: String
    var duration: Double
    var timeScale: SceneValueExpr
    var loop: Bool
    var tracks: [SceneTrack]
    var markers: [SceneMarker]
}

// MARK: - Machine

indirect enum SceneGuard: Sendable {
    case compare(variable: String, op: String, value: SceneValueExpr)
    case all([SceneGuard])
    case any([SceneGuard])
    case not(SceneGuard)
}

struct SceneTransition: Sendable {
    var guardCondition: SceneGuard?
    var actions: [SceneAction]
    var to: String?
}

struct SceneMapRef: Sendable, Equatable {
    var variable: String
    var map: [Double]
}

enum SceneHaptic: Sendable, Equatable {
    case impact(kind: String, intensity: Double)
    case pattern([(t: Double, kind: String, intensity: Double)])
    case texture(intensity: SceneMapRef, sharpness: Double)

    static func == (lhs: SceneHaptic, rhs: SceneHaptic) -> Bool {
        switch (lhs, rhs) {
        case let (.impact(a, b), .impact(c, d)): return a == c && b == d
        case let (.texture(a, b), .texture(c, d)): return a == c && b == d
        case let (.pattern(a), .pattern(b)):
            return a.count == b.count && zip(a, b).allSatisfy { $0.t == $1.t && $0.kind == $1.kind && $0.intensity == $1.intensity }
        default: return false
        }
    }
}

struct SceneEffectSpec: Sendable {
    var preset: String
    var node: String?
    var params: [String: SceneJSON]
}

indirect enum SceneAction: Sendable {
    case play(String)
    case stop(String)
    /// op is set/add/mul/min/max; entries are pre-sorted lexicographically (spec Q1).
    case varOp(op: String, entries: [(String, SceneValueExpr)])
    case haptic(SceneHaptic)
    case effect(SceneEffectSpec)
    case material(node: String, slot: String, color: SceneValueExpr?, texture: String?)
    case emit(SceneJSON)
    case handOff(node: String, elementId: String, duration: Double, ease: SceneEase)
    /// Level 2 §6: reparent a node (`to` nil is the root), keeping its world pose when `keepWorld`.
    case attach(node: String, to: String?, keepWorld: Bool)
    case ifThen(SceneGuard, [SceneAction], [SceneAction])
}

enum SceneInputSpec: Sendable {
    case tap
    case drag(variable: String, axis: String, scale: Double, snapStep: Double, snapEase: SceneEase, snapDuration: Double, maxFling: Double)
    case stroke(node: String, from: (Double, Double), to: (Double, Double), variable: String, completeAt: Double, tickStep: Double)
    case press(variable: String)
    case tilt(maxDegrees: Double)
}

enum SceneDriver: Sendable {
    case follow(variable: String, node: String, path: String, map: [Double])
    case oscillate(node: String, path: String, amplitude: Double, period: Double)
}

enum SceneWhileItem: Sendable {
    case input(SceneInputSpec)
    case driver(SceneDriver)
    case play(String)
    case effect(SceneEffectSpec)
    case haptic(SceneHaptic)
}

struct SceneState: Sendable {
    var name: String
    var enter: [SceneAction]
    var whileItems: [SceneWhileItem]
    /// Event key → transitions. Iterated in sorted key order where order matters.
    var on: [String: [SceneTransition]]
}

struct SceneMachine: Sendable {
    var initial: String
    var states: [String: SceneState]
    var on: [String: [SceneTransition]]
}

struct SceneA11y: Sendable {
    var label: String?
    var stateEvents: [String: String]
}

extension SceneModel {
    /// Every path a clip track or a `while` driver animates.
    var animatedPaths: Set<String> {
        var paths = Set(clips.values.flatMap(\.tracks).map(\.path))
        for state in machine.states.values {
            for case let .driver(driver) in state.whileItems {
                switch driver {
                case let .follow(_, _, path, _), let .oscillate(_, path, _, _): paths.insert(path)
                }
            }
        }
        return paths
    }

    /// Every 2D `elementId` a `handOff` in this scene can fly to (§10): the only elements that report their frames.
    var handOffElementIds: Set<String> {
        var ids: Set<String> = []
        func collect(_ actions: [SceneAction]) {
            for action in actions {
                switch action {
                case let .handOff(_, elementId, _, _): ids.insert(elementId)
                case let .ifThen(_, then, otherwise): collect(then); collect(otherwise)
                default: break
                }
            }
        }
        for state in machine.states.values {
            collect(state.enter)
            state.on.values.forEach { $0.forEach { collect($0.actions) } }
        }
        machine.on.values.forEach { $0.forEach { collect($0.actions) } }
        clips.values.forEach { $0.markers.forEach { collect($0.actions) } }
        return ids
    }
}
