// The level-1 effect presets (scene-v1 §9) on SceneKit, ported from the gift-pack prototype.
// Every effect is driven by the core's logical clock, never by SCNActions, so a deterministic
// harness render shows the same frame at the same time.

#if canImport(UIKit) && canImport(SceneKit)
import SceneKit
import UIKit
import simd

/// One running effect. `tick` gets the seconds since start (and since stop, for while effects)
/// and returns false once the effect is finished.
@MainActor
final class SceneLiveEffect {
    let start: Double
    private(set) var stoppedAt: Double?
    var nodes: [SCNNode] = []
    var tick: (Double, Double?) -> Bool = { _, _ in false }
    var onRemove: () -> Void = {}

    init(start: Double) { self.start = start }

    func update(_ now: Double) -> Bool {
        tick(max(0, now - start), stoppedAt.map { max(0, now - $0) })
    }

    func stop(at now: Double) {
        if stoppedAt == nil { stoppedAt = now }
    }

    /// Particle systems stop first; their nodes go a beat later (a node removed with live particles crashes).
    func remove() {
        onRemove()
        onRemove = {}
        let doomed = nodes
        nodes = []
        for node in doomed { node.enumerateHierarchy { n, _ in n.removeAllParticleSystems() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            for node in doomed { node.removeFromParentNode() }
        }
    }
}

/// Clamped reads of an effect's resolved params.
struct SceneEffectParams {
    let raw: [String: SceneJSON]

    func number(_ key: String, _ fallback: Double, _ range: ClosedRange<Double>) -> Double {
        min(max(raw[key]?.numberValue ?? fallback, range.lowerBound), range.upperBound)
    }

    func bool(_ key: String, _ fallback: Bool) -> Bool {
        if case .bool(let b)? = raw[key] { return b }
        return fallback
    }

    func color(_ key: String, _ fallback: UIColor) -> UIColor {
        SceneTextures.color(raw[key]) ?? fallback
    }

    func colors(_ key: String) -> [UIColor] {
        raw[key]?.arrayValue?.compactMap { SceneTextures.color($0) } ?? []
    }

    func vec(_ key: String) -> SCNVector3? {
        guard let a = raw[key]?.arrayValue, a.count == 3, let x = a[0].numberValue, let y = a[1].numberValue, let z = a[2].numberValue else { return nil }
        return SCNVector3(Float(x), Float(y), Float(z))
    }

    func pair(_ key: String, _ fallback: (Double, Double)) -> (Double, Double) {
        guard let a = raw[key]?.arrayValue, a.count == 2, let x = a[0].numberValue, let y = a[1].numberValue else { return fallback }
        return (x, y)
    }
}

extension UIColor {
    fileprivate var isNearWhite: Bool {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return min(r, g, b) > 0.9
    }
}

@MainActor
extension SceneKitRenderer {

    // MARK: - Dispatch

    func startEffect(_ start: SceneEffectStart) {
        let effect = SceneLiveEffect(start: start.time)
        let p = SceneEffectParams(raw: start.params)
        let target = start.targets.first.flatMap { nodes[$0] }
        switch start.preset {
        case "particles.burst": burst(effect, p, target)
        case "particles.trail": trail(effect, p, target)
        case "particles.confetti": confetti(effect, p)
        case "flare": flare(effect, p, target)
        case "glow": glow(effect, p, target, isWhile: start.isWhile)
        case "ring": ring(effect, p, target)
        case "rays": rays(effect, p)
        case "screenFlash": screenFlash(effect, p)
        case "shake": shake(effect, p)
        case "punch": punch(effect, p)
        case "dissolve.tiles": dissolve(effect, p, key: start.targets.first)
        case "sheen": sheen(effect, p, target)
        case "tearLine": tearLine(effect, p, target)
        case "camera.motionBlur": motionBlurEffect(effect, p)
        case "afterimage": afterimage(effect, p, target)
        default: return
        }
        effects[start.id] = effect
        _ = effect.update(core.now)
    }

    private var particleCap: Int { max(1, core.model.budget.particles) }

    private func worldPosition(_ node: SCNNode?) -> SCNVector3 {
        node?.worldPosition ?? SCNVector3Zero
    }

    private func additive(_ contents: Any, tint: UIColor? = nil) -> SCNMaterial {
        Self.additiveMaterial(contents, tint: tint)
    }

    /// The additive, unlit material every light effect draws with (flare, glow, flashes, the tear line).
    static func additiveMaterial(_ contents: Any, tint: UIColor? = nil) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = contents
        if let tint { m.multiply.contents = tint }
        m.blendMode = .add
        m.writesToDepthBuffer = false
        return m
    }

    /// The shockwave ring's line: additive, lit by its own colour.
    static func ringMaterial(_ color: UIColor) -> SCNMaterial {
        let m = additiveMaterial(color)
        m.emission.contents = color
        return m
    }

    /// One of each material the effects can draw, for the warm-up: an effect's first frame must not be the one
    /// that compiles its shader. A colour that tints (`multiply`) or lights (`emission`) is a different program from
    /// none, so each material comes plain and tinted. `sprites` are the scene's effect images.
    static func effectWarmMaterials(sprites: [Any]) -> [(SCNMaterial, SCNGeometry)] {
        let tint = UIColor(red: 0.6, green: 0.9, blue: 1, alpha: 1)
        let plane = SCNPlane(width: 1, height: 1)
        var out: [(SCNMaterial, SCNGeometry)] = []
        for contents in sprites + [UIColor.white] {
            out.append((additiveMaterial(contents), plane))
            out.append((additiveMaterial(contents, tint: tint), plane))
        }
        let rays = raysMaterial()
        rays.multiply.contents = tint
        out.append((raysMaterial(), plane))
        out.append((rays, plane))
        out.append((ringMaterial(tint), SCNTorus(ringRadius: 0.9, pipeRadius: 0.007)))
        return out
    }

    private func plane(_ w: CGFloat, _ h: CGFloat, _ m: SCNMaterial) -> SCNNode {
        let g = SCNPlane(width: w, height: h)
        g.materials = [m]
        let n = SCNNode(geometry: g)
        n.categoryBitMask = Self.cardLight
        return n
    }

    static func easeOut(_ u: Double) -> Double { SceneEase.easeOut.value(u) }

    // MARK: - Particles

