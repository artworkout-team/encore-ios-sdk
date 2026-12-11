// Each time a trigger's look comes into view, shared by every mount: one `sdk_trigger_impression` per
// appearance. A mount rebuilt while the look stays on screen continues the appearance. Android keeps the same store.

import Foundation
import UIKit

/// An appearance starts when a mount begins showing the look (at least half on screen, uncovered, the app
/// active) and ends when no mount shows it any more: scrolled away, another screen or tab, a sheet over
/// it, the app in the background. A mount that goes and another that draws the same look within
/// ``remountGrace`` (a SwiftUI rebuild, a list cell reused while on screen) continue it.
///
/// Every counted impression carries the foreground session's id (new after every background and on
/// another identity) and its sequence in that session, so analytics can count per session or per view.
/// Bounded: ended appearances go first.
@MainActor
internal final class TriggerAppearances {
    // Every argument spelled out: Swift 6.0 and 6.1 crash lowering this initializer when it uses the
    // init's default arguments (a closure and a static of this main-actor class).
    static let shared = TriggerAppearances(maxEntries: 256, observesBackground: true, newSessionId: newSessionUUID)

    struct Key: Hashable {
        let identity: TriggerIdentity?
        let trigger: String
        let placement: String
        let slotPhase: String?
        /// The served `ui.step` (the `ifIgnored` nudge is another look of the same content: it counts).
        let step: String?
        let contentKey: String
    }

    /// A counted appearance: the foreground session it is in, and its place in that session (from 1).
    struct Counted: Equatable {
        let sessionId: String
        let sequence: Int
    }

    /// A rebuild redraws within a frame or two; nobody leaves a look and comes back this fast.
    static let remountGrace: TimeInterval = 0.5
    /// How long a remount may wait on the network (a fresh `/config`) and still continue the look it replaced.
    static let remountLoadBound: TimeInterval = 10
    /// A session sees a handful of triggers and placements; this is far above it.
    static let defaultMaxEntries = 256

    private struct Entry {
        /// The mounts showing it now.
        var showing = Set<ObjectIdentifier>()
        /// When the last mount stopped showing it; nil while one does.
        var endedAt: Date?
        var counted = false
    }

    private let maxEntries: Int
    private let newSessionId: () -> String
    private var entries: [Key: Entry] = [:]
    /// Insertion order, for trimming.
    private var order: [Key] = []
    private var owner: TriggerIdentity?
    private var sessionId: String?
    private var sequence = 0
    /// Bumped by every ``endSession()``: a mount forgets what it saw in an older session.
    private(set) var session = 0
    nonisolated(unsafe) private var backgroundObserver: NSObjectProtocol?

    var size: Int { entries.count }

    nonisolated static func newSessionUUID() -> String { UUID().uuidString.lowercased() }

    init(
        maxEntries: Int = TriggerAppearances.defaultMaxEntries,
        observesBackground: Bool = false,
        newSessionId: @escaping () -> String = TriggerAppearances.newSessionUUID
    ) {
        self.maxEntries = max(1, maxEntries)
        self.newSessionId = newSessionId
        guard observesBackground else { return }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainDelivery.run { self?.endSession() }
        }
    }

    deinit {
        backgroundObserver.map(NotificationCenter.default.removeObserver)
    }

    /// `mount` started showing `key`: a new appearance unless another mount shows it, or one stopped within the
    /// grace. `loadingSince` is when the mount started loading this draw: a remount that started within the grace
    /// continues the look even when its load took longer (up to ``remountLoadBound``).
    func begin(_ key: Key, mount: ObjectIdentifier, now: Date, loadingSince: Date? = nil) {
        adopt(key.identity)
        var entry = entries[key] ?? { order.append(key); return Entry() }()
        // A clock stepped back is never inside the grace.
        let continues = !entry.showing.isEmpty || entry.endedAt.map { ended in
            (0...Self.remountGrace).contains(now.timeIntervalSince(ended))
                || loadingSince.map { since in
                    (-Self.remountLoadBound...Self.remountGrace).contains(since.timeIntervalSince(ended))
                        && (0...Self.remountLoadBound).contains(now.timeIntervalSince(ended))
                } == true
        } == true
        if !continues { entry.counted = false }
        entry.showing.insert(mount)
        entry.endedAt = nil
        entries[key] = entry
        trim()
    }

    /// `mount` stopped showing `key`.
    func end(_ key: Key, mount: ObjectIdentifier, now: Date) {
        guard var entry = entries[key], entry.showing.remove(mount) != nil else { return }
        if entry.showing.isEmpty { entry.endedAt = now }
        entries[key] = entry
    }

    /// The appearance's impression: ``Counted`` the first time, nil once a mount counted it.
    func count(_ key: Key) -> Counted? {
        adopt(key.identity)
        var entry = entries[key] ?? { order.append(key); return Entry() }()
        guard !entry.counted else { return nil }
        entry.counted = true
        entries[key] = entry
        let id = sessionId ?? newSessionId()
        sessionId = id
        sequence += 1
        return Counted(sessionId: id, sequence: sequence)
    }

    /// The app entered the background: every look is a new appearance in a new session.
    func endSession() {
        clear()
        session += 1
    }

    private func adopt(_ identity: TriggerIdentity?) {
        guard identity != owner else { return }
        clear()
        owner = identity
    }

    private func clear() {
        entries.removeAll()
        order.removeAll()
        sessionId = nil
        sequence = 0
    }

    private func trim() {
        guard entries.count > maxEntries else { return }
        var kept: [Key] = []
        for key in order {
            if entries.count > maxEntries, let entry = entries[key], entry.showing.isEmpty {
                entries[key] = nil
            } else if entries[key] != nil {
                kept.append(key)
            }
        }
        order = kept
    }
}
