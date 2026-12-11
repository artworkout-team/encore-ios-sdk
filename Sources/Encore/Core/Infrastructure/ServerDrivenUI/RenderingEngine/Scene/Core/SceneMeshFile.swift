// The `.emesh` reader (Level 2 §3.1): a server-converted geometry file, checked against its descriptor (bytes,
// sha256, every count against the caps, the header's bounds) before anything draws it. Pure and bounds-checked: a bad file is refused, never trusted.

import CryptoKit
import Foundation

/// One decoded part: flat little-endian arrays, as the file stores them.
struct SceneMeshPartData: Sendable {
    var vertexCount: Int
    var positions: [Float]
    var normals: [Float]?
    var uvs: [Float]?
    /// Skin: 4 joint indices and 4 weights a vertex, and a column-major inverse bind matrix a joint.
    var joints: [UInt8]?
    var weights: [Float]?
    var inverseBind: [Float]?
    var jointCount: Int
    var morphs: [(name: String, positions: [Float], normals: [Float])]
    var indices: [UInt16]
    var boundsMin: SIMD3<Float>
    var boundsMax: SIMD3<Float>
}

enum SceneMeshFile {
    /// Why a file was refused, for the `[SCENE]` warning.
    struct Refusal: Error, Equatable {
        var reason: String
    }

    /// Decodes `data` and checks it against `asset`: the declared size, the sha256, and each part's counts.
    static func decode(_ data: Data, asset: SceneMeshAsset) -> Result<[String: SceneMeshPartData], Refusal> {
        guard data.count == asset.bytes else { return .failure(Refusal(reason: "bytes \(data.count) != \(asset.bytes)")) }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard digest == asset.sha256 else { return .failure(Refusal(reason: "sha256")) }
        var r = Reader(data)
        do {
            guard try r.bytes(4) == Array("EMSH".utf8) else { throw Refusal(reason: "magic") }
            guard try r.u32() == 1 else { throw Refusal(reason: "version") }
            let partCount = try r.u32()
            let caps = SceneParser.meshCaps
            guard (1...caps.parts).contains(partCount), partCount == asset.parts.count else { throw Refusal(reason: "partCount") }
            struct Header { var name: String; var v: Int; var i: Int; var flags: Int; var joints: Int; var morphs: Int; var lo: SIMD3<Float>; var hi: SIMD3<Float> }
            var headers: [Header] = []
            for _ in 0..<partCount {
                let name = try r.name()
                let v = try r.u32(), i = try r.u32(), flags = try r.u32(), joints = try r.u32(), morphs = try r.u32()
                let lo = SIMD3(try r.f32(), try r.f32(), try r.f32()), hi = SIMD3(try r.f32(), try r.f32(), try r.f32())
                // The caps before the descriptor, as the backend's decoder does, so nothing is sized past them.
                guard (3...caps.verticesPerPart).contains(v), (3...3 * caps.trianglesPerPart).contains(i),
                      joints <= caps.joints, morphs <= caps.morphs else { throw Refusal(reason: "part \(name) caps") }
                guard let declared = asset.parts[name], declared.vertices == v, i % 3 == 0, declared.triangles == i / 3,
                      (declared.joints ?? 0) == joints, declared.morphs.count == morphs, (flags & 4 != 0) == (joints > 0),
                      flags & ~7 == 0 else { throw Refusal(reason: "part \(name) counts") }
                headers.append(Header(name: name, v: v, i: i, flags: flags, joints: joints, morphs: morphs, lo: lo, hi: hi))
            }
            var parts: [String: SceneMeshPartData] = [:]
            for h in headers {
                guard parts[h.name] == nil, let declared = asset.parts[h.name] else { throw Refusal(reason: "part \(h.name) twice") }
                let positions = try r.floats(3 * h.v)
                let normals = h.flags & 1 != 0 ? try r.floats(3 * h.v) : nil
                let uvs = h.flags & 2 != 0 ? try r.floats(2 * h.v) : nil
                var joints: [UInt8]?, weights: [Float]?, inverseBind: [Float]?
                if h.flags & 4 != 0 {
                    let j = try r.bytes(4 * h.v)
                    r.align()
                    let w = try r.floats(4 * h.v)
                    guard j.allSatisfy({ Int($0) < h.joints }) else { throw Refusal(reason: "part \(h.name) joint index") }
                    for v in 0..<h.v {
                        let sum = w[v * 4] + w[v * 4 + 1] + w[v * 4 + 2] + w[v * 4 + 3]
                        guard abs(sum - 1) <= 1e-3, w[(v * 4)..<(v * 4 + 4)].allSatisfy({ $0 >= 0 }) else { throw Refusal(reason: "part \(h.name) weights") }
                    }
                    joints = j
                    weights = w
                    inverseBind = try r.floats(16 * h.joints)
                }
                var morphs: [(name: String, positions: [Float], normals: [Float])] = []
                for _ in 0..<h.morphs {
                    let name = try r.name()
                    guard declared.morphs.contains(name), !morphs.contains(where: { $0.name == name }) else { throw Refusal(reason: "part \(h.name) morph \(name)") }
                    morphs.append((name, try r.floats(3 * h.v), try r.floats(3 * h.v)))
                }
                let indices = try r.u16s(h.i)
                r.align()
                guard indices.allSatisfy({ Int($0) < h.v }) else { throw Refusal(reason: "part \(h.name) index bounds") }
                // The header's box is what deform measures L by, so it must be the positions' own, within 1e-5.
                guard Self.boundsHold(positions, lo: h.lo, hi: h.hi) else { throw Refusal(reason: "part \(h.name) bounds") }
                parts[h.name] = SceneMeshPartData(
                    vertexCount: h.v, positions: positions, normals: normals, uvs: uvs, joints: joints, weights: weights,
                    inverseBind: inverseBind, jointCount: h.joints, morphs: morphs, indices: indices, boundsMin: h.lo, boundsMax: h.hi)
            }
            guard r.offset == data.count else { throw Refusal(reason: "trailing bytes") }
            return .success(parts)
        } catch let refusal as Refusal {
            return .failure(refusal)
        } catch {
            return .failure(Refusal(reason: "decode"))
        }
    }

