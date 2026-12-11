// The scene engine core: vars, clips, the machine, inputs and the event log (scene-v1 §1-§14).
// Pure Swift and deterministic; renderers drive it with `step(dt)` / `send(_:)` and read poses back.

import Foundation

/// An abstract input, already hit-tested by the renderer (or scripted by the harness).
enum SceneInput: Sendable, Equatable {
    /// `hit` is an instance key such as `pack[2]`, or nil for empty space.
    case tap(hit: String?)
    case dragBegan
    /// Total translation in points since `dragBegan`.
    case dragMoved(dx: Double, dy: Double)
    /// Release velocity in points per second.
    case dragEnded(vx: Double, vy: Double)
    /// Node-local normalized coordinates on the stroke's node.
    case strokeBegan(u: Double, v: Double)
    case strokeMoved(u: Double, v: Double)
    case strokeEnded
    case pressBegan
    case pressEnded
    /// Device tilt in degrees relative to rest.
    case tilt(xDegrees: Double, yDegrees: Double)
    case accessibilityActivate
    case sduiState(String)
}

/// A one-shot or while effect handed to the renderer. Params have refs resolved to plain JSON.
struct SceneEffectStart: Sendable {
    var id: Int
    var preset: String
    var targets: [String]
    var params: [String: SceneJSON]
    var time: Double
    var isWhile: Bool
}

/// Side effects the renderer performs. The core has already logged each of them.
enum SceneOutput: Sendable {
    case stateEntered(String)
    case haptic(kind: String, intensity: Double, delay: Double)
    case hapticTextureStart(id: Int, intensity: SceneMapRef, sharpness: Double)
    case hapticTextureStop(id: Int)
    case effectStart(SceneEffectStart)
    case effectStop(id: Int)
    case emit(SceneJSON)
    case handOff(targets: [String], elementId: String, duration: Double, ease: SceneEase)
    /// Level 2 §6: the instance now hangs under `to` (nil: the root); its pose is already relative to it.
    case attach(key: String, to: String?)
    case error(String)
}

/// A node instance's resolved transform at the current logical time.
struct SceneNodePose: Equatable, Sendable {
    var position: SceneVec3
    var rotation: SceneVec3
    var scale: SceneVec3
    var opacity: Double
    var visible: Bool
}

/// One expanded node instance (`pack[3]`, `pack[3].seal`, `floor`).
struct SceneInstance: Sendable {
    var key: String
    var def: SceneNodeDef?
    var nodeId: String
    var index: Int?
    var parentKey: String?
    /// The served-order offer index (= rank) this instance is bound to, inherited by children.
    var offerIndex: Int?
    var primitive: String
}

final class SceneCore {
    let model: SceneModel
    let offerCount: Int
    private(set) var log = SceneEventLog()
    /// Receives every side effect, synchronously, in log order.
    var output: ((SceneOutput) -> Void)?

    private(set) var vars: [String: Double]
    private(set) var now: Double = 0
    private(set) var currentState: String = ""
    private(set) var hasInteracted = false
    private(set) var stormed = false
    /// §18.3: a play loop or event storm after the first interaction freezes the scene (no more ticks,
    /// no more inputs); the renderer holds the last frame and the 2D layer stays live.
    private(set) var held = false
    /// The `press` var whose press is down in the current state.
    private var heldPress: String?
    /// Which state entry the current state is; an `after:` event queued for an earlier entry is dropped (§21.6).
    private var entryId = 0
    /// Var ownership (§21.8): the play sequence at which an action last wrote the var. A clip run that started
    /// at or before it no longer writes the var.
    private var varOwners: [String: Int] = [:]
    /// Set when the core fell back before the first interaction (§13); the host draws the fallback.
    private(set) var fallbackReason: String?
    private(set) var instances: [SceneInstance] = []
    private var instanceByKey: [String: Int] = [:]
    private var instancesByNode: [String: [Int]] = [:]

    // Clock: now = base + ticks × dt while dt is constant (spec §15: now = tickCount × dt).
    private var clockBase: Double = 0
    private var clockTicks = 0
    private var clockDt: Double = 0

    private var playing: [ClipRun] = []
    private var playCounter = 0
    private var overrides: [String: (value: SceneValue, seq: Int)] = [:]
    private var transientAdd: [String: Double] = [:]
    private var queue: [QueuedEvent] = []
    private var enteredAt: Double = 0
    private var firedAfters: Set<String> = []
    private var activeWhileEffects: [Int] = []
    private var activeHapticTextures: [Int] = []
    private var nextEffectId = 1
    private var tweens: [String: VarTween] = [:]
    private var fades: [String: InstanceFade] = [:]
    private var drag: DragState?
    private var stroke = StrokeState()
    private var tiltTarget = (x: 0.0, y: 0.0)
    private var started = false
    /// True once the scene is interactive (`start` ran).
    var isStarted: Bool { started }

    static let eventCap = 256

    /// `logLimit` bounds the event log in production (a 512-line tail); harnesses pass nil to keep it all.
    init(model: SceneModel, offerCount: Int, logLimit: Int? = nil) {
        self.model = model
        log.limit = logLimit
        self.offerCount = max(0, min(offerCount, model.offerLimit))
        self.vars = model.vars
        expandInstances()
    }

    // MARK: - Builtins

    var lastCard: Int { offerCount - 1 }

    func value(ofVar name: String) -> Double {
        switch name {
        case "offerCount": return Double(offerCount)
        case "lastCard": return Double(lastCard)
        case "time": return now
        default: return vars[name] ?? 0
        }
    }

    // MARK: - Lifecycle

    /// Becomes interactive at logical time 0: enters the initial state.
    func start() {
        guard !started else { return }
        started = true
        enter(model.machine.initial)
    }

    // MARK: - Tick

    /// One tick (§5): clips and tweens, `after:` timers, the event drain, then drivers.
    func step(_ rawDt: Double) {
        guard started, !held, rawDt.isFinite, rawDt > 0 else { return }
        // The renderer clamps frame hitches; the core only refuses absurd steps.
        let dt = min(rawDt, 5)
        let tickStart = now
        if dt != clockDt {
            clockBase = now
            clockTicks = 0
            clockDt = dt
        }
        clockTicks += 1
        now = clockBase + Double(clockTicks) * dt
        markerFires = 0

        firePatternLogs()
        advanceClips(dt: dt, tickStart: tickStart)
        guard !held else { return }
        advanceTweens(dt: dt)
        advanceTilt()
        checkAfterTimers()
        drain()
        guard !held else { return }
        evaluateDrivers()
        advanceFollow(dt: dt)
    }

    /// No `after:` timer is still waiting to fire in the current state.
    var hasNoPendingTimers: Bool {
        queue.isEmpty && pendingPatternLogs.isEmpty && afterTimers(currentState).allSatisfy { firedAfters.contains($0.key) }
    }

    /// A state's `after:` timers (its own and the global ones), soonest first; built once per state (N-i8).
    private var afterTimerCache: [String: [(key: String, seconds: Double)]] = [:]

    private func afterTimers(_ stateName: String) -> [(key: String, seconds: Double)] {
        if let cached = afterTimerCache[stateName] { return cached }
        guard let state = model.machine.states[stateName] else { return [] }
        let keys = Set(state.on.keys).union(model.machine.on.keys).filter { $0.hasPrefix("after:") }
        let timed = keys.compactMap { k -> (key: String, seconds: Double)? in Double(k.dropFirst(6)).map { (k, $0) } }
            .sorted { $0.seconds != $1.seconds ? $0.seconds < $1.seconds : $0.key < $1.key }
        afterTimerCache[stateName] = timed
        return timed
    }

    /// Nothing moves: no clip, tween, fade, while effect, driver or tilt. A renderer may stop drawing.
    var isVisuallyIdle: Bool {
        guard playing.isEmpty, tweens.isEmpty, fades.isEmpty, activeWhileEffects.isEmpty, activeHapticTextures.isEmpty else { return false }
        guard let state = model.machine.states[currentState] else { return true }
        return !state.whileItems.contains { item in
            switch item {
            case .driver, .input(.tilt): return true
            default: return false
            }
        }
    }

    // MARK: - Inputs