    /// A burst's particle system drawing `image` (the scene's `sparkle` or `streak` sprite, §25.7).
    static func template(streaks: Bool, size: Double, life: Double, image: Any) -> SCNParticleSystem {
        let p = SCNParticleSystem()
        p.particleImage = image
        p.emissionDuration = 0.05
        p.loops = false
        p.particleLifeSpan = CGFloat(life)
        p.particleLifeSpanVariation = CGFloat(life * 0.4)
        p.spreadingAngle = 180
        p.particleSize = CGFloat(size)
        p.particleSizeVariation = CGFloat(size * 0.5)
        p.blendMode = .additive
        p.isAffectedByGravity = false
        p.dampingFactor = 0.9
        if streaks {
            p.stretchFactor = 0.04
        } else {
            p.particleAngleVariation = 180
            p.particleAngularVelocity = 90
            p.particleAngularVelocityVariation = 180
        }
        let fade = CAKeyframeAnimation()
        fade.values = [1, 1, 0]
        fade.keyTimes = [0, 0.6, 1]
        fade.duration = 1
        p.propertyControllers = [.opacity: SCNParticlePropertyController(animation: fade)]
        return p
    }

    private func burst(_ effect: SceneLiveEffect, _ p: SceneEffectParams, _ target: SCNNode?) {
        let count = Int(p.number("count", 40, 1...600))
        let life = p.number("life", 0.8, 0.05...5)
        let speed = p.number("speed", 1, 0...10)
        let spread = p.number("spread", 1, 0...10)
        let color = p.color("color", .white)
        let streaks = p.bool("streaks", false)
        let rising = p.bool("rising", false)
        let size = p.number("size", 0.03, 0.001...0.5)
        let n = min(count, particleCap)
        let emitter = p.raw["emitter"]?.stringValue ?? "point"
        // `emitFor` spreads the births over time, paced on the effect's clock in exact one-shot chunks: SceneKit's own
        // timed emission (birthRate over emissionDuration) spawned about four times the count.
        var pace: ((Double) -> Void)?
        var emitSpan = 0.0
        if emitter == "edges", let target {
            let e = emitFor(p)
            pace = edgeBurst(effect, around: target, color: color, count: n, life: life, size: p.number("size", 0.008, 0.001...0.5),
                             stretch: p.number("stretch", 0.14, 0...2), jitter: p.number("sizeJitter", 0.5, 0...1),
                             emitFor: e)
            if pace != nil { emitSpan = e ?? 0 }
        } else {
            let system = Self.template(streaks: streaks, size: streaks ? size * 0.4 : size * 0.5, life: life, image: sprite(streaks ? "streak" : "sparkle"))
            Self.emitExactly(system, n)
            system.particleVelocity = CGFloat(speed)
            system.particleVelocityVariation = CGFloat(speed * 0.6)
            system.emitterShape = emitter == "ring" ? SCNTorus(ringRadius: 0.6, pipeRadius: 0.01) : SCNSphere(radius: CGFloat(spread * 0.15))
            system.particleColor = color
            system.acceleration = rising ? SCNVector3(0, 0.8, 0) : SCNVector3(0, -0.35, 0)
            // A spray along a cut (§25.16): born on a `line` of that width, thrown along `direction` within
            // `spreadAngle`, pulled down by `gravity`, its colour running through `colors` over its life.
            if let line = raw(p, "line") {
                system.emitterShape = SCNBox(width: CGFloat(line), height: 0.01, length: 0.01, chamferRadius: 0)
                system.birthLocation = .volume
            }
            if let d = p.vec("direction") { system.emittingDirection = d }
            // `sprite`: one of the scene's sprites (`smoke` for puffs); `box`: the emitter's size; `opacity`: the
            // peak a particle fades up to and back from; `blend`: `alpha` for soft puffs over the scene.
            if let name = p.raw["sprite"]?.stringValue { system.particleImage = sprite(name) }
            if let b = p.vec("box") {
                system.emitterShape = SCNBox(width: CGFloat(b.x), height: CGFloat(b.y), length: CGFloat(b.z), chamferRadius: 0)
                system.birthLocation = .volume
            }
            if p.raw["blend"]?.stringValue == "alpha" { system.blendMode = .alpha }
            if let peak = raw(p, "opacity") {
                let fade = CAKeyframeAnimation()
                fade.values = [0, peak, 0]
                fade.keyTimes = [0, 0.3, 1]
                fade.duration = 1
                system.propertyControllers = (system.propertyControllers ?? [:]).merging([.opacity: SCNParticlePropertyController(animation: fade)]) { $1 }
            }
            if let a = raw(p, "spreadAngle") { system.spreadingAngle = CGFloat(a) }
            if let g = raw(p, "gravity") { system.acceleration = SCNVector3(0, Float(-g), 0) }
            let ramp = p.colors("colors")
            if ramp.count >= 2 {
                let cool = CAKeyframeAnimation()
                cool.values = ramp
                cool.keyTimes = ramp.indices.map { NSNumber(value: Double($0) / Double(ramp.count - 1)) }
                cool.duration = 1
                system.propertyControllers = (system.propertyControllers ?? [:]).merging([.color: SCNParticlePropertyController(animation: cool)]) { $1 }
            }
            let holder = SCNNode()
            // `offset`: where it bursts, in world units from the target (a plume beside a cut, not on it).
            let at = worldPosition(target), off = p.vec("offset") ?? SCNVector3Zero
            holder.position = SCNVector3(at.x + off.x, at.y + off.y, at.z + off.z)
            scene.rootNode.addChildNode(holder)
            effect.nodes = [holder]
            if let e = emitFor(p), e > 0 {
                emitSpan = e
                pace = Self.pooledPacer(n, over: e, of: system, on: holder)
            } else {
                holder.addParticleSystem(system)
            }
        }
        // Live until the last birth has lived its longest life, so nothing is cut.
        let live = emitSpan + Self.liveAfterLastBirth(life: life)
        effect.tick = { t, _ in
            pace?(t)
            return t < live
        }
    }

    // MARK: - Exact counts (§9: a burst's `count` is exactly that many particles)

    /// How long a burst stays live after its last birth: the longest particle life, and never less than life + 0.6 s.
    /// SceneKit centres a variation on the value, so `life × 0.4` lives life × (1 ± 0.2): at most 1.2 × life (measured).
    static func liveAfterLastBirth(life: Double) -> Double { max(life + 0.6, life * 1.2) }

    /// How many of `count` are due `t` seconds into an emission over `seconds`: all of them from `seconds` on.
    static func due(_ count: Int, over seconds: Double, at t: Double) -> Int {
        guard seconds > 0, t < seconds else { return count }
        return min(count, max(0, Int(Double(count) * t / seconds)))
    }