    private static func boundsHold(_ positions: [Float], lo: SIMD3<Float>, hi: SIMD3<Float>) -> Bool {
        var min = [Double](repeating: .infinity, count: 3), max = [Double](repeating: -.infinity, count: 3)
        for (i, p) in positions.enumerated() {
            min[i % 3] = Swift.min(min[i % 3], Double(p))
            max[i % 3] = Swift.max(max[i % 3], Double(p))
        }
        return (0..<3).allSatisfy { abs(min[$0] - Double(lo[$0])) <= 1e-5 && abs(max[$0] - Double(hi[$0])) <= 1e-5 }
    }

    /// A little-endian cursor that refuses to read past the end, and every non-finite float.
    private struct Reader {
        let data: [UInt8]
        var offset = 0
        init(_ data: Data) { self.data = [UInt8](data) }

        mutating func bytes(_ n: Int) throws -> [UInt8] {
            guard n >= 0, offset <= data.count - n else { throw Refusal(reason: "truncated") }
            defer { offset += n }
            return Array(data[offset..<(offset + n)])
        }

        mutating func u32() throws -> Int {
            let b = try bytes(4)
            let v = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
            // Every count in a valid file is far below this; a huge one is a corrupt file, not an allocation.
            guard v <= 1 << 20 else { throw Refusal(reason: "count") }
            return Int(v)
        }

        mutating func f32() throws -> Float {
            let b = try bytes(4)
            let f = Float(bitPattern: UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24)
            guard f.isFinite else { throw Refusal(reason: "non-finite") }
            return f
        }

        mutating func floats(_ n: Int) throws -> [Float] {
            guard n >= 0, offset <= data.count - n * 4 else { throw Refusal(reason: "truncated") }
            var out = [Float](repeating: 0, count: n)
            for i in 0..<n { out[i] = try f32() }
            return out
        }

        mutating func u16s(_ n: Int) throws -> [UInt16] {
            let b = try bytes(2 * n)
            return (0..<n).map { UInt16(b[$0 * 2]) | UInt16(b[$0 * 2 + 1]) << 8 }
        }

        mutating func name() throws -> String {
            let n = try u32()
            guard (1...64).contains(n) else { throw Refusal(reason: "name") }
            let b = try bytes(n)
            align()
            // A letter, then letters, digits or _ (the backend's name pattern).
            func letter(_ c: UInt8) -> Bool { (65...90).contains(c) || (97...122).contains(c) }
            guard let first = b.first, letter(first), b.allSatisfy({ letter($0) || (48...57).contains($0) || $0 == 95 }),
                  let s = String(bytes: b, encoding: .ascii) else { throw Refusal(reason: "name") }
            return s
        }

        mutating func align() { offset = min(data.count, (offset + 3) & ~3) }
    }
}

/// One fetch and decode per mesh file and descriptor, shared by the preflight before a sheet shows, the prefetch
/// and every scene that draws it. Bounded: the oldest files are dropped past a few.
actor SceneMeshCache {
    static let shared = SceneMeshCache()
    typealias Parts = Result<[String: SceneMeshPartData], SceneMeshFile.Refusal>
    private var loads: [String: Task<Parts, Never>] = [:]
    private var order: [String] = []
    private static let limit = 16

    func parts(_ url: URL?, asset: SceneMeshAsset) async -> Parts {
        guard let url else { return .failure(.init(reason: "url")) }
        // The whole descriptor is in the key: each descriptor is checked against the file by its own decode.
        let parts = asset.parts.sorted { $0.key < $1.key }.map { name, p in
            "\(name):\(p.vertices):\(p.triangles):\(p.joints ?? 0):\(p.morphs.joined(separator: ","))"
        }
        let key = "\(url.absoluteString)|\(asset.sha256)|\(asset.bytes)|\(parts.joined(separator: ";"))"
        if let load = loads[key] { return await load.value }
        let load = Task.detached(priority: .userInitiated) { () -> Parts in
            guard let data = await SceneKitRenderer.fetch(url, limit: asset.bytes) else { return .failure(.init(reason: "fetch")) }
            return SceneMeshFile.decode(data, asset: asset)
        }
        loads[key] = load
        order.append(key)
        if order.count > Self.limit { loads[order.removeFirst()] = nil }
        let result = await load.value
        // A failed fetch is not remembered: the next sheet tries again.
        if case .failure = result { loads[key] = nil; order.removeAll { $0 == key } }
        return result
    }

    /// Files held or loading now.
    var count: Int { loads.count }

    /// Drops every held file (a memory warning); a load in flight still answers its callers.
    func removeAll() {
        loads = [:]
        order = []
    }
}