    func send(_ input: SceneInput) {
        guard started, !held, let state = model.machine.states[currentState] else { return }
        let inputs = state.whileItems.compactMap { item -> SceneInputSpec? in
            if case .input(let spec) = item { return spec }
            return nil
        }
        switch input {
        case .tap(let hit):
            guard inputs.contains(where: { if case .tap = $0 { return true }; return false }) else { return }
            hasInteracted = true
            queue.append(QueuedEvent(name: "tap", hit: hit))
        case .dragBegan, .dragMoved, .dragEnded:
            for case let .drag(variable, axis, scale, step, ease, duration, maxFling) in inputs {
                hasInteracted = true
                handleDrag(input, variable: variable, axis: axis, scale: scale, step: step, ease: ease, duration: duration, maxFling: maxFling)
            }
        case .strokeBegan, .strokeMoved, .strokeEnded:
            for case let .stroke(_, from, to, variable, completeAt, tickStep) in inputs {
                hasInteracted = true
                handleStroke(input, from: from, to: to, variable: variable, completeAt: completeAt, tickStep: tickStep)
            }
        case .pressBegan, .pressEnded:
            for case let .press(variable) in inputs {
                let began = input == .pressBegan
                // A release with no press held in this state is not a press (§21.2: it ended on exit).
                guard began || heldPress == variable else { continue }
                hasInteracted = true
                heldPress = began ? variable : nil
                startTween(variable, to: began ? 1 : 0, duration: 0.18, ease: .micro, event: nil)
                queue.append(QueuedEvent(name: began ? "pressBegan" : "pressEnded"))
            }
        case .tilt(let x, let y):
            for case let .tilt(maxDegrees) in inputs {
                tiltTarget = (sceneClamp(x / maxDegrees, -1, 1), sceneClamp(y / maxDegrees, -1, 1))
            }
        case .accessibilityActivate:
            guard let event = model.a11y?.stateEvents[currentState] else { return }
            hasInteracted = true
            if event.hasPrefix("tap:"), let sel = SceneSelector(String(event.dropFirst(4))) {
                queue.append(QueuedEvent(name: "tap", hit: resolve(sel).first))
            } else {
                queue.append(QueuedEvent(name: event))
            }
        case .sduiState(let name):
            queue.append(QueuedEvent(name: "sdui:\(name)"))
        }
    }

    private func handleDrag(
        _ input: SceneInput, variable: String, axis: String, scale: Double, step: Double,
        ease: SceneEase, duration: Double, maxFling: Double
    ) {
        switch input {
        case .dragBegan:
            tweens[variable] = nil
            let v = value(ofVar: variable)
            drag = DragState(variable: variable, start: v, stepIndex: stepIndex(v, step))
            queue.append(QueuedEvent(name: "dragBegan"))
        case .dragMoved(let dx, let dy):
            guard var d = drag, d.variable == variable else { return }
            let v = d.start + (axis == "y" ? dy : dx) * scale
            vars[variable] = v
            let idx = stepIndex(v, step)
            if step > 0, idx != d.stepIndex {
                for _ in 0..<min(abs(idx - d.stepIndex), 64) { queue.append(QueuedEvent(name: "dragSnapped")) }
                d.stepIndex = idx
            }
            drag = d
        case .dragEnded(let vx, let vy):
            guard drag?.variable == variable else { return }
            drag = nil
            queue.append(QueuedEvent(name: "dragEnded"))
            guard step > 0 else { return }
            let v = value(ofVar: variable)
            let velocity = (axis == "y" ? vy : vx) * scale
            // §21.5 (S1): clamp the fling first, then land on a whole step.
            let flung = sceneClamp(v + velocity * 0.2, v - maxFling * step, v + maxFling * step)
            let target = (flung / step).rounded() * step
            if duration > 0 {
                startTween(variable, to: target, duration: duration, ease: ease, event: "dragSnapped")
            } else {
                vars[variable] = target
                queue.append(QueuedEvent(name: "dragSnapped"))
            }
        default:
            break
        }
    }

    private func stepIndex(_ v: Double, _ step: Double) -> Int {
        guard step > 0 else { return 0 }
        let x = (v / step + 1e-9).rounded(.down)
        return Int(sceneClamp(x, -1_000_000, 1_000_000))
    }

    private func handleStroke(
        _ input: SceneInput, from: (Double, Double), to: (Double, Double), variable: String,
        completeAt: Double, tickStep: Double
    ) {
        // §16.13: u only, for the begin radius and the progress. A purely vertical line falls back to v.
        let vertical = abs(to.0 - from.0) < 1e-9
        func project(_ u: Double, _ v: Double) -> Double {
            if vertical {
                let dv = to.1 - from.1
                return abs(dv) < 1e-12 ? 0 : sceneClamp((v - from.1) / dv, 0, 1)
            }
            return sceneClamp((u - from.0) / (to.0 - from.0), 0, 1)
        }
        func tickIndex(_ p: Double) -> Int { Int(((p / tickStep) + 1e-9).rounded(.down)) }
        switch input {
        case .strokeBegan(let u, let v):
            // Begins wherever the first sample lands: a pan registers only after it has moved, and a thumb may start
            // mid-pack. Completion then needs `strokeMinTravel` from here, so a tiny drag can't cut the seal.
            guard !stroke.completed else { return }
            tweens[variable] = nil
            let p = project(u, v)
            stroke.active = true
            stroke.origin = p
            stroke.progress = p
            stroke.tickIndex = tickIndex(p)
            vars[variable] = p
            queue.append(QueuedEvent(name: "strokeBegan"))
            checkStrokeComplete(completeAt)
        case .strokeMoved(let u, let v):
            guard stroke.active, !stroke.completed else { return }
            let p = max(stroke.progress, project(u, v))
            stroke.progress = p
            vars[variable] = p
            let idx = tickIndex(p)
            if idx > stroke.tickIndex {
                for _ in 0..<min(idx - stroke.tickIndex, 100) { queue.append(QueuedEvent(name: "strokeTick")) }
                stroke.tickIndex = idx
            }
            checkStrokeComplete(completeAt)
        case .strokeEnded:
            guard stroke.active else { return }
            stroke.active = false
            guard !stroke.completed else { return }
            stroke.progress = 0
            stroke.tickIndex = 0
            startTween(variable, to: 0, duration: 0.25, ease: .exit, event: "strokeHealed")
        default:
            break
        }
    }

    /// The share of the stroke's length a stroke must travel forward before it can complete.
    static let strokeMinTravel = 0.3

    private func checkStrokeComplete(_ completeAt: Double) {
        guard !stroke.completed, stroke.progress >= completeAt - 1e-9,
              stroke.progress - stroke.origin >= Self.strokeMinTravel - 1e-9 else { return }
        stroke.completed = true
        stroke.active = false
        queue.append(QueuedEvent(name: "strokeComplete"))
    }

    // MARK: - Instances

    private func expandInstances() {
        for def in model.nodes { expand(def, parentKey: nil, inheritedOffer: nil) }
    }

    /// Expansion stops one past the node budget: nested `instances` multiply (64 per level), and the budget check
    /// that refuses the scene only needs to see it was exceeded, not every instance.
    private var expansionFull: Bool { instances.count > model.budget.nodes }

    private func expand(_ def: SceneNodeDef, parentKey: String?, inheritedOffer: Int?) {
        let prefix = parentKey.map { "\($0)." } ?? ""
        var count: Int?
        if let inst = def.instances {
            count = inst.forEachOffer ? offerCount : max(1, min(inst.count ?? 1, 64))
        }
        let indices: [Int?] = count.map { Array(0..<$0).map(Optional.some) } ?? [nil]
        for idx in indices {
            guard !expansionFull else { return }
            let key = idx.map { "\(prefix)\(def.id)[\($0)]" } ?? "\(prefix)\(def.id)"
            var offer = inheritedOffer
            if def.instances?.forEachOffer == true, let k = idx {
                offer = model.bestLast ? offerCount - 1 - k : k
            }
            register(SceneInstance(
                key: key, def: def, nodeId: def.id, index: idx, parentKey: parentKey,
                offerIndex: offer, primitive: def.primitive))
            for childId in SceneParser.primitiveChildren(def.primitive) ?? [] {
                register(SceneInstance(
                    key: "\(key).\(childId)", def: nil, nodeId: childId, index: nil, parentKey: key,
                    offerIndex: offer, primitive: "\(def.primitive).\(childId)"))
            }
            for child in def.children { expand(child, parentKey: key, inheritedOffer: offer) }
        }
    }