    /// `count` split by `weights` with the largest-remainder rule, so the shares always total `count` (ties: first).
    static func shares(_ count: Int, _ weights: [Double]) -> [Int] {
        let total = weights.reduce(0, +)
        guard total > 0, count > 0 else { return weights.map { _ in 0 } }
        let exact = weights.map { Double(count) * $0 / total }
        var out = exact.map { Int($0) }
        let order = exact.indices.sorted { (exact[$0] - Double(out[$0]), -$0) > (exact[$1] - Double(out[$1]), -$1) }
        for i in order.prefix(count - out.reduce(0, +)) { out[i] += 1 }
        return out
    }

    /// The most one-shot systems a paced emitter adds up front.
    static let pacedSlots = 32

    /// Births `count` over `seconds` from one-shot copies of `system` added to `node` now, when the effect starts,
    /// each frozen (`speedFactor` 0: a frozen one-shot system births nothing). A tick fires the next copy with what
    /// is newly due by setting its birth rate and unfreezing it, so nothing is added to the scene mid-animation, where
    /// an add blocked the main thread on SceneKit's render thread (57-64 ms on an iPhone 14 Pro Max). The copies are
    /// spaced so the pool covers the whole span; if it ever runs out, a chunk is added as before, never lost.
    static func pooledPacer(_ count: Int, over seconds: Double, of system: SCNParticleSystem, on node: SCNNode) -> (Double) -> Void {
        let slots = max(1, min(pacedSlots, count, Int((seconds * 120).rounded(.up)) + 1))
        // Fired at most once per `spacing` from t = 0, the last copy is still idle when the span ends.
        let spacing = slots > 1 ? seconds / Double(slots - 1) : 0
        let pool: [SCNParticleSystem] = (0..<slots).compactMap { _ in
            guard let copy = system.copy() as? SCNParticleSystem else { return nil }
            emitExactly(copy, 0)
            copy.speedFactor = 0
            #if DEBUG
            willAddChunk?(copy)
            #endif
            node.addParticleSystem(copy)
            return copy
        }
        var fired = 0, born = 0
        return { t in
            // A copy fires at most once per `spacing` (always at the span's end), carrying whatever is due by then.
            guard born < count, t >= Double(fired) * spacing || t >= seconds else { return }
            let target = due(count, over: seconds, at: t)
            guard target > born else { return }
            let chunk = target - born
            born = target
            if fired < pool.count {
                let copy = pool[fired]
                fired += 1
                copy.birthRate = CGFloat(chunk)
                copy.speedFactor = system.speedFactor
            } else {
                emitChunk(of: system, chunk, on: node)
            }
        }
    }

    /// A clock-driven emitter: each call births what is newly due, through `emit`, until `count` are born.
    static func pacer(_ count: Int, over seconds: Double, emit: @escaping (Int) -> Void) -> (Double) -> Void {
        var born = 0
        return { t in
            let target = due(count, over: seconds, at: t)
            guard target > born else { return }
            emit(target - born)
            born = target
        }
    }

    /// One exact burst of `count` from a copy of `system`.
    static func emitChunk(of system: SCNParticleSystem, _ count: Int, on node: SCNNode) {
        guard count > 0, let chunk = system.copy() as? SCNParticleSystem else { return }
        emitExactly(chunk, count)
        #if DEBUG
        willAddChunk?(chunk)
        #endif
        node.addParticleSystem(chunk)
    }

    #if DEBUG
    /// Tests only: sees each paced chunk before it is added (a birth handler set after the add can miss it).
    nonisolated(unsafe) static var willAddChunk: ((SCNParticleSystem) -> Void)?
    #endif

    /// A param as served, unclamped: present or absent is the switch (a spray's `line`, `gravity`...).
    private func raw(_ p: SceneEffectParams, _ key: String) -> Double? { p.raw[key]?.numberValue }

    /// `emitFor` in seconds, clamped to 0...5 (§9a) so a served value can't keep an effect alive for hours.
    private func emitFor(_ p: SceneEffectParams) -> Double? { raw(p, "emitFor").map { min(max($0, 0), 5) } }

    /// Streaks born on the target's six edge segments, flying out and slowing to a stop: they frame it, never cover
    /// it. With `emitFor`, returns the pacer that births them over that time.
    private func edgeBurst(_ effect: SceneLiveEffect, around node: SCNNode, color: UIColor, count: Int, life: Double,
                           size: Double, stretch: Double, jitter: Double, emitFor: Double? = nil) -> ((Double) -> Void)? {
        let (wf, hf) = extent(of: node)
        let w = CGFloat(wf), h = CGFloat(hf)
        let side = wf / 2, top = hf / 2
        func bar(_ width: CGFloat, _ height: CGFloat) -> SCNGeometry { SCNBox(width: width, height: height, length: 0.01, chamferRadius: 0) }
        let edges: [(SCNVector3, SCNGeometry, SCNVector3, CGFloat, CGFloat)] = [
            (SCNVector3(0, top, 0), bar(w * 0.9, 0.01), SCNVector3(0, 1, 0), 0.34, 0.24),
            (SCNVector3(0, -top, 0), bar(w * 0.9, 0.01), SCNVector3(0, -1, 0), 0.6, 0.28),
            (SCNVector3(-side, hf / 4, 0), bar(0.01, h / 2), SCNVector3(-0.5, 0.866, 0), 0.32, 0.12),
            (SCNVector3(-side, -hf / 4, 0), bar(0.01, h / 2), SCNVector3(-0.5, -0.866, 0), 0.45, 0.12),
            (SCNVector3(side, hf / 4, 0), bar(0.01, h / 2), SCNVector3(0.5, 0.866, 0), 0.32, 0.12),
            (SCNVector3(side, -hf / 4, 0), bar(0.01, h / 2), SCNVector3(0.5, -0.866, 0), 0.45, 0.12),
        ]
        let counts = Self.shares(count, edges.map { Double($0.4) })
        var paced: [(Double) -> Void] = []
        for ((offset, shape, direction, speed, _), born) in zip(edges, counts) {
            let p = Self.template(streaks: true, size: size, life: 0.7, image: sprite("streak"))
            Self.emitExactly(p, born)
            p.emitterShape = shape
            p.birthLocation = .volume
            p.emittingDirection = direction
            p.spreadingAngle = 35
            p.particleVelocity = speed
            p.particleVelocityVariation = speed * 0.45
            p.dampingFactor = 2.5
            p.acceleration = SCNVector3(0, 0.35, 0)
            p.particleLifeSpanVariation = 0.15
            p.particleSizeVariation = CGFloat(size * jitter)
            // Streaks radiating from the edges (DM-7); `stretch` sets how long, `size` how thick.
            p.stretchFactor = CGFloat(stretch)
            p.particleColor = color
            let emitter = SCNNode()
            emitter.position = SCNVector3(offset.x, offset.y, 0.02)
            node.addChildNode(emitter)
            effect.nodes.append(emitter)
            // `emitFor`: born over that many seconds rather than at once, as a stream off each edge.
            if let e = emitFor, e > 0 {
                paced.append(Self.pooledPacer(born, over: e, of: p, on: emitter))
            } else {
                emitter.addParticleSystem(p)
            }
        }
        return paced.isEmpty ? nil : { t in paced.forEach { $0(t) } }
    }

