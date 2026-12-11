// The `pack.pillow` primitive's mesh (scene-v1 §3.1) as plain arrays, testable without SceneKit:
// two sheets sealed at the sides, puffed toward the middle, with pressed crimp bands top and bottom.

import Foundation
import simd

struct ScenePillowMesh {
    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var uvs: [SIMD2<Float>] = []
    var indices: [UInt32] = []

    /// A pack `width` x `height`, `thickness` at its fullest, with `crimp`-tall sealed bands top and
    /// bottom. The first half of the vertices is the front sheet (+z), the second half the back (-z).
    static func pillow(width: Float, height: Float, thickness: Float, crimp: Float, columns: Int, rows: Int) -> ScenePillowMesh {
        let half = thickness / 2
        let crimpV = min(max(crimp / height, 0), 0.45)
        /// A pressed band's half thickness: just enough that the two sheets never touch.
        let pressed: Float = 0.0015

        /// Height of the front sheet above the seam plane at (u, v), both 0...1.
        func h(_ u: Float, _ v: Float) -> Float {
            let edgeFade = min(1, u * 20, (1 - u) * 20)
            if v < crimpV || v > 1 - crimpV {
                return pressed * edgeFade
            }
            // the body: rounder than a sine across, softer down the length, sealed at the sides
            let vb = (v - crimpV) / (1 - 2 * crimpV)
            let across = pow(max(sin(.pi * u), 0), 0.6)
            let down = pow(max(sin(.pi * vb), 0), 0.45)
            return half * across * down
        }

        var mesh = ScenePillowMesh()
        let du: Float = 1e-3, dv: Float = 1e-3
        for side in [Float(1), -1] {
            for r in 0...rows {
                let v = Float(r) / Float(rows)
                for c in 0...columns {
                    let u = Float(c) / Float(columns)
                    let z = h(u, v)
                    mesh.positions.append(SIMD3((u - 0.5) * width, (v - 0.5) * height, side * z))
                    // the slope of the sheet, from finite differences, in world units
                    let dzdx = (h(min(u + du, 1), v) - h(max(u - du, 0), v)) / (2 * du * width)
                    let dzdy = (h(u, min(v + dv, 1)) - h(u, max(v - dv, 0))) / (2 * dv * height)
                    mesh.normals.append(simd_normalize(SIMD3(-dzdx * side, -dzdy * side, side)))
                    mesh.uvs.append(side > 0 ? SIMD2(u, 1 - v) : SIMD2(1 - u, 1 - v))
                }
            }
        }
        let perSide = UInt32((rows + 1) * (columns + 1))
        let stride = UInt32(columns + 1)
        for (s, base) in [UInt32(0), perSide].enumerated() {
            for r in 0..<UInt32(rows) {
                for c in 0..<UInt32(columns) {
                    let a = base + r * stride + c, b = a + 1, d = a + stride, e = d + 1
                    // counter-clockwise seen from outside: the front from +z, the back from -z
                    if s == 0 { mesh.indices += [a, b, e, a, e, d] } else { mesh.indices += [a, e, b, a, d, e] }
                }
            }
        }
        return mesh
    }
}