    private func register(_ instance: SceneInstance) {
        guard !expansionFull else { return }
        instanceByKey[instance.key] = instances.count
        let groupKey = (instance.parentKey.map { "\($0)>" } ?? "") + instance.nodeId
        instancesByNode[groupKey, default: []].append(instances.count)
        instances.append(instance)
    }

    func instance(_ key: String) -> SceneInstance? {
        instanceByKey[key].map { instances[$0] }
    }

    /// The ring's front instance index of a node (§3.2); 0 without a ring layout.
    func frontIndex(nodeId: String, parentKey: String? = nil) -> Int {
        let group = (parentKey.map { "\($0)>" } ?? "") + nodeId
        guard let list = instancesByNode[group], let first = list.first,
              let def = instances[first].def, let ring = def.instances, ring.ringRadius != nil else { return 0 }
        let n = list.count
        let offset = ring.ringOffsetVar.map { value(ofVar: $0) } ?? 0
        var best = 0
        var bestAbs = Double.infinity
        for i in 0..<n {
            let s = abs(ringSlot(i, offset, n))
            if s < bestAbs { bestAbs = s; best = i }
        }
        return best
    }

    private func ringSlot(_ i: Int, _ offset: Double, _ n: Int) -> Double {
        let count = Double(n)
        let x = Double(i) - offset
        return x - count * ((x + count / 2) / count).rounded(.down)
    }

    // MARK: - Selectors

    /// Resolves a selector to instance keys, at the current time.
    func resolve(_ sel: SceneSelector) -> [String] {
        var parents: [String?] = [nil]
        for seg in sel.segments {
            if seg.id == "root" || seg.id == "camera" { return [] }
            var next: [String?] = []
            for parent in parents {
                let group = (parent.map { "\($0)>" } ?? "") + seg.id
                guard let list = instancesByNode[group], !list.isEmpty else { continue }
                let picked: [Int]
                switch seg.index {
                case .all: picked = list
                // §19.1: a literal at or past the count is the empty set (only `$var` clamps).
                case .literal(let n): picked = n >= 0 && n < list.count ? [list[n]] : []
                case .variable(let v): picked = [list[clampIndex(roundIndex(value(ofVar: v)), list.count)]]
                case .front: picked = [list[frontIndex(nodeId: seg.id, parentKey: parent)]]
                case .notFront:
                    let f = frontIndex(nodeId: seg.id, parentKey: parent)
                    picked = list.enumerated().filter { $0.offset != f }.map(\.element)
                }
                next.append(contentsOf: picked.map { Optional(instances[$0].key) })
            }
            parents = next
        }
        return parents.compactMap { $0 }
    }

    func resolve(_ raw: String) -> [String] {
        selector(raw).map { resolve($0) } ?? []
    }

    /// Selectors parsed once: the model's strings are fixed, so drivers don't re-parse every frame (N-i8).
    /// Bounded, since a harness can resolve arbitrary strings.
    private var selectorCache: [String: SceneSelector] = [:]

    private func selector(_ raw: String) -> SceneSelector? {
        if let cached = selectorCache[raw] { return cached }
        guard let parsed = SceneSelector(raw) else { return nil }
        if selectorCache.count < 1024 { selectorCache[raw] = parsed }
        return parsed
    }

    /// The log detail for a selector: `front` and `$var` replaced by the resolved index (Q10).
    func logDetail(_ raw: String) -> String {
        guard let sel = SceneSelector(raw) else { return raw }
        var parent: String?
        var parts: [String] = []
        for seg in sel.segments {
            let group = (parent.map { "\($0)>" } ?? "") + seg.id
            let count = instancesByNode[group]?.count ?? 1
            var idx: Int?
            switch seg.index {
            case .all: parts.append(seg.id)
            case .notFront: parts.append("\(seg.id)[!front]")
            case .literal(let n): idx = n
            case .variable(let v): idx = clampIndex(roundIndex(value(ofVar: v)), count)
            case .front: idx = frontIndex(nodeId: seg.id, parentKey: parent)
            }
            if let idx { parts.append("\(seg.id)[\(idx)]") }
            let key = (parent.map { "\($0)." } ?? "") + (parts.last ?? seg.id)
            parent = instanceByKey[key] != nil ? key : nil
        }
        return parts.joined(separator: ".")
    }

    private func roundIndex(_ v: Double) -> Int {
        Int(sceneClamp(v.rounded(), -1_000_000, 1_000_000))
    }

    private func clampIndex(_ i: Int, _ count: Int) -> Int {
        max(0, min(i, count - 1))
    }

    /// Like `isAncestorOrSelf`, along the current (attached) parent chain.
    private func isAncestorOrSelf(_ candidate: String, ofCurrent key: String) -> Bool {
        var cur: String? = key
        var steps = 0
        while let c = cur, steps <= instances.count {
            if c == candidate { return true }
            cur = currentParent(c)
            steps += 1
        }
        return false
    }

    private func isAncestorOrSelf(_ candidate: String, of key: String) -> Bool {
        var cur: String? = key
        while let c = cur {
            if c == candidate { return true }
            cur = instance(c)?.parentKey
        }
        return false
    }

    // MARK: - Values

    /// Resolves an authored value for an instance context (`$tier` reads the bound offer's rank).
    func resolve(_ expr: SceneValueExpr, context: String? = nil) -> SceneValue? {
        switch expr {
        case .number(let n): return .number(n)
        case .color(let c): return .color(c)
        case .text(let s): return .text(s)
        case .keep: return nil
        case .vec(let parts):
            let n = parts.compactMap { resolve($0, context: context)?.number }
            guard n.count == 3 else { return nil }
            return .vec(SceneVec3(n[0], n[1], n[2]))
        case .ref(let name):
            if name == "tier" { return tierColor(context).map { .color($0) } }
            if let palette = ScenePaletteRef(name), let list = model.palettes[palette.name], !list.isEmpty {
                let raw: Int
                switch palette.index {
                case .literal(let n): raw = n
                case .variable(let v): raw = roundIndex(value(ofVar: v))
                default: raw = 0
                }
                return .color(list[clampIndex(raw, list.count)])
            }
            return .number(value(ofVar: name))
        }
    }

    /// A `$` colour reference (`$tier`, `$palettes.name[i]`) resolved for one instance.
    func resolveColor(_ ref: String, context: String?) -> SceneColor? {
        guard ref.hasPrefix("$"), case .color(let c)? = resolve(.ref(String(ref.dropFirst())), context: context) else { return nil }
        return c
    }

    func tierColor(_ context: String?) -> SceneColor? {
        guard let tiers = model.palettes["tier"], !tiers.isEmpty else { return nil }
        let rank = context.flatMap { instance($0)?.offerIndex } ?? 0
        return tiers[clampIndex(rank, tiers.count)]
    }

    private func resolveParams(_ params: [String: SceneJSON], context: String?) -> [String: SceneJSON] {
        func one(_ j: SceneJSON) -> SceneJSON {
            switch j {
            case .string(let s) where s.hasPrefix("$"):
                switch resolve(.ref(String(s.dropFirst())), context: context) {
                case .color(let c): return .string(c.hexString)
                case .number(let n): return .number(n)
                default: return .null
                }
            case .array(let a): return .array(a.map(one))
            default: return j
            }
        }
        return params.mapValues(one)
    }

    // MARK: - Poses

    /// A ring instance's depth on its ring: 1 in front, 0 at the back (§25.13). nil off a ring.
    func ringDepth(_ key: String) -> Double? {
        guard let inst = instance(key), let def = inst.def, let ring = def.instances, ring.ringRadius != nil, let i = inst.index else { return nil }
        let group = (inst.parentKey.map { "\($0)>" } ?? "") + inst.nodeId
        let n = instancesByNode[group]?.count ?? 1
        let offset = ring.ringOffsetVar.map { value(ofVar: $0) } ?? 0
        let rad = ringSlot(i, offset, n) * 2 * .pi / Double(n)
        return (cos(rad) + 1) / 2
    }