    private func trail(_ effect: SceneLiveEffect, _ p: SceneEffectParams, _ target: SCNNode?) {
        guard let target else { return }
        let life = p.number("life", 0.6, 0.05...5)
        let system = Self.template(streaks: false, size: p.number("size", 0.02, 0.001...0.5) * 0.8, life: life, image: sprite("sparkle"))
        system.loops = true
        system.emissionDuration = 1
        system.birthRate = CGFloat(min(p.number("rate", 30, 0...400), Double(particleCap)))
        // Born on the target's own outline (v1's trail box is the card, 0.02 deep), so half the sparkles sit in
        // front of a printed face rather than all behind it.
        let (tw, th) = extent(of: target)
        system.emitterShape = SCNBox(width: CGFloat(tw > 0 ? tw : 0.9), height: CGFloat(th > 0 ? th : 1.2), length: 0.02, chamferRadius: 0)
        system.birthLocation = .surface
        system.particleVelocity = 0.15
        system.particleColor = p.color("color", UIColor(red: 1, green: 0.92, blue: 0.7, alpha: 1))
        system.particleColorVariation = SCNVector4(0.05, 0.1, 0.1, 0)
        let holder = SCNNode()
        target.addChildNode(holder)
        holder.addParticleSystem(system)
        effect.nodes = [holder]
        effect.tick = { _, sinceStop in
            guard let sinceStop else { return true }
            system.birthRate = 0
            return sinceStop < life + 0.3
        }
    }

    /// Tier flecks and white sparks that fall through the card zone (H-4): small, exact count, gone in `life`.
    private func confetti(_ effect: SceneLiveEffect, _ p: SceneEffectParams) {
        let count = min(Int(p.number("count", 60, 1...600)), particleCap)
        let life = p.number("life", 0.9, 0.1...5)
        let drift = p.number("drift", 0.3, 0...3)
        var colors = p.colors("colors")
        if colors.isEmpty { colors = [.white] }
        let holder = SCNNode()
        holder.position = SCNVector3(0, 1.25, 0.6)
        scene.rootNode.addChildNode(holder)
        for (i, color) in colors.enumerated() {
            let share = count / colors.count + (i < count % colors.count ? 1 : 0)
            guard share > 0 else { continue }
            let isSpark = color.isNearWhite
            let system = Self.template(streaks: false, size: isSpark ? 0.012 : 0.016, life: life, image: sprite("sparkle"))
            system.particleImage = isSpark ? sprite("sparkle") : sprite("shard")
            Self.emitExactly(system, share)
            system.emitterShape = SCNBox(width: 2.0, height: 0.05, length: 0.3, chamferRadius: 0)
            system.birthLocation = .volume
            system.particleLifeSpanVariation = CGFloat(life * 0.2)
            system.particleVelocity = CGFloat(0.3 + drift)
            system.particleVelocityVariation = CGFloat(0.2 + drift)
            system.emittingDirection = SCNVector3(0, -1, 0)
            system.spreadingAngle = 35
            system.acceleration = SCNVector3(0, -2.2, 0)
            system.dampingFactor = 0.4
            system.particleColor = color
            system.blendMode = isSpark ? .additive : .alpha
            holder.addParticleSystem(system)
        }
        effect.nodes = [holder]
        effect.tick = { t, _ in t < life * 1.2 + 0.3 }
    }

    /// Emits exactly `count` particles in one frame-sized puff: SceneKit integrates `birthRate` over each
    /// rendered step, so a short emission window over-births at a low frame rate. One burst of a fixed size fixes it.
    static func emitExactly(_ system: SCNParticleSystem, _ count: Int) {
        system.loops = false
        system.emissionDuration = 0
        system.birthRate = CGFloat(max(0, count))
        system.birthRateVariation = 0
        system.emissionDurationVariation = 0
    }

    // MARK: - Light

    private func flare(_ effect: SceneLiveEffect, _ p: SceneEffectParams, _ target: SCNNode?) {
        let from = p.number("from", 0.3, 0...4), to = p.number("to", 1.1, 0...4), life = p.number("life", 0.9, 0.1...5)
        // `width`/`height`: the flare's plane (a line across a cut when wide and short).
        let node = plane(CGFloat(p.number("width", 2.4, 0.01...10)), CGFloat(p.number("height", 2.4, 0.01...10)),
                         additive(sprite("flare"), tint: p.color("color", .white)))
        let at = worldPosition(target), depth = p.number("depth", -0.7, -5...5)
        node.position = SCNVector3(at.x, at.y, at.z + Float(depth))
        if depth > 0 { node.renderingOrder = 100 }
        scene.rootNode.addChildNode(node)
        effect.nodes = [node]
        let growTime = p.number("grow", 0.3, 0.01...5)
        effect.tick = { t, _ in
            let grow = min(t / growTime, 1)
            let s = Float(from + (to - from) * Self.easeOut(grow))
            node.scale = SCNVector3(s, s, 1)
            node.opacity = CGFloat(t <= growTime ? 1 : max(0, 1 - (t - growTime) / max(life - growTime, 0.01)))
            return t < life
        }
    }

