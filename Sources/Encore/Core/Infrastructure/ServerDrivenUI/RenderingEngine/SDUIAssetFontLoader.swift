// Loads a variant's hosted fonts (amendment 5): fetched once, sha256-checked, cached on disk by sha, and built from
// their bytes with CTFontManagerCreateFontDescriptorsFromData. Never registered with CoreText for the process, so a
// host app's own font of the same name neither gets ours nor gives us its own.

import CoreText
import CryptoKit
import Foundation
import UIKit

/// A built face. `UIFontDescriptor` is immutable once made.
struct SDUIAssetFontFace: @unchecked Sendable {
    let descriptor: UIFontDescriptor
}

/// The faces a load gate settled in time, by sha. Text resolution reads only this, so a face appears only through a
/// gate, never mid-presentation from a late download.
enum SDUIAssetFontRegistry {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var faces: [String: SDUIAssetFontFace] = [:]

    static func face(_ sha256: String) -> SDUIAssetFontFace? {
        lock.lock()
        defer { lock.unlock() }
        return faces[sha256]
    }

    static func publish(_ face: SDUIAssetFontFace, sha256: String) {
        lock.lock()
        faces[sha256] = face
        lock.unlock()
    }

    /// Tests only.
    static func removeAll() {
        lock.lock()
        faces.removeAll()
        lock.unlock()
    }

    /// What a missed `asset:` text draws: the condensed system face at the served weight (iOS 16+), else the regular
    /// width. An asset face itself draws as built, with no synthetic weight.
    static func fallbackFont(size: CGFloat, weight: UIFont.Weight) -> UIFont {
        if #available(iOS 16.0, *) { return fallbackFont(size: size, weight: weight, condensed: true) }
        return fallbackFont(size: size, weight: weight, condensed: false)
    }

    /// `condensed` false is iOS 15's face; internal so a test can measure it on any OS.
    static func fallbackFont(size: CGFloat, weight: UIFont.Weight, condensed: Bool) -> UIFont {
        if condensed, #available(iOS 16.0, *) { return .systemFont(ofSize: size, weight: weight, width: .condensed) }
        return .systemFont(ofSize: size, weight: weight)
    }
}

/// Fetches, verifies, caches and builds hosted fonts, and settles a presentation's fonts against its load gate.
final class SDUIAssetFontLoader: @unchecked Sendable {
    typealias Outcome = Result<SDUIAssetFontFace, SDUIAssetFontMiss>

    /// The process's loader; tests swap in one with their own directory and fetch.
    nonisolated(unsafe) static var shared = SDUIAssetFontLoader()

    let directory: URL?
    private let fetch: @Sendable (URL, Int) async -> Data?
    private let resolveURL: @Sendable (String) -> URL?
    private let lock = NSLock()
    private var inflight: [String: Task<Outcome, Never>] = [:]
    /// Each presentation's settled misses: the first gate to settle decides, so its faces never change after.
    private var settled: [(presentation: String, misses: [String: SDUIAssetFontMiss])] = []

    init(
        directory: URL? = StorageLocation.current.caches?
            .appendingPathComponent("encore-fonts", isDirectory: true),
        fetch: @escaping @Sendable (URL, Int) async -> Data? = SDUIAssetFontLoader.download,
        resolveURL: @escaping @Sendable (String) -> URL? = SDUIAssetFontLoader.fontURL
    ) {
        self.directory = directory
        self.fetch = fetch
        self.resolveURL = resolveURL
    }

    // MARK: - URLs

    /// The validator's IMMUTABLE_FONT_URL: Encore's content-addressed bucket, or the CDN production serves it from
    /// (the backend swaps the bucket origin for `https://assets.encorekit.com/` in every SDK response).
    static let immutablePattern = #"^https://(storage\.googleapis\.com/encore-assets-(prod|staging|dev)|assets\.encorekit\.com)/sdk-assets/[A-Za-z0-9_-]+\.[0-9a-f]{8,64}\.(ttf|otf)$"#

    /// Where a declared url is fetched from; nil is `bad_url`. `fixture://` only with a DEBUG dev fixture root.
    static let fontURL: @Sendable (String) -> URL? = { raw in
        #if DEBUG
        if raw.hasPrefix("fixture://") { return SDUIDevConfig.fixtureRoot != nil ? SDUIDevConfig.fixtureURL(raw) : nil }
        #endif
        guard raw.range(of: immutablePattern, options: .regularExpression) != nil else { return nil }
        return URL(string: raw)
    }

    static let download: @Sendable (URL, Int) async -> Data? = { url, limit in
        #if canImport(SceneKit)
        return await SceneKitRenderer.fetch(url, limit: limit)
        #else
        return nil
        #endif
    }

    // MARK: - Loading

    /// Starts every usable font loading into the disk cache. Never publishes a face: only a gate does.
    func prefetch(_ fonts: SDUIAssetFonts) {
        for declaration in fonts.usable.values where SDUIAssetFontRegistry.face(declaration.sha256) == nil {
            _ = load(declaration)
        }
    }

    /// One load per sha at a time; a finished one (built or failed) is tried again by the next caller.
    func load(_ declaration: SDUIAssetFontDeclaration) -> Task<Outcome, Never> {
        lock.lock()
        defer { lock.unlock() }
        if let running = inflight[declaration.sha256] { return running }
        let task = Task.detached(priority: .userInitiated) { [self] () -> Outcome in
            let outcome = await self.resolve(declaration)
            self.lock.lock()
            self.inflight[declaration.sha256] = nil
            self.lock.unlock()
            if case .failure(let miss) = outcome { Logger.warn(.presentation, "[FONTS] '\(declaration.id)' missed: \(miss.rawValue)") }
            return outcome
        }
        inflight[declaration.sha256] = task
        return task
    }