    private func base(_ inst: SceneInstance, _ component: String) -> SceneValue {
        let def = inst.def
        var pos = def?.position ?? .zero
        var rot = def?.rotation ?? .zero
        if let def, let ring = def.instances, let radius = ring.ringRadius, let i = inst.index {
            let group = (inst.parentKey.map { "\($0)>" } ?? "") + inst.nodeId
            let n = instancesByNode[group]?.count ?? 1
            let offset = ring.ringOffsetVar.map { value(ofVar: $0) } ?? 0
            let theta = ringSlot(i, offset, n) * 360 / Double(n)
            let rad = theta * .pi / 180
            pos = SceneVec3(pos.x + radius * sin(rad), pos.y, pos.z + radius * (cos(rad) - 1))
            rot.y += theta
        }
        switch component {
        case "position.x": return .number(pos.x)
        case "position.y": return .number(pos.y)
        case "position.z": return .number(pos.z)
        case "rotation.x": return .number(rot.x)
        case "rotation.y": return .number(rot.y)
        case "rotation.z": return .number(rot.z)
        case "scale.x": return .number(def?.scale.x ?? 1)
        case "scale.y": return .number(def?.scale.y ?? 1)
        case "scale.z": return .number(def?.scale.z ?? 1)
        case "opacity": return .number(def?.opacity ?? 1)
        case "visible": return .number((def?.visible ?? true) ? 1 : 0)
        default: return .number(0)
        }
    }

    private func componentValue(_ key: String, _ component: String) -> SceneValue? {
        if let o = overrides["\(key)|\(component)"] { return o.value }
        guard let inst = instance(key) else { return nil }
        return base(inst, component)
    }

    private func number(_ key: String, _ component: String) -> Double {
        let v = componentValue(key, component)?.number ?? 0
        return v + (transientAdd["\(key)|\(component)"] ?? 0)
    }

    /// The instance's composed pose: base (+ ring) ← clips ← additive drivers.
    func pose(_ key: String) -> SceneNodePose {
        // The 11 "<key>|<component>" strings are built once per instance, not per frame (N-i8).
        let keys: [String]
        if let cached = poseKeyCache[key] {
            keys = cached
        } else {
            keys = Self.poseComponents.map { "\(key)|\($0)" }
            poseKeyCache[key] = keys
        }
        let inst = instance(key)
        func n(_ i: Int) -> Double {
            let v = overrides[keys[i]]?.value.number ?? inst.flatMap { base($0, Self.poseComponents[i]) }?.number ?? 0
            return v + (transientAdd[keys[i]] ?? 0)
        }
        return SceneNodePose(
            position: SceneVec3(n(0), n(1), n(2)),
            rotation: SceneVec3(n(3), n(4), n(5)),
            scale: SceneVec3(n(6), n(7), n(8)),
            opacity: sceneClamp(n(9), 0, 1),
            visible: n(10) >= 0.5)
    }

    private static let poseComponents = [
        "position.x", "position.y", "position.z", "rotation.x", "rotation.y", "rotation.z",
        "scale.x", "scale.y", "scale.z", "opacity", "visible",
    ]
    private var poseKeyCache: [String: [String]] = [:]

    /// A material slot's tint (`material.<slot>.color`), when a clip or action set one.
    func materialColor(_ key: String, slot: String) -> SceneColor? {
        if case .color(let c)? = overrides["\(key)|material.\(slot).color"]?.value { return c }
        return nil
    }

    func materialEmission(_ key: String, slot: String) -> SceneColor? {
        if case .color(let c)? = overrides["\(key)|material.\(slot).emission"]?.value { return c }
        return nil
    }

    func materialOpacity(_ key: String, slot: String) -> Double? {
        overrides["\(key)|material.\(slot).opacity"]?.value.number
    }

    /// A scalar path a clip or action wrote (`morph.<name>`, `deform.progress`, `material.<slot>.dissolve`), else nil.
    /// A `while` driver adds to it as to a pose; nil while nothing has moved it from its authored value.
    func scalar(_ key: String, path: String) -> Double? {
        let k = "\(key)|\(path)"
        let written = overrides[k]?.value.number
        guard written != nil || transientAdd[k] != nil else { return nil }
        return (written ?? authoredLevel2(key, path: path)?.number ?? 0) + (transientAdd[k] ?? 0)
    }

    /// A Vec3 path a clip wrote (`material.<slot>.uvOffset` carries [u, v, 0]), else nil.
    func vector(_ key: String, path: String) -> SceneVec3? {
        if case .vec(let v)? = overrides["\(key)|\(path)"]?.value { return v }
        return nil
    }

    /// A texture swapped in by a `material` action.
    func materialTexture(_ key: String, slot: String) -> String? {
        if case .text(let t)? = overrides["\(key)|material.\(slot).texture"]?.value { return t }
        return nil
    }

    /// The camera's position: its track or static value, or where `camera.follow` has brought it, then kept within
    /// `camera.distance` of where it looks (level 2 §5).
    var cameraPosition: SceneVec3 {
        var p = model.camera.position
        if case .vec(let v)? = overrides["camera|camera.position"]?.value { p = v }
        if let follow = model.camera.follow { p = followPosition ?? followTarget(follow) }
        if let d = model.camera.distance { p = SceneMotionMath.clampDistance(p, lookAt: cameraLookAt, min: d.min, max: d.max) }
        return p
    }

    /// §25.19 (proposed): where the camera looks, animatable like its position; a `camera.target` node's world
    /// position (plus offset) when the scene sets one.
    var cameraLookAt: SceneVec3 {
        if let target = model.camera.target, let key = resolve(target.node).first {
            let w = worldTransform(key).translation
            return SceneVec3(w.x + target.offset.x, w.y + target.offset.y, w.z + target.offset.z)
        }
        if case .vec(let v)? = overrides["camera|camera.lookAt"]?.value { return v }
        return model.camera.lookAt
    }

    // MARK: - World poses (level 2)

    /// Instances reparented by `attach`: key → the new parent's key, or nil for the root.
    private var attachedParent: [String: String?] = [:]
    private var followPosition: SceneVec3?

    /// The parent an instance hangs under now: its declared parent unless an `attach` moved it.
    func currentParent(_ key: String) -> String? {
        if let moved = attachedParent[key] { return moved }
        return instance(key)?.parentKey
    }

    /// An instance's world transform, composed from the core's parent-relative poses up its current parent chain.
    func worldTransform(_ key: String) -> SceneTransform {
        var chain: [String] = []
        var cur: String? = key
        while let c = cur, chain.count <= model.budget.nodes {
            chain.append(c)
            cur = currentParent(c)
        }
        var world = SceneTransform.identity
        for k in chain.reversed() {
            let p = pose(k)
            world = world * SceneTransform(position: p.position, rotation: p.rotation, scale: p.scale)
        }
        return world
    }

    private func followTarget(_ follow: (node: String, offset: SceneVec3, lag: Double)) -> SceneVec3 {
        guard let key = resolve(follow.node).first else { return followPosition ?? model.camera.position }
        let w = worldTransform(key).translation
        return SceneVec3(w.x + follow.offset.x, w.y + follow.offset.y, w.z + follow.offset.z)
    }

    /// `camera.follow`'s lag, once a tick after the drivers, starting at the target on the first tick.
    private func advanceFollow(dt: Double) {
        guard let follow = model.camera.follow else { return }
        let target = followTarget(follow)
        followPosition = followPosition.map { SceneMotionMath.followStep($0, target, dt: dt, lag: follow.lag) } ?? target
    }

    /// §6: moves `key` under `to` (nil: the root). With `keepWorld` its local pose becomes `toWorld⁻¹ · nodeWorld`, so
    /// nothing jumps; the node keeps its key, so selectors, logs and hits still name it.
    private func attach(_ key: String, to parent: String?, keepWorld: Bool, at time: Double) {
        if keepWorld {
            let local = (parent.map { worldTransform($0).inverse } ?? .identity) * worldTransform(key)
            let (p, r, sc) = local.decomposed
            // Each component at its channel's current write order (0 when nothing writes it), never above it: a clip
            // already playing keeps moving the node, now in the new parent's space (§6). A driver's offset is taken
            // out, so with it added back the node sits exactly where it was.
            for (path, v) in [("position", p), ("rotation", r), ("scale", sc)] {
                for axis in 0..<3 {
                    let k = "\(key)|\(path).\(["x", "y", "z"][axis])"
                    overrides[k] = (.number(v[axis] - (transientAdd[k] ?? 0)), overrides[k]?.seq ?? 0)
                }
            }
        }
        attachedParent[key] = .some(parent)
        let q = pose(key)
        func vec(_ v: SceneVec3) -> String { [v.x, v.y, v.z].map(Self.four).joined(separator: ",") }
        log.append(time, "attach", "\(key) -> \(parent ?? "root") p=\(vec(q.position)) r=\(vec(q.rotation)) s=\(vec(q.scale))")
        output?(.attach(key: key, to: parent))
    }

