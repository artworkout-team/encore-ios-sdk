// Node selectors (`card[$card]`, `pack[front].seal`, `pack[!front]`) and palette refs
// (`palettes.steps[$step]`), parsed once so the runtime only resolves indices.

import Foundation

/// The index part of one selector segment.
enum SceneIndex: Equatable, Sendable {
    case all
    case literal(Int)
    case variable(String)
    case front
    case notFront
}

/// A dotted selector: each segment is a node id with an optional instance index.
struct SceneSelector: Equatable, Sendable {
    struct Segment: Equatable, Sendable {
        var id: String
        var index: SceneIndex
    }

    var segments: [Segment]

    init?(_ raw: String) {
        var out: [Segment] = []
        for part in raw.split(separator: ".", omittingEmptySubsequences: false) {
            guard let seg = Self.segment(String(part)) else { return nil }
            out.append(seg)
        }
        guard !out.isEmpty else { return nil }
        segments = out
    }

    private static func segment(_ s: String) -> Segment? {
        guard let open = s.firstIndex(of: "[") else {
            return s.isEmpty ? nil : Segment(id: s, index: .all)
        }
        guard s.hasSuffix("]") else { return nil }
        let id = String(s[..<open])
        let inner = String(s[s.index(after: open)..<s.index(before: s.endIndex)])
        guard !id.isEmpty, !inner.isEmpty else { return nil }
        switch inner {
        case "front": return Segment(id: id, index: .front)
        case "!front": return Segment(id: id, index: .notFront)
        default:
            if inner.hasPrefix("$") {
                let name = String(inner.dropFirst())
                return name.isEmpty ? nil : Segment(id: id, index: .variable(name))
            }
            guard let n = Int(inner), n >= 0 else { return nil }
            return Segment(id: id, index: .literal(n))
        }
    }
}

/// `palettes.<name>[<int | $var>]`.
struct ScenePaletteRef: Equatable, Sendable {
    var name: String
    var index: SceneIndex

    init?(_ ref: String) {
        guard ref.hasPrefix("palettes.") else { return nil }
        let body = String(ref.dropFirst("palettes.".count))
        guard let sel = SceneSelector(body), sel.segments.count == 1 else { return nil }
        let seg = sel.segments[0]
        switch seg.index {
        case .literal, .variable: break
        default: return nil
        }
        name = seg.id
        index = seg.index
    }
}
