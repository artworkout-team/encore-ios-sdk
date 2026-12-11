// The scene event log (scene-v1 §14), the parity artefact both engines must reproduce.

import Foundation

/// One logged event at an exact logical time.
struct SceneLogEntry: Equatable, Sendable {
    var time: Double
    var kind: String
    var detail: String

    var ms: Int { Int((time * 1000).rounded()) }
    var nanos: Int64 { Int64((time * 1e9).rounded()) }

    /// `<ms> <kind> <detail>`, ms rounded half away from zero.
    var line: String {
        return detail.isEmpty ? "\(ms) \(kind)" : "\(ms) \(kind) \(detail)"
    }
}

/// Append-only log, read back stable-sorted by exact time (a pattern's later entries are appended early).
struct SceneEventLog: Sendable {
    private(set) var entries: [SceneLogEntry] = []

    /// Production keeps a tail (as Android's 512); the harness keeps everything (nil).
    var limit: Int?

    mutating func append(_ time: Double, _ kind: String, _ detail: String = "") {
        entries.append(SceneLogEntry(time: time, kind: kind, detail: detail))
        if let limit, entries.count > limit * 2 { entries.removeFirst(entries.count - limit) }
    }

    /// By time on a 1 ns grid, then by insertion (Q41): stamps that differ only by float noise (a marker at a
    /// clip's end and the drain of that tick) keep their causal, insertion order on every engine.
    var sorted: [SceneLogEntry] {
        entries.enumerated()
            .sorted {
                let a = $0.element.nanos, b = $1.element.nanos
                return a != b ? a < b : $0.offset < $1.offset
            }
            .map(\.element)
    }

    var text: String {
        sorted.map(\.line).joined(separator: "\n") + "\n"
    }
}