    private func glow(_ effect: SceneLiveEffect, _ p: SceneEffectParams, _ target: SCNNode?, isWhile: Bool) {
        let size = p.number("size", 1.6, 0.1...6), opacity = p.number("opacity", 0.3, 0...1)
        let life = p.number("life", 1.2, 0.0...10)
        // `rise` and `fade`: seconds in and out; `depth`: from the target toward the camera (a bloom in front of a cut
        // is positive, a halo behind a card negative); `from` and `grow`: its scale growing to 1 over `grow` seconds.
        let rise = p.number("rise", 0.4, 0.001...5), fadeTime = p.number("fade", 0.6, 0.001...5), depth = p.number("depth", -0.3, -5...5)
        let from = p.number("from", 1, 0.01...4), growTime = p.number("grow", 0.3, 0.01...5)
        let node = plane(CGFloat(size), CGFloat(size * p.number("aspect", 1.375, 0.1...4)), additive(sprite("glow"), tint: p.color("color", .white)))
        if depth > 0 { node.renderingOrder = 100; node.geometry?.firstMaterial?.readsFromDepthBuffer = false }
        // A halo behind its target, facing the camera: it follows the target's position, never its turn, so an
        // edge-on card keeps a centred glow (match round 3, N2).
        node.constraints = [SCNBillboardConstraint()]
        scene.rootNode.addChildNode(node)
        effect.nodes = [node]
        // `follow: false` leaves the halo where its target was when it lit: it stays as the card moves off and
        // fades on its own (the reference's lingering halo).
        let follow = p.bool("follow", true)
        var placed = false
        let place = { [weak self] in
            guard let self, follow || !placed else { return }
            placed = true
            let at = self.worldPosition(target)
            node.position = SCNVector3(at.x, at.y, at.z + Float(depth))
            node.isHidden = target.map { $0.isHidden || $0.parent == nil } ?? false
        }
        place()
        effect.tick = { t, sinceStop in
            place()
            let up = min(t / rise, 1) * opacity
            let s = Float(from + (1 - from) * min(t / growTime, 1))
            node.scale = SCNVector3(s, s, 1)
            let carried = follow ? Double(target?.opacity ?? 1) : 1
            if let sinceStop { node.opacity = CGFloat(up * max(0, 1 - sinceStop / 0.3) * carried); return sinceStop < 0.3 }
            // §16.9: a one-shot glow holds for `life`, then fades over `fade` seconds.
            let fade = isWhile ? 1 : max(0, min(1, 1 - (t - life) / fadeTime))
            node.opacity = CGFloat(up * fade * carried)
            return isWhile || t < life + fadeTime
        }
    }

    private func ring(_ effect: SceneLiveEffect, _ p: SceneEffectParams, _ target: SCNNode?) {
        let from = p.number("from", 0.6, 0...4), to = p.number("to", 1.25, 0...4), life = p.number("life", 0.5, 0.05...5)
        // A thin shockwave line (DM-7), the reference's 4 pt stroke rather than a tube.
        let torus = SCNTorus(ringRadius: 0.9, pipeRadius: 0.007)
        torus.materials = [Self.ringMaterial(p.color("color", .white))]
        let node = SCNNode(geometry: torus)
        node.eulerAngles.x = .pi / 2
        let at = worldPosition(target)
        node.position = SCNVector3(at.x, at.y, at.z - 0.2)
        scene.rootNode.addChildNode(node)
        effect.nodes = [node]
        effect.tick = { t, _ in
            let u = min(t / life, 1)
            let s = Float(from + (to - from) * Self.easeOut(u))
            node.scale = SCNVector3(s, s, s)
            node.opacity = CGFloat(0.8 * (1 - u))
            return t < life
        }
    }

    /// Procedural rays (M11): an angular step on atan2 with a radial falloff, crisp at any size.
    private func rays(_ effect: SceneLiveEffect, _ p: SceneEffectParams) {
        let speed = p.number("speed", 6, -360...360), opacity = p.number("opacity", 0.35, 0...1)
        let rise = p.number("rise", 0.3, 0.001...5)
        let m = Self.raysMaterial()
        m.multiply.contents = p.color("color", .white)
        m.setValue(NSNumber(value: p.number("count", 16, 1...64)), forKey: "rayCount")
        // Screen-locked in camera space, centred at 45 % of the view's height, where the 2D payoff card sits
        // (round 2 M6); the cards and packs are gone by the payoff, so nothing in the scene needs the depth. Sized
        // from the camera's frustum every tick, so it reaches every edge at any aspect and through a camera move.
        let node = plane(1, 1, m)
        node.renderingOrder = -10
        cameraNode.addChildNode(node)
        effect.nodes = [node]
        let place = { [weak self] in
            guard let self, let camera = self.cameraNode.camera else { return }
            let (side, y) = Self.raysPlacement(fov: Double(camera.fieldOfView), direction: camera.projectionDirection,
                                              aspect: self.aspect, depth: Self.raysDepth)
            node.scale = SCNVector3(Float(side), Float(side), 1)
            node.position = SCNVector3(0, Float(y), -Float(Self.raysDepth))
        }
        place()
        effect.tick = { t, sinceStop in
            place()
            m.setValue(NSNumber(value: t * speed * .pi / 180), forKey: "rayPhase")
            let fade = sinceStop.map { max(0, 1 - $0 / 0.3) } ?? 1
            node.opacity = CGFloat(min(t / rise, 1) * opacity * fade)
            return sinceStop.map { $0 < 0.3 } ?? true
        }
    }

    static let raysDepth = 6.0

    /// The rays' square at `depth` in front of the camera: its side and its centre's height, centred at
    /// `centreFromTop` of the view and covering the whole view. `fov` is the camera's angle along `direction`.
    static func raysPlacement(fov: Double, direction: SCNCameraProjectionDirection, aspect: Double, depth: Double,
                              centreFromTop: Double = 0.45) -> (side: Double, y: Double) {
        let half = tan(max(5, min(fov, 120)) * .pi / 360) * depth
        let aspect = max(aspect, 0.05)
        let (halfWidth, halfHeight) = direction == .horizontal ? (half, half / aspect) : (half * aspect, half)
        let y = halfHeight * (1 - 2 * centreFromTop)
        // A square, so the rays stay round; a 5 % margin past the farthest edge.
        return (2 * max(halfWidth, halfHeight + abs(y)) * 1.05, y)
    }

