// scene-v1 §10 handOff flight: each handed card flies onto its 2D element's frame, then the element takes its place.
// Renderer-only: the core still runs its handOff fade and logs it; for a card it flies, the renderer overrides the
// node's transform and opacity until the swap. A card whose target can't be flown to dissolves instead.

#if canImport(UIKit) && canImport(SceneKit)
import SceneKit
import UIKit
import simd

@MainActor
final class SceneHandOffFlight {
    /// The target's frame in the scene view's points, or nil while it is not laid out.
    var frameOf: (String) -> CGRect? = { _ in nil }
    /// Sets a target's opacity (nil: as authored).
    var setTargetOpacity: (String, Double?) -> Void = { _, _ in }
    #if DEBUG
    /// Each flown card at its swap frame: its projected bounds and its target's frame, in view points.
    var onArrive: ((_ key: String, _ projected: CGRect, _ target: CGRect) -> Void)?
    #endif

    /// Frames a flight waits for its target's frame before it dissolves instead.
    static let maxWaitFrames = 3

    private struct Pose {
        var position: SIMD3<Float>
        var scale: SIMD3<Float>
        var orientation: simd_quatf
    }

    private struct Flight {
        let key: String
        let elementId: String
        let end: Double
        let ease: SceneEase
        let start: Double
        var waited = 0
        var flyStart: Double?
        var from: Pose?
        var to: Pose?
        var dissolving = false
        var arrived = false
    }

    private var flights: [Flight] = []

    /// The nodes a flight is moving now: the renderer's pose for them is overridden after each update.
    var flying: Set<String> { Set(flights.filter { $0.from != nil }.map(\.key)) }

    func begin(targets: [String], elementId: String, duration: Double, ease: SceneEase, now: Double) {
        // The target stays hidden until its card lands on it (or dissolves in).
        setTargetOpacity(elementId, 0)
        for key in targets {
            flights.removeAll { $0.key == key }
            flights.append(Flight(key: key, elementId: elementId, end: now + max(0, duration), ease: ease, start: now))
        }
    }

    /// Advances every flight one rendered frame, after the renderer has applied the core's poses.
    func step(now: Double, nodes: [String: SCNNode], view: SCNView) {
        guard !flights.isEmpty else { return }
        var finished: [Int] = []
        for i in flights.indices {
            var f = flights[i]
            defer { flights[i] = f }
            guard let node = nodes[f.key] else { f.dissolving = true; dissolve(&f, now: now, finished: &finished, index: i); continue }
            if f.from == nil, !f.dissolving {
                if let rect = frameOf(f.elementId), let to = Self.endPose(for: node, onto: rect, in: view) {
                    f.from = Pose(position: node.simdPosition, scale: node.simdScale, orientation: node.simdOrientation)
                    f.to = to
                    f.flyStart = now
                } else {
                    f.waited += 1
                    if f.waited > Self.maxWaitFrames {
                        f.dissolving = true
                        Logger.debug(.presentation, "[SCENE] handOff \(f.key) → \(f.elementId): no target frame, dissolving")
                    }
                }
            }
            if f.dissolving {
                dissolve(&f, now: now, finished: &finished, index: i)
                continue
            }
            guard let from = f.from, let to = f.to, let flyStart = f.flyStart else {
                // Still waiting for the frame: the card holds where the core put it, fully opaque.
                node.opacity = 1
                continue
            }
            if f.arrived {
                // Frame k + 1: the element shows, so the card goes (the core already faded it out).
                finished.append(i)
                continue
            }
            let span = f.end - flyStart
            let u = span > 0 ? min(1, max(0, (now - flyStart) / span)) : 1
            let e = Float(f.ease.value(u))
            node.simdPosition = simd_mix(from.position, to.position, SIMD3(repeating: e))
            node.simdScale = simd_mix(from.scale, to.scale, SIMD3(repeating: e))
            node.simdOrientation = simd_slerp(from.orientation, to.orientation, e)
            node.opacity = 1
            node.isHidden = false
            if u >= 1 {
                // Frame k: the card sits exactly on the element and the element shows under it. One shared frame,
                // never a hole, whichever of SceneKit and SwiftUI commits first.
                f.arrived = true
                setTargetOpacity(f.elementId, nil)
                #if DEBUG
                if let rect = frameOf(f.elementId) { onArrive?(f.key, Self.projectedBounds(of: node, in: view), rect) }
                #endif
            }
        }
        for i in finished.sorted(by: >) { flights.remove(at: i) }
    }