    /// §22.1's dump format: 4 decimals, and a value that rounds to −0 written as 0.
    static func four(_ x: Double) -> String {
        let text = String(format: "%.4f", x.isFinite ? x : 0)
        return text == "-0.0000" ? "0.0000" : text
    }

    var cameraFov: Double { overrides["camera|camera.fov"]?.value.number ?? model.camera.fov }
    var cameraBloom: Double { overrides["camera|camera.bloom"]?.value.number ?? model.camera.bloom }

    // MARK: - Dump (§21.10)

    /// Appends `<ms> dump <key> <value>` for each key, for the parity artefact: state the log can't see.
    /// Keys: `var.<name>`, `<node>.position|rotation|scale|opacity|visible`, `<node>.material.<slot>.color`.
    func dump(_ keys: [String]) {
        for key in keys { log.append(now, "dump", "\(key) \(dumpValue(key))") }
    }

    private func dumpValue(_ key: String) -> String {
        // §22.1: 4 decimals, and a value that rounds to −0 is written as 0.
        func num(_ x: Double) -> String {
            let text = String(format: "%.4f", x.isFinite ? x : 0)
            return text == "-0.0000" ? "0.0000" : text
        }
        func vec(_ v: SceneVec3) -> String { "\(num(v.x)),\(num(v.y)),\(num(v.z))" }
        func hex(_ c: SceneColor) -> String {
            "#" + [c.r, c.g, c.b, c.a].map { String(format: "%02X", Int(sceneClamp($0, 0, 1) * 255 + 0.5)) }.joined()
        }
        if key.hasPrefix("var.") { return num(value(ofVar: String(key.dropFirst(4)))) }
        switch key {
        case "camera.position": return vec(cameraPosition)
        case "camera.lookAt": return vec(cameraLookAt)
        case "camera.fov": return num(cameraFov)
        case "camera.bloom": return num(cameraBloom)
        default: break
        }
        // `<sel>.material.<slot>.<prop>`, split at the FIRST `.material.`, so a slot named `material` works.
        if let range = key.range(of: ".material.") {
            let node = String(key[..<range.lowerBound])
            let rest = String(key[range.upperBound...])
            guard let dot = rest.lastIndex(of: ".") else { return "none" }
            let slot = String(rest[..<dot]), prop = String(rest[rest.index(after: dot)...])
            guard let target = resolve(node).first else { return "none" }
            let material = authoredMaterial(target, slot: slot)
            switch prop {
            case "color": return hex(materialColor(target, slot: slot) ?? material?.baseColorFactor ?? .white)
            case "emission": return hex(materialEmission(target, slot: slot) ?? material?.emissive ?? SceneColor(r: 0, g: 0, b: 0, a: 1))
            case "opacity": return num(materialOpacity(target, slot: slot) ?? material?.opacity ?? 1)
            default: return "none"
            }
        }
        // `<sel>.<path>`: a §3.3 path, single-axis included. A selector of several instances dumps the first.
        let parts = key.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2 else { return "none" }
        let axisPath = parts.count >= 3 && ["x", "y", "z"].contains(parts[parts.count - 1])
            && ["position", "rotation", "scale"].contains(parts[parts.count - 2])
        let pathCount = axisPath ? 2 : 1
        let node = parts.dropLast(pathCount).joined(separator: ".")
        let path = parts.suffix(pathCount).joined(separator: ".")
        guard let target = resolve(node).first else { return "none" }
        let p = pose(target)
        func axis(_ v: SceneVec3, _ a: String) -> Double { a == "x" ? v.x : a == "y" ? v.y : v.z }
        switch path {
        case "position": return vec(p.position)
        case "rotation": return vec(p.rotation)
        case "scale": return vec(p.scale)
        case "opacity": return num(p.opacity)
        case "visible": return num(p.visible ? 1 : 0)
        default:
            guard axisPath else { return "none" }
            let v = parts[parts.count - 2] == "position" ? p.position : parts[parts.count - 2] == "rotation" ? p.rotation : p.scale
            return num(axis(v, parts[parts.count - 1]))
        }
    }

    // MARK: - Writing paths

    /// Expands a path into the components it writes.
    private func write(_ target: String, path: String, value: SceneValue, seq: Int) {
        if path.hasPrefix("var.") {
            let name = String(path.dropFirst(4))
            if let owner = varOwners[name], seq <= owner { return }
            if let n = value.number { vars[name] = n }
            return
        }
        if path.hasPrefix("camera.") {
            setOverride("camera|\(path)", value, seq)
            return
        }
        switch path {
        case "position", "rotation", "scale":
            let v: SceneVec3
            switch value {
            case .vec(let vec): v = vec
            case .number(let n): v = SceneVec3(n, n, n)
            default: return
            }
            setOverride("\(target)|\(path).x", .number(v.x), seq)
            setOverride("\(target)|\(path).y", .number(v.y), seq)
            setOverride("\(target)|\(path).z", .number(v.z), seq)
        default:
            setOverride("\(target)|\(path)", value, seq)
        }
    }

    private func setOverride(_ key: String, _ value: SceneValue, _ seq: Int) {
        if let existing = overrides[key], existing.seq > seq { return }
        overrides[key] = (value, seq)
    }

    /// The current effective value of a path, for `@`.
    private func currentValue(_ target: String, path: String) -> SceneValue? {
        if path.hasPrefix("var.") { return .number(value(ofVar: String(path.dropFirst(4)))) }
        switch path {
        case "camera.position": return .vec(cameraPosition)
        case "camera.lookAt": return .vec(cameraLookAt)
        case "camera.fov": return .number(cameraFov)
        case "camera.bloom": return .number(cameraBloom)
        case "position", "rotation", "scale":
            return .vec(SceneVec3(number(target, "\(path).x"), number(target, "\(path).y"), number(target, "\(path).z")))
        case "position.x", "position.y", "position.z", "rotation.x", "rotation.y", "rotation.z", "opacity", "visible":
            return .number(number(target, path))
        default:
            if let o = overrides["\(target)|\(path)"] { return o.value }
            if let level2 = authoredLevel2(target, path: path) { return level2 }
            // `@` on a material reads the authored material, not white (round 6 probe AI).
            let parts = path.split(separator: ".").map(String.init)
            let material = parts.count == 3 && parts[0] == "material" ? authoredMaterial(target, slot: parts[1]) : nil
            switch parts.last {
            case "opacity": return .number(material?.opacity ?? 1)
            case "emission": return .color(material?.emissive ?? SceneColor(r: 0, g: 0, b: 0, a: 1))
            default: return .color(material?.baseColorFactor ?? .white)
            }
        }
    }

    /// A level 2 path's authored value: the node's deform, a morph at rest (0), the material's dissolve, no scroll.
    private func authoredLevel2(_ target: String, path: String) -> SceneValue? {
        let deform = instance(target)?.def?.deform
        switch path {
        case "deform.progress": return .number(deform?.progress ?? 0)
        case "deform.radius": return .number(deform?.radius ?? 0.05)
        case "deform.angle": return .number(deform?.angle ?? 0)
        default: break
        }
        if path.hasPrefix("morph.") { return .number(0) }
        let parts = path.split(separator: ".").map(String.init)
        guard parts.count == 3, parts[0] == "material" else { return nil }
        switch parts[2] {
        case "dissolve": return .number(authoredMaterial(target, slot: parts[1])?.dissolve?.progress ?? 0)
        case "uvOffset": return .vec(.zero)
        default: return nil
        }
    }

    /// The material a node's slot was authored with.
    private func authoredMaterial(_ target: String, slot: String) -> SceneMaterial? {
        instance(target)?.def?.materials[slot].flatMap { model.materials[$0] }
    }

    // MARK: - Clips

    private final class ClipRun {
        let clip: SceneClip
        var time: Double = 0
        var seq: Int
        var bound: [BoundTrack]
        init(clip: SceneClip, seq: Int, bound: [BoundTrack]) {
            self.clip = clip
            self.seq = seq
            self.bound = bound
        }
    }

