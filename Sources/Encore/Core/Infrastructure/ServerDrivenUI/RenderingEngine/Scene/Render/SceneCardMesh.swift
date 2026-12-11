// The `card` primitive's slab: a rounded rectangle extruded by its thickness, so its walls follow the face art's rounded
// corners (a square box drew a thin square outline past them). Built by hand so each cap's texture maps over the full
// width × height exactly as a box face did: a w × h face texture lands 1:1, unmirrored from its own side.

#if canImport(SceneKit)
import SceneKit
import simd

enum SceneCardMesh {
    /// A slab's dimensions in card units, for the effects that lay a plane on its face.
    struct Size: Equatable {
        var width: Double
        var height: Double
        var thickness: Double
        /// The corner radius as drawn (clamped to half the shorter side).
        var radius: Double
    }

    static func size(width: Double, height: Double, thickness: Double, cornerRadius: Double) -> Size {
        Size(width: width, height: height, thickness: max(thickness, 0), radius: max(0, min(cornerRadius, min(width, height) / 2)))
    }

    /// Segments per 90° corner: the arc strays from a true circle by r·(1 − cos(π/64)), invisible at 3x.
    static let cornerSegments = 16

    /// The outline, counter-clockwise from +x seen from +z, with each point's outward normal.
    static func outline(width w: Double, height h: Double, radius: Double) -> [(p: SIMD2<Float>, n: SIMD2<Float>)] {
        let r = max(0, min(radius, min(w, h) / 2))
        guard r > 0 else {
            // Square: the four corners, each with its diagonal normal (only the walls read it).
            let hw = Float(w / 2), hh = Float(h / 2)
            return [(SIMD2(hw, -hh), simd_normalize(SIMD2(1, -1))), (SIMD2(hw, hh), simd_normalize(SIMD2(1, 1))),
                    (SIMD2(-hw, hh), simd_normalize(SIMD2(-1, 1))), (SIMD2(-hw, -hh), simd_normalize(SIMD2(-1, -1)))]
        }
        let centres = [SIMD2(w / 2 - r, -h / 2 + r), SIMD2(w / 2 - r, h / 2 - r), SIMD2(-w / 2 + r, h / 2 - r), SIMD2(-w / 2 + r, -h / 2 + r)]
        var points: [(SIMD2<Float>, SIMD2<Float>)] = []
        for (i, c) in centres.enumerated() {
            let start = -Double.pi / 2 + Double(i) * Double.pi / 2
            for k in 0...cornerSegments {
                let a = start + Double(k) / Double(cornerSegments) * Double.pi / 2
                let n = SIMD2(cos(a), sin(a))
                points.append((SIMD2<Float>(c + n * r), SIMD2<Float>(n)))
            }
        }
        return points
    }

    /// Elements: the +z cap, the −z cap, the walls.
    static func slab(width w: Double, height h: Double, thickness t: Double, cornerRadius: Double) -> SCNGeometry {
        let ring = outline(width: w, height: h, radius: cornerRadius)
        let hz = Float(max(t, 0) / 2), fw = Float(w), fh = Float(h)
        var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = [], uvs: [SIMD2<Float>] = []
        func vertex(_ p: SIMD3<Float>, _ n: SIMD3<Float>, _ uv: SIMD2<Float>) -> UInt32 {
            positions.append(p); normals.append(n); uvs.append(uv)
            return UInt32(positions.count - 1)
        }
        // Caps: a fan from the centre. Seen from +z, u runs with +x; seen from −z, u runs with −x (a box's faces).
        func cap(z: Float, normal: Float) -> [UInt32] {
            let mirrored = normal < 0
            func uv(_ p: SIMD2<Float>) -> SIMD2<Float> {
                SIMD2(mirrored ? (fw / 2 - p.x) / fw : (p.x + fw / 2) / fw, (fh / 2 - p.y) / fh)
            }
            let centre = vertex(SIMD3(0, 0, z), SIMD3(0, 0, normal), SIMD2(0.5, 0.5))
            let rim = ring.map { vertex(SIMD3($0.p.x, $0.p.y, z), SIMD3(0, 0, normal), uv($0.p)) }
            var indices: [UInt32] = []
            for i in rim.indices {
                let a = rim[i], b = rim[(i + 1) % rim.count]
                indices += mirrored ? [centre, b, a] : [centre, a, b]
            }
            return indices
        }
        let front = cap(z: hz, normal: 1)
        let back = cap(z: -hz, normal: -1)
        // Walls: u along the perimeter, v across the thickness; smooth normals round the corners.
        var lengths: [Float] = [0]
        for i in ring.indices { lengths.append(lengths[i] + simd_distance(ring[i].p, ring[(i + 1) % ring.count].p)) }
        let perimeter = max(lengths.last ?? 1, 1e-6)
        var walls: [UInt32] = []
        for i in ring.indices {
            let j = (i + 1) % ring.count
            let (a, b) = (ring[i], ring[j])
            let ua = lengths[i] / perimeter, ub = lengths[i + 1] / perimeter
            let a0 = vertex(SIMD3(a.p.x, a.p.y, hz), SIMD3(a.n.x, a.n.y, 0), SIMD2(ua, 0))
            let a1 = vertex(SIMD3(a.p.x, a.p.y, -hz), SIMD3(a.n.x, a.n.y, 0), SIMD2(ua, 1))
            let b0 = vertex(SIMD3(b.p.x, b.p.y, hz), SIMD3(b.n.x, b.n.y, 0), SIMD2(ub, 0))
            let b1 = vertex(SIMD3(b.p.x, b.p.y, -hz), SIMD3(b.n.x, b.n.y, 0), SIMD2(ub, 1))
            walls += [a0, a1, b1, a0, b1, b0]
        }
        func source<T>(_ values: [T], _ semantic: SCNGeometrySource.Semantic, components: Int) -> SCNGeometrySource {
            let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
            return SCNGeometrySource(data: data, semantic: semantic, vectorCount: values.count, usesFloatComponents: true,
                                     componentsPerVector: components, bytesPerComponent: MemoryLayout<Float>.size,
                                     dataOffset: 0, dataStride: MemoryLayout<T>.stride)
        }
        let elements = [front, back, walls].map { SCNGeometryElement(indices: $0, primitiveType: .triangles) }
        return SCNGeometry(sources: [source(positions, .vertex, components: 3), source(normals, .normal, components: 3),
                                     source(uvs, .texcoord, components: 2)], elements: elements)
    }
}
#endif