    #if DEBUG
    /// DEBUG, with `SceneFramesOut`: appends one landing to Documents/handoff-<scene>.json (residuals in points).
    static func recordArrival(scene: String, key: String, projected: CGRect, target: CGRect) {
        guard SDUIDevConfig.launchArgumentValue("-SceneFramesOut") != nil,
              let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let file = dir.appendingPathComponent("handoff-\(scene).json")
        var rows = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [[String: Any]] ?? []
        rows.append([
            "key": key, "writtenAt": Date().timeIntervalSince1970,
            "projected": [projected.minX, projected.minY, projected.width, projected.height],
            "target": [target.minX, target.minY, target.width, target.height],
            "residual": ["x": projected.minX - target.minX, "y": projected.minY - target.minY,
                         "w": projected.width - target.width, "h": projected.height - target.height],
        ])
        if let data = try? JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted]) { try? data.write(to: file) }
        Logger.debug(.presentation, "[SCENE] handOff \(key) landed: residual x \(projected.minX - target.minX) y \(projected.minY - target.minY) w \(projected.width - target.width) h \(projected.height - target.height)")
    }
    #endif

    func reset() {
        for f in flights { setTargetOpacity(f.elementId, nil) }
        flights.removeAll()
    }

    /// §4: the core fades the card out; the element fades in over the same window and ease.
    private func dissolve(_ f: inout Flight, now: Double, finished: inout [Int], index: Int) {
        let span = f.end - f.start
        let u = span > 0 ? min(1, max(0, (now - f.start) / span)) : 1
        setTargetOpacity(f.elementId, u >= 1 ? nil : f.ease.value(u))
        if u >= 1 { finished.append(index) }
    }

    // MARK: - Geometry

    /// Where the card lands, in its parent's space: the target's centre on the world plane z = 0, scaled so its width
    /// covers the target's, rotation flat but for its turn about y. nil when the projection is degenerate.
    private static func endPose(for node: SCNNode, onto rect: CGRect, in view: SCNView) -> Pose? {
        guard view.bounds.contains(CGPoint(x: rect.midX, y: rect.midY)),
              view.pointOfView?.camera?.usesOrthographicProjection == false,
              let centre = onPlane(CGPoint(x: rect.midX, y: rect.midY), view),
              let edge = onPlane(CGPoint(x: rect.maxX, y: rect.midY), view) else { return nil }
        let box = node.geometry?.boundingBox ?? node.boundingBox
        let width = Float(box.max.x - box.min.x)
        guard width > 0 else { return nil }
        let worldScale = 2 * simd_length(edge - centre) / width
        let parent = node.parent
        let parentScale = parent.map { simd_length(simd_make_float3($0.simdWorldTransform.columns.0)) } ?? 1
        guard parentScale > 0 else { return nil }
        let position = parent?.simdConvertPosition(centre, from: nil) ?? centre
        let s = worldScale / parentScale
        let yaw = node.simdEulerAngles.y
        return Pose(position: position, scale: SIMD3(repeating: s), orientation: simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0)))
    }

    /// The point under a view point on the world plane z = 0.
    private static func onPlane(_ point: CGPoint, _ view: SCNView) -> SIMD3<Float>? {
        let near = SIMD3<Float>(view.unprojectPoint(SCNVector3(Float(point.x), Float(point.y), 0)))
        let far = SIMD3<Float>(view.unprojectPoint(SCNVector3(Float(point.x), Float(point.y), 1)))
        let dz = far.z - near.z
        guard abs(dz) > 1e-6 else { return nil }
        let t = -near.z / dz
        guard t.isFinite, t >= 0 else { return nil }
        return near + (far - near) * t
    }

    /// A node's on-screen bounds: its bounding box corners projected through the view.
    static func projectedBounds(of node: SCNNode, in view: SCNView) -> CGRect {
        let box = node.geometry?.boundingBox ?? node.boundingBox
        var minX = CGFloat.infinity, minY = CGFloat.infinity, maxX = -CGFloat.infinity, maxY = -CGFloat.infinity
        for x in [box.min.x, box.max.x] {
            for y in [box.min.y, box.max.y] {
                for z in [box.min.z, box.max.z] {
                    let world = node.simdConvertPosition(SIMD3(x, y, z), to: nil)
                    let p = view.projectPoint(SCNVector3(world))
                    minX = min(minX, CGFloat(p.x)); maxX = max(maxX, CGFloat(p.x))
                    minY = min(minY, CGFloat(p.y)); maxY = max(maxY, CGFloat(p.y))
                }
            }
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
#endif