    private struct BoundTrack {
        var target: String
        var path: String
        var ease: SceneEase
        var keys: [(t: Double, value: SceneValue, ease: SceneEase?)]
        var catmullRom = false
        var ballistic: SceneBallistic?
        /// A ballistic track's start value, taken the first tick its clip time reaches `from`.
        var p0: SceneVec3?
        var until: Double = 0
        var firstT: Double { ballistic?.from ?? keys.first?.t ?? 0 }
    }

    func isPlaying(_ clipId: String) -> Bool {
        playing.contains { $0.clip.id == clipId }
    }

    /// Bounds clips that play each other from t = 0 markers (which recurse synchronously).
    static let maxPlayDepth = 16
    /// Bounds the plays one synchronous burst may start: t = 0 markers that each play several clips fan out
    /// exponentially well inside `maxPlayDepth`.
    static let maxPlaysPerBurst = 256
    private var playDepth = 0
    private var burstPlays = 0
    private var playLoopTripped = false

    private func play(_ clipId: String, at time: Double) {
        guard let clip = model.clips[clipId] else { return }
        if playDepth == 0 { burstPlays = 0 }
        burstPlays += 1
        if playDepth >= Self.maxPlayDepth || burstPlays > Self.maxPlaysPerBurst || (playLoopTripped && playDepth > 0) {
            if !playLoopTripped {
                playLoopTripped = true
                trip("playLoop", at: time)
            }
            return
        }
        playDepth += 1
        defer {
            playDepth -= 1
            if playDepth == 0 { playLoopTripped = false }
        }
        playing.removeAll { $0.clip.id == clipId }
        playCounter += 1
        var bound: [BoundTrack] = []
        for track in clip.tracks {
            let targets = track.path.hasPrefix("var.") || track.path.hasPrefix("camera.")
                ? [track.node] : resolve(track.node)
            for target in targets {
                if let b = track.ballistic {
                    bound.append(BoundTrack(target: target, path: track.path, ease: .linear, keys: [], ballistic: b,
                                            until: b.until ?? clip.duration))
                    continue
                }
                let keep = currentValue(target, path: track.path)
                let keys = track.keys.compactMap { key -> (t: Double, value: SceneValue, ease: SceneEase?)? in
                    let v = key.value == .keep ? keep : resolve(key.value, context: target)
                    return v.map { (key.t, $0, key.ease) }
                }
                if !keys.isEmpty {
                    bound.append(BoundTrack(target: target, path: track.path, ease: track.ease, keys: keys, catmullRom: track.catmullRom))
                }
            }
        }
        let run = ClipRun(clip: clip, seq: playCounter, bound: bound)
        playing.append(run)
        apply(run)
        for marker in clip.markers where marker.t == 0 {
            fire(marker, at: time)
        }
    }

    private func stop(_ clipId: String) {
        playing.removeAll { $0.clip.id == clipId }
    }

    private func timeScale(_ clip: SceneClip) -> Double {
        let raw = resolve(clip.timeScale)?.number ?? 1
        return sceneClamp(raw.isFinite ? raw : 1, 0.05, 8)
    }

    private func advanceClips(dt: Double, tickStart: Double) {
        var ended: [(String, Double)] = []
        for run in playing {
            guard playing.contains(where: { $0 === run }) else { continue }
            let ts = timeScale(run.clip)
            let prev = run.time
            var next = prev + dt * ts
            let duration = run.clip.duration
            let stamp = { (t: Double, from: Double, base: Double) in base + (t - from) / ts }
            if run.clip.loop {
                if next >= duration - 1e-9 {
                    // At most 64 marker passes per tick, the partial first and last included (Q31).
                    fireMarkers(run, from: prev, to: duration, stamp: { stamp($0, prev, tickStart) })
                    var lapStart = tickStart + (duration - prev) / ts
                    next = max(0, next - duration)
                    var passes = 1
                    while next >= duration - 1e-9, passes < Self.maxMarkerPasses, isCurrent(run) {
                        let start = lapStart
                        fireMarkers(run, from: -1, to: duration, stamp: { stamp($0, 0, start) })
                        lapStart += duration / ts
                        next -= duration
                        passes += 1
                    }
                    if next >= duration - 1e-9 { next = next.truncatingRemainder(dividingBy: duration) }
                    next = min(max(0, next), duration)
                    if passes < Self.maxMarkerPasses, isCurrent(run) {
                        let wrapStart = lapStart
                        fireMarkers(run, from: -1, to: next, stamp: { stamp($0, 0, wrapStart) })
                    }
                } else {
                    fireMarkers(run, from: prev, to: next, stamp: { stamp($0, prev, tickStart) })
                }
                run.time = next
                if isCurrent(run) { apply(run) }
                continue
            }
            let reachesEnd = next >= duration - 1e-9
            if reachesEnd { next = duration }
            fireMarkers(run, from: prev, to: next, stamp: { stamp($0, prev, tickStart) })
            run.time = next
            // A run superseded by its own marker's `play` writes nothing more, but its end still counts (§18.2).
            if isCurrent(run) { apply(run) }
            if reachesEnd {
                ended.append((run.clip.id, stamp(duration, prev, tickStart)))
                playing.removeAll { $0 === run }
            }
        }
        for (id, time) in ended {
            log.append(time, "clipEnd", id)
            queue.append(QueuedEvent(name: "clipEnd:\(id)"))
        }
    }

    private func fireMarkers(_ run: ClipRun, from prev: Double, to next: Double, stamp: (Double) -> Double) {
        let due = run.clip.markers.enumerated().filter { m in
            let t = m.element.t
            let before = prev >= 0 && t <= prev + 1e-9
            return t <= next + 1e-9 && !before && !(prev >= 0 && t == 0)
        }
        let ordered = due.sorted { $0.element.t != $1.element.t ? $0.element.t < $1.element.t : $0.offset < $1.offset }
        for m in ordered {
            // A marker that restarted this clip superseded the run: its later markers belong to the new play.
            guard isCurrent(run), !held else { return }
            fire(m.element, at: stamp(m.element.t))
        }
    }

    static let maxMarkerPasses = 64

    private func isCurrent(_ run: ClipRun) -> Bool {
        playing.contains { $0 === run }
    }

    /// Marker fires allowed in one tick: tiny looping clips with many markers otherwise run without bound.
    static let markerFireCap = 1024
    private var markerFires = 0

    private func fire(_ marker: SceneMarker, at time: Double) {
        markerFires += 1
        guard markerFires <= Self.markerFireCap else {
            if !held { trip("eventStorm", at: time) }
            return
        }
        run(marker.actions, at: time, context: "marker")
        if let name = marker.name { queue.append(QueuedEvent(name: "marker:\(name)")) }
    }

    private func apply(_ run: ClipRun) {
        let c = run.time
        var groups: [String: [Int]] = [:]
        var order: [String] = []
        for (i, b) in run.bound.enumerated() {
            let gk = "\(b.target)|\(b.path)"
            if groups[gk] == nil { order.append(gk) }
            groups[gk, default: []].append(i)
        }
        for gk in order {
            guard let list = groups[gk] else { continue }
            let started = list.filter { run.bound[$0].firstT <= c + 1e-9 }
            let pick = started.max { run.bound[$0].firstT < run.bound[$1].firstT }
                ?? list.min { run.bound[$0].firstT < run.bound[$1].firstT }
            guard let idx = pick else { continue }
            if run.bound[idx].ballistic != nil, run.bound[idx].p0 == nil, c >= run.bound[idx].firstT - 1e-9 {
                let b = run.bound[idx]
                if case .vec(let v)? = currentValue(b.target, path: b.path) { run.bound[idx].p0 = v }
            }
            let track = run.bound[idx]
            if let v = evaluate(track, at: c) {
                write(track.target, path: track.path, value: v, seq: run.seq)
            }
        }
    }

    private func evaluate(_ track: BoundTrack, at c: Double) -> SceneValue? {
        if let b = track.ballistic {
            // Nothing before `from`; held at `until`.
            guard let p0 = track.p0, c >= b.from - 1e-9 else { return nil }
            let t = max(0, min(c, track.until) - b.from)
            return .vec(SceneMotionMath.ballistic(p0, velocity: b.velocity, gravity: b.gravity, drag: b.drag, t: t))
        }
        guard let first = track.keys.first, let last = track.keys.last else { return nil }
        if c <= first.t { return first.value }
        if c >= last.t { return last.value }
        for i in 0..<(track.keys.count - 1) {
            let a = track.keys[i], b = track.keys[i + 1]
            guard c >= a.t, c < b.t else { continue }
            let ease = track.path == "visible" ? .step : (b.ease ?? track.ease)
            let f = ease.value((c - a.t) / (b.t - a.t))
            if track.catmullRom {
                let points = track.keys.map { key -> SceneVec3 in
                    switch key.value {
                    case .vec(let v): return v
                    case .number(let n): return SceneVec3(n, n, n)
                    default: return .zero
                    }
                }
                return .vec(SceneMotionMath.catmullRom(points, i, f))
            }
            return Self.lerp(a.value, b.value, f)
        }
        return last.value
    }