    static func raysMaterial() -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = UIColor.white
        m.blendMode = .add
        m.writesToDepthBuffer = false
        m.shaderModifiers = [.surface: raysShader]
        m.setValue(NSNumber(value: 16.0), forKey: "rayCount")
        m.setValue(NSNumber(value: 0.0), forKey: "rayPhase")
        return m
    }

    static let raysShader = """
    #pragma arguments
    float rayCount;
    float rayPhase;
    #pragma body
    float2 q = _surface.diffuseTexcoord - float2(0.5, 0.5);
    float r = length(q) * 2.0;
    float a = atan2(q.y, q.x) + rayPhase;
    float f = fract(a / 6.2831853 * rayCount);
    float edge = fwidth(f) * 1.5 + 0.002;
    float ray = smoothstep(0.30 + edge, 0.30 - edge, abs(f - 0.5));
    float fall = (1.0 - smoothstep(0.05, 1.0, r)) * smoothstep(0.0, 0.08, r);
    float v = ray * fall;
    _surface.diffuse = float4(v, v, v, 1.0);
    """

    private func screenFlash(_ effect: SceneLiveEffect, _ p: SceneEffectParams) {
        let peak = p.number("peak", 0.85, 0...1), life = p.number("life", 0.32, 0.05...3)
        let m = additive(p.raw["color"] == nil ? UIColor.white : p.color("color", .white))
        m.readsFromDepthBuffer = false
        let node = plane(4, 8, m)
        node.position = SCNVector3(0, 0, -1)
        node.renderingOrder = 100
        cameraNode.addChildNode(node)
        effect.nodes = [node]
        effect.tick = { t, _ in
            let rise = 0.04
            node.opacity = CGFloat(t < rise ? peak * t / rise : peak * max(0, 1 - Self.easeOut((t - rise) / max(life - rise, 0.01))))
            return t < life
        }
    }

    // MARK: - Camera

    private func shake(_ effect: SceneLiveEffect, _ p: SceneEffectParams) {
        let amplitude = p.number("amplitude", 0.04, 0...0.5), duration = p.number("duration", 0.26, 0.01...3)
        effect.tick = { [weak self] t, _ in
            guard let self else { return false }
            guard t < duration else { self.shakeOffset = .zero; return false }
            let k = Float(amplitude * (1 - t / duration))
            // Deterministic jitter: the same frame shakes the same way in every run.
            self.shakeOffset = SIMD3(k * Float(sin(t * 97.0)), k * Float(sin(t * 71.0 + 1.3)), 0)
            return true
        }
        effect.onRemove = { [weak self] in self?.shakeOffset = .zero }
    }

    private func punch(_ effect: SceneLiveEffect, _ p: SceneEffectParams) {
        let degrees = p.number("degrees", 2.5, 0...30), inT = p.number("in", 0.07, 0.01...2), outT = p.number("out", 0.5, 0.01...3)
        effect.tick = { [weak self] t, _ in
            guard let self else { return false }
            if t < inT {
                self.fovOffset = degrees * Self.easeOut(t / inT)
            } else if t < inT + outT {
                self.fovOffset = degrees * (1 - SceneEase.easeInOut.value((t - inT) / outT))
            } else {
                self.fovOffset = 0
                return false
            }
            return true
        }
        effect.onRemove = { [weak self] in self?.fovOffset = 0 }
    }

    /// §25.16 (proposed): fading copies of the target where it was `lag` seconds ago, and twice that, and so on: the
    /// blurred ghosts a fast turn leaves on a camera, drawn whether or not the platform has motion blur.
    private func afterimage(_ effect: SceneLiveEffect, _ p: SceneEffectParams, _ target: SCNNode?) {
        guard let target, let parent = target.parent else { return }
        let count = Int(p.number("count", 2, 1...6)), lag = p.number("lag", 0.033, 0.005...0.5), opacity = p.number("opacity", 0.35, 0...1)
        let ghosts: [SCNNode] = (0..<count).map { _ in
            let g = target.clone()
            g.name = nil
            g.enumerateHierarchy { n, _ in n.removeAllParticleSystems(); n.name = nil }
            g.isHidden = true
            parent.addChildNode(g)
            return g
        }
        effect.nodes = ghosts
        var history: [(t: Double, transform: SCNMatrix4)] = []
        effect.tick = { t, sinceStop in
            history.append((t, target.transform))
            history.removeAll { $0.t < t - lag * Double(count) - 0.1 }
            for (i, g) in ghosts.enumerated() {
                let at = t - lag * Double(i + 1)
                guard let past = history.last(where: { $0.t <= at }) else { g.isHidden = true; continue }
                g.transform = past.transform
                g.isHidden = target.isHidden
                let fade = sinceStop.map { max(0, 1 - $0 / 0.15) } ?? 1
                g.opacity = CGFloat(opacity * fade * pow(0.6, Double(i))) * target.opacity
            }
            return sinceStop.map { $0 < 0.15 } ?? true
        }
    }

    private func motionBlurEffect(_ effect: SceneLiveEffect, _ p: SceneEffectParams) {
        let intensity = p.number("intensity", 0.35, 0.001...1)
        let life = p.raw["life"]?.numberValue
        effect.tick = { [weak self] t, sinceStop in
            guard let self else { return false }
            if sinceStop != nil || life.map({ t >= $0 }) == true { self.motionBlur = 0.001; return false }
            self.motionBlur = intensity
            return true
        }
        effect.onRemove = { [weak self] in self?.motionBlur = 0.001 }
    }

    // MARK: - Card looks

    /// The back breaks into a grid of tiles that fly off from a corner, the printed face beneath. The
    /// tile program takes every param as a uniform, so the one built (and warmed) at load serves every card.
    private func dissolve(_ effect: SceneLiveEffect, _ p: SceneEffectParams, key: String?) {
        guard let key, let node = nodes[key], let (slab, box) = cardSlab(node).map({ ($0.geometry, $0.size) }), slab.materials.count == 3,
              let back = slotMaterial(key, "back"), let face = slotMaterial(key, "face"),
              let tile = tileMaterials[key] else { return }
        let grid = p.pair("grid", (12, 17))
        let cols = Int(min(max(grid.0, 2), 32)), rows = Int(min(max(grid.1, 2), 48))
        let stagger = p.number("stagger", 0.016, 0...0.2)
        let life = p.pair("life", (0.30, 0.52))
        let origin = Self.originCode(p.raw["origin"]?.stringValue ?? "bottomRight")
        Self.dress(tile, as: back)
        Self.setTileUniforms(tile, cols: cols, rows: rows, stagger: stagger, life: life, white: p.number("whiteFraction", 0.3, 0...1),
                             origin: origin, aspect: Double(box.height / box.width), clock: 0)
        // A copy: the cached grid is shared, and its materials are per card (P2-1).
        let tiles = SCNNode(geometry: Self.tileGrid(cols: cols, rows: rows, width: CGFloat(box.width), height: CGFloat(box.height)).copy() as? SCNGeometry)
        tiles.geometry?.materials = [tile]
        tiles.categoryBitMask = Self.cardLight
        tiles.position = SCNVector3(0, 0, Float(box.thickness / 2) + 0.0008)
        let facePlane = SCNNode(geometry: SCNPlane(width: CGFloat(box.width), height: CGFloat(box.height)))
        (facePlane.geometry as? SCNPlane)?.cornerRadius = CGFloat(box.radius)
        facePlane.geometry?.materials = [face]
        facePlane.position = SCNVector3(0, 0, Float(box.thickness / 2) + 0.0002)
        facePlane.categoryBitMask = Self.cardLight
        facePlane.name = "\(key)#face"
        node.addChildNode(facePlane)
        node.addChildNode(tiles)
        slab.materials = Array(repeating: Self.clearMaterial, count: 3)
        dissolved.insert(key)
        let total = Double(cols + rows) * stagger + life.1 + 0.1
        effect.nodes = [tiles]
        effect.tick = { t, _ in
            tile.setValue(NSNumber(value: t), forKey: "tileClock")
            return t < total
        }
    }

    static let clearMaterial: SCNMaterial = {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = UIColor.clear
        m.transparency = 0
        m.writesToDepthBuffer = false
        return m
    }()

    private static var tileGrids: [String: SCNGeometry] = [:]

    /// The tile grid, laid out as an `SCNPlane` (u right, v down); UVs sit a hair inside each cell. Cached.
    static func tileGrid(cols: Int, rows: Int, width: CGFloat, height: CGFloat) -> SCNGeometry {
        let cacheKey = "\(cols)x\(rows)@\(width)x\(height)"
        if let made = tileGrids[cacheKey] { return made }
        var positions: [SCNVector3] = [], normals: [SCNVector3] = [], uvs: [CGPoint] = [], indices: [UInt32] = []
        let w = Float(width), h = Float(height), inset: Float = 0.004
        for row in 0..<rows {
            for col in 0..<cols {
                let u0 = Float(col) / Float(cols), u1 = Float(col + 1) / Float(cols)
                let v0 = Float(row) / Float(rows), v1 = Float(row + 1) / Float(rows)
                let base = UInt32(positions.count)
                for (u, v) in [(u0, v0), (u1, v0), (u1, v1), (u0, v1)] {
                    positions.append(SCNVector3((u - 0.5) * w, (0.5 - v) * h, 0))
                    normals.append(SCNVector3(0, 0, 1))
                    let du = (u == u0 ? inset : -inset) / Float(cols), dv = (v == v0 ? inset : -inset) / Float(rows)
                    uvs.append(CGPoint(x: CGFloat(u + du), y: CGFloat(v + dv)))
                }
                indices += [base, base + 3, base + 2, base, base + 2, base + 1]
            }
        }
        let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: positions), SCNGeometrySource(normals: normals),
                                             SCNGeometrySource(textureCoordinates: uvs)],
                                   elements: [SCNGeometryElement(indices: indices, primitiveType: .triangles)])
        if tileGrids.count < 16 { tileGrids[cacheKey] = geometry }
        return geometry
    }

    /// Origin per axis: 0 = the low edge (left, top), 1 = the high edge (right, bottom), 2 = the centre.
    static func originCode(_ origin: String) -> (Double, Double) {
        switch origin {
        case "bottomLeft": return (0, 1)
        case "topRight": return (1, 0)
        case "topLeft": return (0, 0)
        case "center": return (2, 2)
        default: return (1, 1)
        }
    }

    /// A tile material shaped like `back` (lighting, emission) with the dissolve program on it.
    /// The tiles ARE the back, as tinted now.
    static func dress(_ tile: SCNMaterial, as back: SCNMaterial) {
        tile.diffuse.contents = back.diffuse.contents
        tile.multiply.contents = back.multiply.contents
        tile.emission.contents = back.emission.contents
        tile.emission.intensity = back.emission.intensity
    }

    static func tileMaterial(like back: SCNMaterial) -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = back.lightingModel
        m.diffuse.contents = back.diffuse.contents
        m.emission.contents = back.emission.contents
        m.emission.intensity = back.emission.intensity
        m.metalness.contents = back.metalness.contents
        m.roughness.contents = back.roughness.contents
        m.isDoubleSided = true
        m.shaderModifiers = [.geometry: tileFlight, .surface: tileShade]
        // The tiles ARE the back: they keep its print sheen (match round 7, N38: it popped off at the dissolve).
        if let sheen = back.shaderModifiers?[.fragment] {
            m.shaderModifiers?[.fragment] = sheen
            for k in ["sheenStrength", "sheenWidth", "sheenTurn"] { if let v = back.value(forKey: k) { m.setValue(v, forKey: k) } }
        }
        setTileUniforms(m, cols: 12, rows: 17, stagger: 0.016, life: (0.30, 0.52), white: 0.3, origin: (1, 1), aspect: 1.4, clock: 0)
        return m
    }

    static func setTileUniforms(
        _ m: SCNMaterial, cols: Int, rows: Int, stagger: Double, life: (Double, Double), white: Double,
        origin: (Double, Double), aspect: Double, clock: Double
    ) {
        let values: [String: Double] = [
            "tileCols": Double(cols), "tileRows": Double(rows), "tileStagger": stagger, "tileLifeMin": life.0,
            "tileLifeSpan": max(0, life.1 - life.0), "tileWhite": white, "tileOriginX": origin.0, "tileOriginY": origin.1,
            "cardHeight": aspect, "tileClock": clock,
        ]
        for (k, v) in values { m.setValue(NSNumber(value: v), forKey: k) }
    }

    private static let tileCommon = """
    float2 grid = float2(tileCols, tileRows);
    float dxs = tileOriginX < 0.5 ? cell.x : (tileOriginX < 1.5 ? grid.x - 1.0 - cell.x : abs(cell.x - (grid.x - 1.0) * 0.5));
    float dys = tileOriginY < 0.5 ? cell.y : (tileOriginY < 1.5 ? grid.y - 1.0 - cell.y : abs(cell.y - (grid.y - 1.0) * 0.5));
    float delay = (dxs + dys * 0.8) * tileStagger;
    float h1 = fract(sin(dot(cell, float2(12.9898, 78.233))) * 43758.5453);
    float p = clamp((tileClock - delay) / (tileLifeMin + tileLifeSpan * h1), 0.0, 1.0);
    """

    static let tileFlight = """
    #pragma arguments
    float tileClock;
    float cardHeight;
    float tileCols;
    float tileRows;
    float tileStagger;
    float tileLifeMin;
    float tileLifeSpan;
    float tileOriginX;
    float tileOriginY;
    #pragma body
    float2 cell = floor(_geometry.texcoords[0] * float2(tileCols, tileRows));
    \(tileCommon)
    float h2 = fract(sin(dot(cell, float2(39.3468, 11.1350))) * 24634.6345);
    float e = p * p * (1.6 - 0.6 * p);
    float2 c = float2((cell.x + 0.5) / grid.x - 0.5, (0.5 - (cell.y + 0.5) / grid.y) * cardHeight);
    float ox = tileOriginX < 0.5 ? -0.5 : (tileOriginX < 1.5 ? 0.5 : 0.0);
    float oy = tileOriginY < 0.5 ? 0.5 * cardHeight : (tileOriginY < 1.5 ? -0.5 * cardHeight : 0.0);
    float2 away = normalize(c - float2(ox, oy) + float2(0.0001, 0.0001));
    float spread = (h2 - 0.5) * 1.1;
    float2 dir = float2(away.x * cos(spread) - away.y * sin(spread), away.x * sin(spread) + away.y * cos(spread));
    float dist = (0.12 + 0.36 * h2) * e;
    float s = p >= 1.0 ? 0.0 : mix(1.0, 0.2, e);
    float rot = (h1 > 0.5 ? 1.0 : -1.0) * 1.5708 * e;
    float2 local = _geometry.position.xy - c;
    local = float2(local.x * cos(rot) - local.y * sin(rot), local.x * sin(rot) + local.y * cos(rot)) * s;
    _geometry.position.xyz = float3(c + local + dir * dist, 0.3 * dist);
    """

    static let tileShade = """
    #pragma arguments
    float tileClock;
    float tileCols;
    float tileRows;
    float tileStagger;
    float tileLifeMin;
    float tileLifeSpan;
    float tileOriginX;
    float tileOriginY;
    float tileWhite;
    #pragma body
    float2 cell = floor(_surface.diffuseTexcoord * float2(tileCols, tileRows));
    \(tileCommon)
    float white = step(fract(h1 * 7.13), tileWhite);
    float warmth = 1.0 + 0.3 * clamp(tileClock / 0.3, 0.0, 1.0);
    _surface.diffuse.rgb = mix(min(_surface.diffuse.rgb * warmth, float3(1.0)), float3(1.0), white * smoothstep(0.0, 0.35, p));
    """

    /// A light that runs round the revealed card's frame each period, plus a faint glint (capped).
    private func sheen(_ effect: SceneLiveEffect, _ p: SceneEffectParams, _ target: SCNNode?) {
        guard let target, let box = cardSlab(target)?.size else {
            effect.tick = { _, s in s == nil }
            return
        }
        let period = p.number("period", 1.6, 0.2...10), cap = p.number("cap", 0.08, 0...0.2)
        let m = Self.sheenMaterial()
        m.setValue(NSNumber(value: Double(box.height / box.width)), forKey: "sheenAspect")
        let plane = SCNPlane(width: CGFloat(box.width), height: CGFloat(box.height))
        plane.cornerRadius = CGFloat(box.radius)
        plane.materials = [m]
        let node = SCNNode(geometry: plane)
        node.position = SCNVector3(0, 0, Float(box.thickness / 2) + 0.0012)
        node.categoryBitMask = Self.cardLight
        target.addChildNode(node)
        effect.nodes = [node]
        effect.tick = { t, sinceStop in
            let phase = (t / period).truncatingRemainder(dividingBy: 1)
            m.setValue(NSNumber(value: phase), forKey: "sheenPhase")
            m.setValue(NSNumber(value: cap * pow(max(0, sin(t / (period * 2) * 2 * .pi)), 6)), forKey: "glint")
            if let sinceStop { node.opacity = CGFloat(max(0, 1 - sinceStop / 0.2)); return sinceStop < 0.2 }
            return true
        }
    }

    static func sheenMaterial() -> SCNMaterial {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = UIColor.white
        m.blendMode = .add
        m.writesToDepthBuffer = false
        m.shaderModifiers = [.surface: edgeSheenShader]
        for k in ["sheenAspect", "sheenPhase", "glint"] { m.setValue(NSNumber(value: 0.0), forKey: k) }
        return m
    }

    static let edgeSheenShader = """
    #pragma arguments
    float sheenAspect;
    float sheenPhase;
    float glint;
    #pragma body
    float2 uv = _surface.diffuseTexcoord;
    float edgeDist = min(min(uv.x, 1.0 - uv.x), min(uv.y, 1.0 - uv.y) * sheenAspect);
    float frame = 1.0 - smoothstep(0.018, 0.034, edgeDist);
    float s = uv.x + uv.y * sheenAspect * 0.55;
    float centre = mix(-0.35, 1.0 + sheenAspect * 0.55 + 0.35, sheenPhase);
    float band = exp(-pow((s - centre) / 0.16, 2.0));
    float light = frame * band * 0.75 + band * glint;
    _surface.diffuse = float4(light, light, light, 1.0);
    """

    /// The cut's glowing line, as long as the stroke has run, with a pulsing hot spot where it starts.
    private func tearLine(_ effect: SceneLiveEffect, _ p: SceneEffectParams, _ target: SCNNode?) {
        guard let target else { return }
        let (w, _) = extent(of: target)
        let progressVar = p.raw["progress"]?.stringValue
        let mapRef: SceneMapRef? = p.raw["progress"]?.objectValue.flatMap { o in
            guard let v = o["var"]?.stringValue, let m = o["map"]?.arrayValue?.compactMap(\.numberValue), m.count == 4 else { return nil }
            return SceneMapRef(variable: v, map: m)
        }
        let line = SCNNode()
        line.position = SCNVector3(0, 0, 0.006)
        for (height, image, tint) in [(CGFloat(0.12), sprite("flare"), UIColor(red: 0.85, green: 0.93, blue: 1, alpha: 1)),
                                      (CGFloat(0.014), UIColor.white as Any, UIColor(red: 0.85, green: 0.95, blue: 1, alpha: 1))] {
            line.addChildNode(plane(CGFloat(w), height, additive(image, tint: tint)))
        }
        let spot = plane(0.16, 0.16, additive(sprite("glow")))
        spot.position = SCNVector3(-w / 2 + 0.04, 0, 0.008)
        target.addChildNode(line)
        if p.bool("hotSpot", true) { target.addChildNode(spot) }
        effect.nodes = [line, spot]
        effect.tick = { [weak self] t, sinceStop in
            guard let self else { return false }
            let raw: Double
            if let mapRef { raw = self.mapped(mapRef) } else { raw = progressVar.map { self.core.value(ofVar: $0) } ?? 0 }
            let progress = Float(min(max(raw, 0), 1))
            line.scale = SCNVector3(max(progress, 0.002), 1, 1)
            line.position.x = (progress / 2 - 0.5) * w
            line.opacity = progress > 0.001 ? 1 : 0
            spot.opacity = progress > 0.001 ? 0 : CGFloat(0.55 + 0.3 * sin(t * 4))
            if let sinceStop {
                line.opacity *= CGFloat(max(0, 1 - sinceStop / 0.2))
                return sinceStop < 0.2
            }
            return true
        }
    }
}
#endif
