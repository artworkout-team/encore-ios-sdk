// SceneKit geometry for an `.emesh` part (Level 2 §3): its buffers wrapped as sources, its morph targets as an
// additive SCNMorpher, its skin as an SCNSkinner over the scene's bone nodes. Built in the load beat, never mid-play.

#if canImport(SceneKit)
import SceneKit

enum SceneMeshGeometry {
    /// The part as geometry, or nil for a part SceneKit can't hold.
    static func geometry(_ part: SceneMeshPartData) -> SCNGeometry? {
        let v = part.vertexCount
        guard v > 0, part.positions.count == 3 * v, !part.indices.isEmpty else { return nil }
        var sources = [floats(part.positions, .vertex, 3)]
        if let n = part.normals { sources.append(floats(n, .normal, 3)) }
        if let uv = part.uvs { sources.append(floats(uv, .texcoord, 2)) }
        let element = SCNGeometryElement(data: part.indices.withUnsafeBytes { Data($0) }, primitiveType: .triangles,
                                         primitiveCount: part.indices.count / 3, bytesPerIndex: 2)
        return SCNGeometry(sources: sources, elements: [element])
    }

    /// Each morph as a delta target, applied before the skin (`morph.<name>` weights 0...1).
    static func morpher(_ part: SceneMeshPartData) -> SCNMorpher? {
        guard !part.morphs.isEmpty else { return nil }
        let morpher = SCNMorpher()
        morpher.calculationMode = .additive
        morpher.targets = part.morphs.map { m in
            let target = SCNGeometry(sources: [floats(m.positions, .vertex, 3), floats(m.normals, .normal, 3)], elements: [])
            target.name = m.name
            return target
        }
        return morpher
    }

    /// Linear blend skinning over `bones` (one node per joint, in joint order), relative to `meshNode`, so a vertex lands
    /// at meshWorld⁻¹ · boneWorld · inverseBind · v in the mesh node's space.
    static func skinner(_ part: SceneMeshPartData, geometry: SCNGeometry, bones: [SCNNode], meshNode: SCNNode) -> SCNSkinner? {
        guard let joints = part.joints, let weights = part.weights, let inverseBind = part.inverseBind,
              bones.count == part.jointCount, inverseBind.count == 16 * part.jointCount else { return nil }
        let v = part.vertexCount
        let weightSource = floats(weights, .boneWeights, 4)
        let indexSource = SCNGeometrySource(data: Data(joints), semantic: .boneIndices, vectorCount: v, usesFloatComponents: false,
                                            componentsPerVector: 4, bytesPerComponent: 1, dataOffset: 0, dataStride: 4)
        let binds = (0..<part.jointCount).map { j -> NSValue in
            let m = Array(inverseBind[(j * 16)..<(j * 16 + 16)])
            // Column-major: m[col * 4 + row].
            var s = SCNMatrix4()
            s.m11 = m[0]; s.m12 = m[1]; s.m13 = m[2]; s.m14 = m[3]
            s.m21 = m[4]; s.m22 = m[5]; s.m23 = m[6]; s.m24 = m[7]
            s.m31 = m[8]; s.m32 = m[9]; s.m33 = m[10]; s.m34 = m[11]
            s.m41 = m[12]; s.m42 = m[13]; s.m43 = m[14]; s.m44 = m[15]
            return NSValue(scnMatrix4: s)
        }
        let skinner = SCNSkinner(baseGeometry: geometry, bones: bones, boneInverseBindTransforms: binds,
                                 boneWeights: weightSource, boneIndices: indexSource)
        skinner.skeleton = meshNode
        return skinner
    }

    /// A part's extent along a deform axis: L in the bend formulas.
    static func extent(_ part: SceneMeshPartData, axis: Int) -> Double {
        Double(axis == 0 ? part.boundsMax.x - part.boundsMin.x : part.boundsMax.y - part.boundsMin.y)
    }

    private static func floats(_ a: [Float], _ semantic: SCNGeometrySource.Semantic, _ components: Int) -> SCNGeometrySource {
        SCNGeometrySource(data: a.withUnsafeBytes { Data($0) }, semantic: semantic, vectorCount: a.count / components,
                          usesFloatComponents: true, componentsPerVector: components, bytesPerComponent: 4, dataOffset: 0,
                          dataStride: components * 4)
    }
}
#endif