    static func lerp(_ a: SceneValue, _ b: SceneValue, _ f: Double) -> SceneValue {
        switch (a, b) {
        case let (.number(x), .number(y)): return .number(x + (y - x) * f)
        case let (.vec(x), .vec(y)):
            return .vec(SceneVec3(x.x + (y.x - x.x) * f, x.y + (y.y - x.y) * f, x.z + (y.z - x.z) * f))
        case let (.number(x), .vec(y)):
            return .vec(SceneVec3(x + (y.x - x) * f, x + (y.y - x) * f, x + (y.z - x) * f))
        case let (.vec(x), .number(y)):
            return .vec(SceneVec3(x.x + (y - x.x) * f, x.y + (y - x.y) * f, x.z + (y - x.z) * f))
        case let (.color(x), .color(y)):
            return .color(SceneColor(
                r: x.r + (y.r - x.r) * f, g: x.g + (y.g - x.g) * f, b: x.b + (y.b - x.b) * f, a: x.a + (y.a - x.a) * f))
        default:
            return f < 1 ? a : b
        }
    }

    // MARK: - Tweens

    private struct VarTween {
        var from: Double
        var to: Double
        var duration: Double
        var ease: SceneEase
        var elapsed: Double = 0
        var event: String?
    }

    private struct InstanceFade {
        var from: Double
        var duration: Double
        var ease: SceneEase
        var elapsed: Double = 0
    }

    private func startTween(_ variable: String, to target: Double, duration: Double, ease: SceneEase, event: String?) {
        tweens[variable] = VarTween(from: value(ofVar: variable), to: target, duration: duration, ease: ease, event: event)
    }

    private func advanceTweens(dt: Double) {
        for name in tweens.keys.sorted() {
            guard var t = tweens[name] else { continue }
            t.elapsed += dt
            if t.elapsed >= t.duration - 1e-9 {
                vars[name] = t.to
                tweens[name] = nil
                if let e = t.event { queue.append(QueuedEvent(name: e)) }
            } else {
                vars[name] = t.from + (t.to - t.from) * t.ease.value(t.elapsed / t.duration)
                tweens[name] = t
            }
        }
        for key in fades.keys.sorted() {
            guard var f = fades[key] else { continue }
            f.elapsed += dt
            let done = f.elapsed >= f.duration - 1e-9
            let opacity = done ? 0 : f.from * (1 - f.ease.value(f.elapsed / f.duration))
            overrides["\(key)|opacity"] = (.number(max(0, opacity)), Int.max)
            if done {
                overrides["\(key)|visible"] = (.number(0), Int.max)
                fades[key] = nil
            } else {
                fades[key] = f
            }
        }
    }

    private func advanceTilt() {
        guard let state = model.machine.states[currentState],
              state.whileItems.contains(where: { if case .input(.tilt) = $0 { return true }; return false }) else { return }
        vars["tiltX"] = value(ofVar: "tiltX") + 0.15 * (tiltTarget.x - value(ofVar: "tiltX"))
        vars["tiltY"] = value(ofVar: "tiltY") + 0.15 * (tiltTarget.y - value(ofVar: "tiltY"))
    }

    // MARK: - Machine

    private struct QueuedEvent {
        var name: String
        var hit: String?
        /// For `after:` events: the state entry that armed it.
        var entry: Int?
    }

    private struct DragState {
        var variable: String
        var start: Double
        var stepIndex: Int
    }

    private struct StrokeState {
        var active = false
        var completed = false
        var progress = 0.0
        /// Where the stroke began, for its minimum travel.
        var origin = 0.0
        var tickIndex = 0
    }

    private func checkAfterTimers() {
        for (key, seconds) in afterTimers(currentState) where !firedAfters.contains(key) && now - enteredAt >= seconds - 1e-9 {
            firedAfters.insert(key)
            queue.append(QueuedEvent(name: key, entry: entryId))
        }
    }

    /// A play loop or event storm stops the scene either way (§17.1, §18.3). Before the first interaction it
    /// also falls back: the core logs `fallback <code>` and the host draws the fallback (it only listens).
    private func trip(_ code: String, at time: Double) {
        log.append(time, "error", code)
        held = true
        pendingPatternLogs = []
        if !hasInteracted {
            fallbackReason = code
            log.append(time, "fallback", code)
        }
        output?(.error(code))
    }

    private func drain() {
        var processed = 0
        while !queue.isEmpty {
            processed += 1
            if processed > Self.eventCap {
                queue.removeAll()
                stormed = true
                trip("eventStorm", at: now)
                return
            }
            let event = queue.removeFirst()
            process(event)
            if held {
                queue.removeAll()
                return
            }
        }
    }

    private func process(_ event: QueuedEvent) {
        // §21.6 (S2): a timer belongs to the entry that armed it.
        if let entry = event.entry, entry != entryId { return }
        let state = model.machine.states[currentState]
        if event.name == "tap" {
            // §5 tap fallthrough: `tap:<sel>` first, then `tap`; the global `on` only when the state had no match.
            if let hit = event.hit, let s = state, tryTapKeys(s.on, hit: hit) { return }
            if let list = state?.on["tap"], runTransitions(list, context: "tap") { return }
            if let hit = event.hit, tryTapKeys(model.machine.on, hit: hit) { return }
            if let list = model.machine.on["tap"] { _ = runTransitions(list, context: "tap") }
            return
        }
        if let list = state?.on[event.name], runTransitions(list, context: event.name) { return }
        if let list = model.machine.on[event.name] { _ = runTransitions(list, context: event.name) }
    }

    private func tryTapKeys(_ on: [String: [SceneTransition]], hit: String) -> Bool {
        for key in on.keys.sorted() where key.hasPrefix("tap:") {
            guard let list = on[key] else { continue }
            let targets = resolve(String(key.dropFirst(4)))
            guard targets.contains(where: { isAncestorOrSelf($0, of: hit) }) else { continue }
            if runTransitions(list, context: key) { return true }
        }
        return false
    }

    private func runTransitions(_ list: [SceneTransition], context: String) -> Bool {
        for transition in list {
            if let g = transition.guardCondition, !check(g) { continue }
            run(transition.actions, at: now, context: context)
            if let to = transition.to { enter(to) }
            return true
        }
        return false
    }

    private func check(_ g: SceneGuard) -> Bool {
        switch g {
        case .all(let list): return list.allSatisfy(check)
        case .any(let list): return list.contains(where: check)
        case .not(let inner): return !check(inner)
        case let .compare(variable, op, expr):
            let a = value(ofVar: variable)
            let b = resolve(expr)?.number ?? 0
            // §18.1: every comparison carries ε = 1e-9, so accumulated adds compare as authored.
            let e = 1e-9
            switch op {
            case "eq": return abs(a - b) <= e
            case "ne": return abs(a - b) > e
            case "lt": return a < b - e
            case "lte": return a <= b + e
            case "gt": return a > b + e
            default: return a >= b - e
            }
        }
    }

    private func enter(_ name: String) {
        guard let state = model.machine.states[name] else { return }
        exitCurrentState()
        currentState = name
        enteredAt = now
        entryId += 1
        firedAfters = []
        log.append(now, "state", name)
        output?(.stateEntered(name))
        run(state.enter, at: now, context: "enter")
        for item in state.whileItems {
            switch item {
            case .play(let clip): play(clip, at: now)
            case .effect(let spec): startEffect(spec, at: now, isWhile: true)
            case .haptic(.texture(let mapRef, let sharpness)):
                let id = nextEffectId
                nextEffectId += 1
                activeHapticTextures.append(id)
                output?(.hapticTextureStart(id: id, intensity: mapRef, sharpness: sharpness))
            case .haptic(let h): playHaptic(h, at: now)
            case .input, .driver: break
            }
        }
    }

