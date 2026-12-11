// Level 2's closed-form math (deform, Catmull-Rom, ballistic, camera follow and distance), a line-for-line port of
// the backend's reference `level2math.ts`, so both SDKs log and draw the same numbers. Pure Swift, doubles only.

import Foundation

enum SceneMotionMath {
    // MARK: - Deform (§4)

    /// One point and its normal bent by `d` in the node's local space; `extent` is L, the surface's length along the axis.
    static func deform(_ d: SceneDeform, extent: Double, point: SceneVec3, normal: SceneVec3 = SceneVec3(0, 0, 1))
        -> (point: SceneVec3, normal: SceneVec3) {
        let ui = d.axis
        let u = point[ui], z = point.z
        func place(_ u2: Double, _ z2: Double, _ turn: Double) -> (SceneVec3, SceneVec3) {
            var p = point
            p[ui] = u2
            p.z = z2
            // The normal turns by `turn` radians in the (u, z) plane, the rotation the surface took.
            var n = normal
            let nu = normal[ui], nz = normal.z
            n[ui] = nu * cos(turn) - nz * sin(turn)
            n.z = nu * sin(turn) + nz * cos(turn)
            return (p, n)
        }
        if d.kind == .bend {
            let theta = (d.angle * .pi / 180) * d.progress
            if abs(theta) < 1e-6 { return place(u, z, 0) }
            let k = theta / extent
            let phi = k * u
            let r = 1 / k
            return place(sin(phi) * (r - z), r - cos(phi) * (r - z), phi)
        }
        let radius = d.radius
        let s = d.fromMax ? extent / 2 - u : u + extent / 2
        let sf = d.progress * extent
        let a = sf - s
        if a <= 0 { return place(u, z, 0) }
        let alpha = a / radius
        let s2: Double, z2: Double, turn: Double
        // The sheet wraps a cylinder of `radius` centred at (s_f, radius); a point z off the sheet sits at radius − z.
        if d.kind == .peel && alpha > .pi {
            s2 = sf + (a - .pi * radius)
            z2 = 2 * radius - z
            turn = .pi
        } else {
            s2 = sf - (radius - z) * sin(alpha)
            z2 = radius - (radius - z) * cos(alpha)
            turn = alpha
        }
        // s runs with u from the min edge and against it from the max edge, so the turn's sign follows.
        let u2 = d.fromMax ? extent / 2 - s2 : s2 - extent / 2
        return place(u2, z2, d.fromMax ? turn : -turn)
    }

    // MARK: - Camera paths (§5)

    /// Uniform Catmull-Rom between keys i and i+1 at local t, end keys repeated.
    static func catmullRom(_ points: [SceneVec3], _ i: Int, _ t: Double) -> SceneVec3 {
        guard !points.isEmpty else { return .zero }
        func at(_ j: Int) -> SceneVec3 { points[max(0, min(points.count - 1, j))] }
        let p0 = at(i - 1), p1 = at(i), p2 = at(i + 1), p3 = at(i + 2)
        let t2 = t * t, t3 = t2 * t
        var out = SceneVec3.zero
        for c in 0..<3 {
            out[c] = 0.5 * (2 * p1[c] + (-p0[c] + p2[c]) * t + (2 * p0[c] - 5 * p1[c] + 4 * p2[c] - p3[c]) * t2
                + (-p0[c] + 3 * p1[c] - 3 * p2[c] + p3[c]) * t3)
        }
        return out
    }

    /// One tick of `camera.follow`'s lag: the camera closes 1 − e^(−dt/lag) of its gap; lag 0 snaps.
    static func followStep(_ current: SceneVec3, _ target: SceneVec3, dt: Double, lag: Double) -> SceneVec3 {
        let f = lag <= 0 ? 1 : 1 - exp(-dt / lag)
        return SceneVec3(current.x + (target.x - current.x) * f, current.y + (target.y - current.y) * f,
                         current.z + (target.z - current.z) * f)
    }

    /// `camera.distance`: the camera moved along its view line so it sits within [min, max] of where it looks.
    static func clampDistance(_ camera: SceneVec3, lookAt: SceneVec3, min lo: Double, max hi: Double) -> SceneVec3 {
        let d = SceneVec3(camera.x - lookAt.x, camera.y - lookAt.y, camera.z - lookAt.z)
        let len = (d.x * d.x + d.y * d.y + d.z * d.z).squareRoot()
        if len < 1e-9 { return SceneVec3(lookAt.x, lookAt.y, lookAt.z + lo) }
        let k = min(hi, max(lo, len)) / len
        return SceneVec3(lookAt.x + d.x * k, lookAt.y + d.y * k, lookAt.z + d.z * k)
    }

    // MARK: - Ballistic (§7)

    /// A ballistic value t seconds after `from`: closed form, so no step size enters it.
    static func ballistic(_ p0: SceneVec3, velocity: SceneVec3, gravity: SceneVec3, drag: Double, t: Double) -> SceneVec3 {
        var out = SceneVec3.zero
        for c in 0..<3 {
            let v = velocity[c], g = gravity[c]
            if drag == 0 {
                out[c] = p0[c] + v * t + 0.5 * g * t * t
            } else {
                let decay = (1 - exp(-drag * t)) / drag
                out[c] = p0[c] + (v - g / drag) * decay + (g / drag) * t
            }
        }
        return out
    }
}

