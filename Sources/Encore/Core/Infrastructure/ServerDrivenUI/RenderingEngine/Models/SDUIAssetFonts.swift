// A variant's hosted fonts (amendment 5): the root `fonts` map, decoded leniently, and the decode scope through which
// a sheet text's `asset:<id>` family resolves to the declared file's sha256, so two variants' ids never share a face.

import Foundation

/// One usable `fonts` entry.
struct SDUIAssetFontDeclaration: Equatable, Sendable {
    let id: String
    let url: String
    let sha256: String
    let bytes: Int

    /// The cache file's extension, from the url the validator pinned.
    var fileExtension: String { url.lowercased().hasSuffix(".otf") ? "otf" : "ttf" }
}

/// Why an `asset:` text draws the fallback face. The raw value is a `sdk_scene_session.font_misses` reason.
enum SDUIAssetFontMiss: String, Error, Equatable, Sendable {
    /// The fetch failed (transport or a non-2xx answer).
    case fetchFailed = "fetch_failed"
    case shaMismatch = "sha_mismatch"
    /// Declared, or downloaded, past 256 KB.
    case tooLarge = "too_large"
    /// Past the first two fonts.
    case tooMany = "too_many"
    /// An entry whose id, url, sha256 or bytes is not the validator's shape; dropped at decode.
    case malformed
    /// Still loading when the load gate closed; it lands in the disk cache for the next presentation.
    case late
    /// Not an allowed font url.
    case badURL = "bad_url"
    case decodeFailed = "decode_failed"
    /// A family naming an id the variant does not declare.
    case undeclared
}

/// A sheet text's `asset:` family: its id, and the sha its file must have (nil when no usable entry declares it).
struct SDUIAssetFontRef: Equatable, Hashable, Sendable {
    let id: String
    let sha256: String?
}

/// The root `fonts` map: the usable entries, and every id whose texts already know they draw the fallback.
struct SDUIAssetFonts: Equatable, Sendable, Decodable {
    static let familyPrefix = "asset:"
    static let maxFonts = 2
    static let maxBytes = 262_144

    var usable: [String: SDUIAssetFontDeclaration] = [:]
    var misses: [String: SDUIAssetFontMiss] = [:]

    static let empty = SDUIAssetFonts()

    init() {}

    /// The id an `asset:` family names, else nil.
    static func id(of family: String) -> String? {
        family.hasPrefix(familyPrefix) ? String(family.dropFirst(familyPrefix.count)) : nil
    }

    private struct Key: CodingKey {
        let stringValue: String
        init(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { nil }
    }

    private struct Entry: Decodable {
        let url: String?
        let sha256: String
        let bytes: Int
    }

    /// Never throws: a value that is not an object reads as no fonts, and a bad entry is a miss for its texts. The
    /// first two well-formed ones by id load; a decoder hands keys back in no document order.
    init(from decoder: Decoder) throws {
        guard let container = try? decoder.container(keyedBy: Key.self) else { return }
        for key in container.allKeys.sorted(by: { $0.stringValue < $1.stringValue }) {
            let id = key.stringValue
            guard Self.isValidId(id), let entry = try? container.decode(Entry.self, forKey: key),
                  Self.isValidSha(entry.sha256), entry.bytes > 0 else {
                Logger.warn(.presentation, "[FONTS] dropped malformed font '\(id)'")
                misses[id] = .malformed
                continue
            }
            guard entry.bytes <= Self.maxBytes else {
                Logger.warn(.presentation, "[FONTS] font '\(id)' declares \(entry.bytes) bytes, over \(Self.maxBytes)")
                misses[id] = .tooLarge
                continue
            }
            guard let url = entry.url else {
                misses[id] = .badURL
                continue
            }
            guard usable.count < Self.maxFonts else {
                Logger.warn(.presentation, "[FONTS] font '\(id)' is past the first \(Self.maxFonts)")
                misses[id] = .tooMany
                continue
            }
            usable[id] = SDUIAssetFontDeclaration(id: id, url: url, sha256: entry.sha256, bytes: entry.bytes)
        }
    }

    private static func isValidId(_ id: String) -> Bool {
        guard let first = id.unicodeScalars.first, ("a"..."z").contains(first), id.count <= 32 else { return false }
        return id.unicodeScalars.allSatisfy { $0.isASCII && CharacterSet.alphanumerics.contains($0) }
    }

    private static func isValidSha(_ sha: String) -> Bool {
        sha.count == 64 && sha.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }
}

// MARK: - Scene card faces

extension SDUIAssetFonts {
    /// These fonts with every undeclared `asset:` id the scenes' `element` textures name: a card face decodes only
    /// when drawn, yet its ids count from the variant's decode.
    func notingSceneFaceFamilies(in root: SDUIElement) -> SDUIAssetFonts {
        var ids = Set<String>()
        func walk(_ element: SDUIElement) {
            if case .scene(let scene) = element { ids.formUnion(scene.faceFontIds) }
            element.children.forEach(walk)
        }
        walk(root)
        var result = self
        for id in ids where usable[id] == nil && misses[id] == nil { result.misses[id] = .undeclared }
        return result
    }

    /// The `asset:` ids named inside a raw scene's `element` textures, whether or not the scene parses.
    static func faceFontIds(inScene raw: SceneJSON) -> Set<String> {
        var ids = Set<String>()
        for texture in raw.objectValue?["textures"]?.objectValue?.values ?? [:].values {
            if let element = texture.objectValue?["element"] { collectFamilies(element, inFont: false, into: &ids) }
        }
        return ids
    }

    private static func collectFamilies(_ json: SceneJSON, inFont: Bool, into ids: inout Set<String>) {
        switch json {
        case .object(let object):
            if inFont, let id = object["family"]?.stringValue.flatMap(id(of:)) { ids.insert(id) }
            for (key, child) in object { collectFamilies(child, inFont: key == "font", into: &ids) }
        case .array(let items):
            for item in items { collectFamilies(item, inFont: false, into: &ids) }
        default:
            break
        }
    }
}

// MARK: - Decode scope

/// The fonts a variant's decode is inside, so `SDUIFont` can resolve `asset:` with no decoder plumbing.
final class SDUIAssetFontScope: @unchecked Sendable {
    @TaskLocal static var current: SDUIAssetFontScope?

    let fonts: SDUIAssetFonts
    private let lock = NSLock()
    private var referenced: Set<String> = []

    private init(_ fonts: SDUIAssetFonts) { self.fonts = fonts }

    func resolve(_ id: String) -> SDUIAssetFontRef {
        lock.lock()
        referenced.insert(id)
        lock.unlock()
        return SDUIAssetFontRef(id: id, sha256: fonts.usable[id]?.sha256)
    }

    /// Runs a synchronous decode inside `fonts`; the result's fonts add every referenced id nothing declares.
    static func decoding<T>(_ fonts: SDUIAssetFonts, _ body: () throws -> T) rethrows -> (value: T, fonts: SDUIAssetFonts) {
        let scope = SDUIAssetFontScope(fonts)
        let value = try $current.withValue(scope) { try body() }
        var result = fonts
        scope.lock.lock()
        for id in scope.referenced where fonts.usable[id] == nil && fonts.misses[id] == nil { result.misses[id] = .undeclared }
        scope.lock.unlock()
        return (value, result)
    }
}