    private func exitCurrentState() {
        for id in activeWhileEffects { output?(.effectStop(id: id)) }
        for id in activeHapticTextures { output?(.hapticTextureStop(id: id)) }
        activeWhileEffects = []
        activeHapticTextures = []
        drag = nil
        stroke = StrokeState()
        tiltTarget = (0, 0)
        // §21.2: a press held across the exit eases back to 0 (micro, 0.18 s), and no pressEnded is raised.
        if let variable = heldPress {
            heldPress = nil
            startTween(variable, to: 0, duration: 0.18, ease: .micro, event: nil)
        }
    }

    private func evaluateDrivers() {
        transientAdd = [:]
        guard let state = model.machine.states[currentState] else { return }
        for case let .driver(driver) in state.whileItems {
            switch driver {
            case let .follow(variable, node, path, map):
                let v = value(ofVar: variable)
                let span = map[1] - map[0]
                let u = span == 0 ? 0 : sceneClamp((v - map[0]) / span, 0, 1)
                addTransient(node, path, map[2] + (map[3] - map[2]) * u)
            case let .oscillate(node, path, amplitude, period):
                addTransient(node, path, amplitude * sin(2 * .pi * now / period))
            }
        }
    }

    private func addTransient(_ node: String, _ path: String, _ amount: Double) {
        let components: [String]
        switch path {
        case "position", "rotation", "scale": components = ["\(path).x", "\(path).y", "\(path).z"]
        default: components = [path]
        }
        for target in resolve(node) {
            for c in components { transientAdd["\(target)|\(c)", default: 0] += amount }
        }
    }

    // MARK: - Actions

    /// D18: a scene emits only these, from any context; claims stay in the 2D layer.
    private static let allowedEmits: Set<String> = ["setState", "setValue", "close"]

    private func run(_ actions: [SceneAction], at time: Double, context: String) {
        for action in actions {
            switch action {
            case .play(let clip): play(clip, at: time)
            case .stop(let clip): stop(clip)
            case let .varOp(op, entries):
                for (name, expr) in entries {
                    let operand = resolve(expr)?.number ?? 0
                    let current = value(ofVar: name)
                    let result: Double
                    switch op {
                    case "set": result = operand
                    case "add": result = current + operand
                    case "mul": result = current * operand
                    case "min": result = min(current, operand)
                    default: result = max(current, operand)
                    }
                    if result.isFinite {
                        vars[name] = result
                        // §21.8 (S4): the action is now the var's writer; a clip takes it back only when replayed.
                        varOwners[name] = playCounter
                    }
                }
            case .haptic(let h): playHaptic(h, at: time)
            case .effect(let spec): startEffect(spec, at: time, isWhile: false)
            case let .material(node, slot, color, texture):
                playCounter += 1
                for target in resolve(node) {
                    if let color, case .color(let c)? = resolve(color, context: target) {
                        setOverride("\(target)|material.\(slot).color", .color(c), playCounter)
                    }
                    if let texture { setOverride("\(target)|material.\(slot).texture", .text(texture), playCounter) }
                }
            case .emit(let payload):
                let type = payload.objectValue?["type"]?.stringValue ?? ""
                guard Self.allowedEmits.contains(type) else {
                    log.append(time, "error", "emitBlocked")
                    output?(.error("emitBlocked"))
                    continue
                }
                let key: String
                switch type {
                case "setState": key = payload.objectValue?["setState"]?.stringValue ?? ""
                case "setValue": key = payload.objectValue?["setValueKey"]?.stringValue ?? ""
                default: key = ""
                }
                log.append(time, "emit", key.isEmpty ? type : "\(type) \(key)")
                output?(.emit(payload))
            case let .handOff(node, elementId, duration, ease):
                let targets = resolve(node)
                // §21.4: a handOff on the empty set is a no-op, and is not logged.
                guard !targets.isEmpty else { continue }
                log.append(time, "handOff", "\(logDetail(node)) \(elementId)")
                for target in targets {
                    let from = pose(target).opacity
                    if duration <= 0 {
                        overrides["\(target)|opacity"] = (.number(0), Int.max)
                        overrides["\(target)|visible"] = (.number(0), Int.max)
                    } else {
                        fades[target] = InstanceFade(from: from, duration: duration, ease: ease)
                    }
                }
                output?(.handOff(targets: targets, elementId: elementId, duration: duration, ease: ease))
            case let .attach(node, to, keepWorld):
                // Both name exactly one instance at run time; anything else (or a cycle) is a no-op.
                let nodes = resolve(node)
                let parents = to.map { resolve($0) }
                // A primitive's own child (a pack's seal) is part of its primitive, not a node that can move alone.
                guard nodes.count == 1, let key = nodes.first, instance(key)?.def != nil, parents.map({ $0.count == 1 }) ?? true else { continue }
                let parent = parents?.first
                if let parent, isAncestorOrSelf(key, ofCurrent: parent) { continue }
                // Under a node scaled to 0 on any axis the kept pose has no answer: nothing moves, nothing is logged (§6).
                if let parent, worldTransform(parent).hasZeroScaleAxis { continue }
                attach(key, to: parent, keepWorld: keepWorld, at: time)
            case let .ifThen(g, then, otherwise):
                run(check(g) ? then : otherwise, at: time, context: context)
            }
        }
    }

    /// Haptic pattern entries still to fire, in schedule order (stable for equal times).
    private var pendingPatternLogs: [(time: Double, kind: String, intensity: Double)] = []

    private func firePatternLogs() {
        guard !pendingPatternLogs.isEmpty else { return }
        let due = pendingPatternLogs.enumerated()
            .filter { $0.element.time <= now + 1e-9 }
            .sorted { $0.element.time != $1.element.time ? $0.element.time < $1.element.time : $0.offset < $1.offset }
        for entry in due {
            let e = entry.element
            log.append(e.time, "haptic", "\(e.kind) \(Self.two(e.intensity))")
            output?(.haptic(kind: e.kind, intensity: e.intensity, delay: 0))
        }
        pendingPatternLogs.removeAll { $0.time <= now + 1e-9 }
    }

    private func playHaptic(_ h: SceneHaptic, at time: Double) {
        switch h {
        case let .impact(kind, intensity):
            let i = sceneClamp(intensity, 0, 1)
            log.append(time, "haptic", "\(kind) \(Self.two(i))")
            output?(.haptic(kind: kind, intensity: i, delay: max(0, time - now)))
        case .pattern(let entries):
            for e in entries.prefix(8) {
                let i = sceneClamp(e.intensity, 0, 1)
                let t = sceneClamp(e.t, 0, 2)
                // §20.3 (Q41): an entry is logged when it fires, stamped at its exact time. The host gets it
                // now, with its delay, so the device keeps the pattern's own timing.
                // §21.9: each entry is sent AND logged at the tick its time arrives; a freeze before then
                // cancels both.
                if t <= 1e-9 {
                    log.append(time, "haptic", "\(e.kind) \(Self.two(i))")
                    output?(.haptic(kind: e.kind, intensity: i, delay: max(0, time - now)))
                } else {
                    pendingPatternLogs.append((time + t, e.kind, i))
                }
            }
        case .texture:
            break
        }
    }

    private func startEffect(_ spec: SceneEffectSpec, at time: Double, isWhile: Bool) {
        let targets = spec.node.map { resolve($0) } ?? []
        // A node that resolves to nothing (§19.1) makes the effect a no-op, and nothing is logged.
        if spec.node != nil, targets.isEmpty { return }
        let detail = spec.node.map { logDetail($0) } ?? ""
        log.append(time, "effect", detail.isEmpty ? spec.preset : "\(spec.preset) \(detail)")
        let id = nextEffectId
        nextEffectId += 1
        if isWhile { activeWhileEffects.append(id) }
        output?(.effectStart(SceneEffectStart(
            id: id, preset: spec.preset, targets: targets,
            params: resolveParams(spec.params, context: targets.first), time: time, isWhile: isWhile)))
    }

    static func two(_ v: Double) -> String {
        String(format: "%.2f", (v * 100).rounded() / 100)
    }
}

func sceneClamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
    guard v.isFinite else { return lo }
    return min(max(v, lo), hi)
}

extension SceneColor {
    /// `#RRGGBBAA`.
    var hexString: String {
        func byte(_ c: Double) -> Int { Int((sceneClamp(c, 0, 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X%02X", byte(r), byte(g), byte(b), byte(a))
    }
}