/// An affine transform in doubles, column-major (`m[col * 4 + row]`), for the core's world poses (attach, camera
/// target and follow). Rotation is Euler degrees applied Y, then X, then Z (R = Ry · Rx · Rz), as the renderer's.
struct SceneTransform: Equatable, Sendable {
    var m: [Double]

    static let identity = SceneTransform(m: [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1])

    /// T · R · S.
    init(position p: SceneVec3, rotation r: SceneVec3, scale s: SceneVec3) {
        let k = Double.pi / 180
        let (sy, cy) = (sin(r.y * k), cos(r.y * k))
        let (sx, cx) = (sin(r.x * k), cos(r.x * k))
        let (sz, cz) = (sin(r.z * k), cos(r.z * k))
        // R = Ry · Rx · Rz, rows.
        let r00 = cy * cz + sy * sx * sz, r01 = -cy * sz + sy * sx * cz, r02 = sy * cx
        let r10 = cx * sz, r11 = cx * cz, r12 = -sx
        let r20 = -sy * cz + cy * sx * sz, r21 = sy * sz + cy * sx * cz, r22 = cy * cx
        m = [r00 * s.x, r10 * s.x, r20 * s.x, 0,
             r01 * s.y, r11 * s.y, r21 * s.y, 0,
             r02 * s.z, r12 * s.z, r22 * s.z, 0,
             p.x, p.y, p.z, 1]
    }

    init(m: [Double]) { self.m = m }

    subscript(row: Int, col: Int) -> Double { m[col * 4 + row] }

    static func * (a: SceneTransform, b: SceneTransform) -> SceneTransform {
        var out = [Double](repeating: 0, count: 16)
        for col in 0..<4 {
            for row in 0..<4 {
                var sum = 0.0
                for k in 0..<4 { sum += a[row, k] * b[k, col] }
                out[col * 4 + row] = sum
            }
        }
        return SceneTransform(m: out)
    }

    var translation: SceneVec3 { SceneVec3(m[12], m[13], m[14]) }

    /// The 3 x 3 part's determinant: 0 when a scale is 0, and the transform can't be undone.
    var determinant: Double {
        let a = self[0, 0], b = self[0, 1], c = self[0, 2]
        let d = self[1, 0], e = self[1, 1], f = self[1, 2]
        let g = self[2, 0], h = self[2, 1], i = self[2, 2]
        return a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    }

    /// §6's rule: a world scale of 0 on any axis (an axis column no longer than 1e-9) leaves nothing to attach under.
    var hasZeroScaleAxis: Bool {
        for col in 0..<3 {
            let x: Double = m[col * 4], y: Double = m[col * 4 + 1], z: Double = m[col * 4 + 2]
            let length: Double = (x * x + y * y + z * z).squareRoot()
            if length <= 1e-9 { return true }
        }
        return false
    }

    /// The inverse of an affine T · R · S (S non-zero): S⁻¹ · Rᵀ · T⁻¹, via the 3 x 3 inverse; identity when none exists.
    var inverse: SceneTransform {
        let a = self[0, 0], b = self[0, 1], c = self[0, 2]
        let d = self[1, 0], e = self[1, 1], f = self[1, 2]
        let g = self[2, 0], h = self[2, 1], i = self[2, 2]
        let det = determinant
        guard det != 0, det.isFinite else { return .identity }
        let inv: [[Double]] = [
            [(e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det],
            [(f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det],
            [(d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det],
        ]
        let t = translation
        var out = [Double](repeating: 0, count: 16)
        for row in 0..<3 {
            for col in 0..<3 { out[col * 4 + row] = inv[row][col] }
            out[12 + row] = -(inv[row][0] * t.x + inv[row][1] * t.y + inv[row][2] * t.z)
        }
        out[15] = 1
        return SceneTransform(m: out)
    }

    /// Position, Euler degrees (Y, X, Z) and scale. Scale is each axis column's length; in the gimbal case
    /// (|sin x| > 0.99999, the contract's threshold) z is 0 and y carries the turn.
    var decomposed: (position: SceneVec3, rotation: SceneVec3, scale: SceneVec3) {
        func len(_ col: Int) -> Double { (m[col * 4] * m[col * 4] + m[col * 4 + 1] * m[col * 4 + 1] + m[col * 4 + 2] * m[col * 4 + 2]).squareRoot() }
        let s = SceneVec3(len(0), len(1), len(2))
        func r(_ row: Int, _ col: Int) -> Double { let sc = s[col]; return sc == 0 ? 0 : self[row, col] / sc }
        let k = 180 / Double.pi
        let sinX = sceneClamp(-r(1, 2), -1, 1)
        let x = asin(sinX)
        let y: Double, z: Double
        if abs(sinX) <= 0.99999 {
            y = atan2(r(0, 2), r(2, 2))
            z = atan2(r(1, 0), r(1, 1))
        } else {
            y = atan2(-r(2, 0), r(0, 0))
            z = 0
        }
        return (translation, SceneVec3(x * k, y * k, z * k), s)
    }
}