    private func resolve(_ declaration: SDUIAssetFontDeclaration) async -> Outcome {
        guard let url = resolveURL(declaration.url) else { return .failure(.badURL) }
        let file = directory?.appendingPathComponent("\(declaration.sha256).\(declaration.fileExtension)")
        // A cached file is used only once its bytes check out again: a truncated or swapped file is fetched anew.
        if let file, let cached = try? Data(contentsOf: file) {
            if cached.count <= SDUIAssetFonts.maxBytes, Self.sha256(cached) == declaration.sha256 { return Self.build(cached) }
            try? FileManager.default.removeItem(at: file)
        }
        guard let data = await fetch(url, min(declaration.bytes, SDUIAssetFonts.maxBytes)) else { return .failure(.fetchFailed) }
        guard data.count <= SDUIAssetFonts.maxBytes else { return .failure(.tooLarge) }
        guard Self.sha256(data) == declaration.sha256 else { return .failure(.shaMismatch) }
        let outcome = Self.build(data)
        if case .success = outcome, let file { write(data, to: file) }
        return outcome
    }

    private func write(_ data: Data, to file: URL) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
            Logger.warn(.presentation, "[FONTS] could not cache \(file.lastPathComponent): \(error.localizedDescription)")
        }
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The face in `data`, built for this process only: never registered with the font manager.
    static func build(_ data: Data) -> Outcome {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromData(data as CFData) as? [CTFontDescriptor],
              let first = descriptors.first else { return .failure(.decodeFailed) }
        let font = CTFontCreateWithFontDescriptor(first, 12, nil)
        guard CTFontGetGlyphCount(font) > 0 else { return .failure(.decodeFailed) }
        return .success(SDUIAssetFontFace(descriptor: first as UIFontDescriptor))
    }

    // MARK: - Gate

    /// Waits up to `deadline` seconds for every usable font of `fonts`, publishes the ones built in time and returns
    /// each declared or named id that will draw the fallback, with why. A font still loading at the deadline is
    /// `late` and keeps loading into the disk cache for the next presentation. The first settle of a presentation
    /// decides it: a later one (the scene host's own gate) returns the same answer and publishes nothing.
    func settle(_ fonts: SDUIAssetFonts, presentation: String?, deadline: TimeInterval) async -> [String: SDUIAssetFontMiss] {
        if let presentation, let decided = decision(for: presentation) { return decided }
        var misses = fonts.misses
        let pending = fonts.usable.values.filter { SDUIAssetFontRegistry.face($0.sha256) == nil }
        let outcomes = await Self.collect(pending.map { ($0.sha256, load($0)) }, deadline: deadline)
        for declaration in pending {
            switch outcomes[declaration.sha256] {
            case .success(let face)?: SDUIAssetFontRegistry.publish(face, sha256: declaration.sha256)
            case .failure(let miss)?: misses[declaration.id] = miss
            case nil: misses[declaration.id] = .late
            }
        }
        if let presentation { record(misses, for: presentation) }
        return misses
    }

    /// The misses a presentation settled with, or nil when no gate settled it yet.
    func decision(for presentation: String) -> [String: SDUIAssetFontMiss]? {
        lock.lock()
        defer { lock.unlock() }
        return settled.last { $0.presentation == presentation }?.misses
    }

    private func record(_ misses: [String: SDUIAssetFontMiss], for presentation: String) {
        lock.lock()
        defer { lock.unlock() }
        guard !settled.contains(where: { $0.presentation == presentation }) else { return }
        if settled.count >= 16 { settled.removeFirst() }
        settled.append((presentation, misses))
    }

    /// The outcomes that finished within `deadline`, by sha. A task that finishes later is not waited for.
    private static func collect(_ tasks: [(String, Task<Outcome, Never>)], deadline: TimeInterval) async -> [String: Outcome] {
        guard !tasks.isEmpty else { return [:] }
        let box = CollectBox(remaining: tasks.count)
        return await withCheckedContinuation { (continuation: CheckedContinuation<[String: Outcome], Never>) in
            box.attach(continuation)
            for (sha, task) in tasks {
                Task { box.record(sha, await task.value) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(deadline, 0) * 1_000_000_000))
                box.finish()
            }
        }
    }
}

/// Gathers outcomes until all are in or the deadline fires, resuming its continuation exactly once.
private final class CollectBox: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    private var results: [String: SDUIAssetFontLoader.Outcome] = [:]
    private var continuation: CheckedContinuation<[String: SDUIAssetFontLoader.Outcome], Never>?

    init(remaining: Int) { self.remaining = remaining }

    func attach(_ continuation: CheckedContinuation<[String: SDUIAssetFontLoader.Outcome], Never>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
    }

    func record(_ sha: String, _ outcome: SDUIAssetFontLoader.Outcome) {
        lock.lock()
        guard continuation != nil else { return lock.unlock() }
        results[sha] = outcome
        remaining -= 1
        let done = remaining == 0
        lock.unlock()
        if done { finish() }
    }

    func finish() {
        lock.lock()
        let pending = continuation
        continuation = nil
        let snapshot = results
        lock.unlock()
        pending?.resume(returning: snapshot)
    }
}
