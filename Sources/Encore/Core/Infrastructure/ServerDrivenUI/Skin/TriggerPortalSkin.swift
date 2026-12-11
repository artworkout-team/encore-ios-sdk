// The portal skin on a gift trigger look (`ui.values.skin.triggerComponents`), applied after the strict
// pre-check passed on the untagged look. A port of web-sdk src/sdui/triggerSkin.ts; contract in backend
// docs/architecture/sdui-sheet-skin.md, "Trigger skin".

import Foundation

/// One trigger part's properties: the sheet's, plus a progress bar or ring's track.
struct TriggerSkinStyle: Equatable {
    var base = SkinComponentStyle()
    var trackColor: SkinColor?

    var isEmpty: Bool { base.isEmpty && trackColor == nil }
}

/// `skin.triggerComponents` after lenient reading.
struct TriggerSkinParts {
    var id: String?
    var components: [String: TriggerSkinStyle] = [:]
}

/// The presented card's surface from `presentedSurface`: only what the skin sets.
struct TriggerSurfaceStyle: Hashable, Sendable {
    /// A colour as the rewrite writes it: six-digit hex plus an opacity below 1.
    struct Ink: Hashable, Sendable {
        let hex: String
        let opacity: Double?

        var rgba: AppearanceHex.RGBA? {
            guard let solid = AppearanceHex.parse(hex) else { return nil }
            let alpha = opacity.map { UInt8((min(max($0, 0), 1) * 255).rounded()) } ?? 255
            return AppearanceHex.RGBA(r: solid.r, g: solid.g, b: solid.b, a: alpha)
        }
    }

    var fill: Ink?
    /// The skin's fill was dropped for an app background group colour, so the card draws the resolved palette.
    var appFill = false
    /// Black or white, whichever reads on ``fill``: the card's X, its circle and the ad label.
    var ink: Ink?
    var cornerRadius: Double?
    /// Set only for a width above 0.
    var borderWidth: Double?
    /// Set only with ``borderWidth``; nil draws the border in the card's ink.
    var borderColor: Ink?

    var isEmpty: Bool { self == TriggerSurfaceStyle() }
}

enum TriggerSkinRules {
    /// The card the SDK draws around a popup, half sheet or full-screen look.
    static let presentedSurface = "presentedSurface"

    // MARK: Reading

    /// Reads `skin.triggerComponents` leniently. Never throws; anything unreadable is dropped with a warning.
    /// The backend publishes only catalog parts and properties, so a part with no tagged element styles nothing.
    static func read(_ raw: SkinJSON?, warn: (String) -> Void) -> TriggerSkinParts {
        var skin = TriggerSkinParts()
        guard let object = raw?.object else { return skin }
        skin.id = object["id"]?.string
        guard let section = object["triggerComponents"] else { return skin }
        guard let entries = section.object else {
            warn("skin triggerComponents is not an object; ignored")
            return skin
        }
        for (name, value) in entries.entries {
            guard let served = value.object else {
                warn("skin triggerComponents.\(name) is not an object; ignored")
                continue
            }
            let rest = SkinObject(served.entries.filter { $0.key != "trackColor" })
            // A trigger shows no offer pictures, and its decoder refuses them.
            if let animation = rest["animation"]?.object, animation["images"] != nil {
                rest["animation"] = .object(SkinObject(animation.entries.filter { $0.key != "images" }))
                warn("skin triggerComponents.\(name).animation.images: a trigger shows no offer pictures; ignored")
            }
            var style = TriggerSkinStyle(base: SheetSkinReader.readComponentStyle(name, .object(rest), closeName: "dismissButton", warn: warn))
            // The card's X and ad label take ink from this fill, so a see-through one could hide them.
            if name == presentedSurface, let fill = style.base.fill, !SheetSkinReader.isOpaque(fill) {
                warn("skin \(presentedSurface).fill must be opaque; ignored")
                style.base.fill = nil
            }
            if let track = served["trackColor"] {
                if let color = SheetSkinReader.readColor(track) { style.trackColor = color } else { warn("skin \(name).trackColor is not a colour; ignored") }
            }
            if !style.isEmpty { skin.components[name] = style }
        }
        return skin
    }

    // MARK: Tags

    /// The look with every `component` tag removed: what the strict pre-check reads.
    static func withoutComponentTags(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(var fields):
            if case .string? = fields["component"] { fields["component"] = nil }
            return .object(fields.mapValues(withoutComponentTags))
        case .array(let items):
            return .array(items.map(withoutComponentTags))
        default:
            return value
        }
    }

    // MARK: Applying

    /// The template with the skin applied, its tags still in place (the caller removes them); with no skin, the template. Never throws.
    /// `keepTokens` are the appearance tokens app code set: an element drawn in one keeps it over the skin's colour.
    static func apply(_ template: SkinJSON, skin: TriggerSkinParts, scheme: SkinScheme, keepTokens: Set<String> = [],
                      warn: @escaping (String) -> Void) -> SkinJSON {
        var parts = skin.components
        let progress = parts.removeValue(forKey: TriggerComponent.progress.rawValue)
        parts[presentedSurface] = nil
        // The arrow's fill goes on its circle shape, so the sheet applier never sees it.
        let arrowFill = parts[TriggerComponent.arrow.rawValue]?.base.fill
        parts[TriggerComponent.arrow.rawValue]?.base.fill = nil
        guard template.object != nil, progress != nil || arrowFill != nil || !parts.isEmpty else { return template }
        var out = template.deepCopy()
        let root = out.object?["root"] ?? .null
        if let progress { applyProgress(root, progress, scheme, keepTokens) }
        if let arrowFill { applyArrowFill(root, arrowFill, scheme, keepTokens) }
        let icon = parts[TriggerComponent.icon.rawValue]?.base
        if let still = icon?.animation?.fallbackImage ?? icon?.image { iconTilesToImages(root, still) }
        if !parts.isEmpty {
            out = SheetSkinApplier.applySkin(out, components: parts.mapValues(\.base), options: .init(
                scheme: scheme, fonts: .init(heading: false, body: false), iconLabel: { _, _ in nil }, warn: warn, keepTokens: keepTokens))
            floatFramesToFrames(out.object?["root"] ?? .null)
        }
        return out
    }

    /// A trigger never floats a picture: a swapped image's `floatFrame` (at most 48 wide, 20 tall) becomes its frame.
    private static func floatFramesToFrames(_ node: SkinJSON) {
        if case .array(let items) = node { items.forEach(floatFramesToFrames); return }
        guard let object = node.object else { return }
        if let float = object["floatFrame"]?.object {
            object["floatFrame"] = nil
            let style = object["style"]?.object ?? SkinObject()
            object["style"] = .object(style)
            if style["frame"]?.object == nil {
                let frame = SkinObject()
                if let width = float["width"] { frame["maxWidth"] = width }
                if let height = float["height"] { frame["height"] = height }
                style["frame"] = .object(frame)
            }
        }
        object.entries.forEach { floatFramesToFrames($0.value) }
    }

    /// `progress` colours sit on the element (`fillColor`, `trackColor`), or on a two-capsule bar's two shapes.
    private static func applyProgress(_ node: SkinJSON, _ style: TriggerSkinStyle, _ scheme: SkinScheme, _ keepTokens: Set<String>) {
        if case .array(let items) = node { items.forEach { applyProgress($0, style, scheme, keepTokens) }; return }
        guard let object = node.object else { return }
        func paint(_ target: SkinObject?, _ key: String, _ color: SkinColor?) {
            guard let target, let color, !SheetSkinApplier.keepsAppColor(target[key], keepTokens) else { return }
            target[key] = SheetSkinApplier.colorJSON(color, scheme)
        }
        let kind = object.count == 1 ? object.keys.first : nil
        if let kind, let props = object[kind]?.object, props["component"]?.string == TriggerComponent.progress.rawValue {
            if kind == "progress" {
                paint(props, "fillColor", style.base.fill)
                paint(props, "trackColor", style.trackColor)
            } else if case .array(let children)? = props["children"] {
                let shapes = children.map { $0.object?["shape"]?.object }
                paint(shapes.first ?? nil, "fillColor", style.base.fill)
                paint(shapes.count > 1 ? shapes[1] : nil, "fillColor", style.trackColor)
            }
        }
        object.entries.forEach { applyProgress($0.value, style, scheme, keepTokens) }
    }

    /// An arrow's circle is a child shape, so `fill` paints that shape, never a square behind it.
    private static func applyArrowFill(_ node: SkinJSON, _ color: SkinColor, _ scheme: SkinScheme, _ keepTokens: Set<String>) {
        SheetSkinApplier.eachElement(node) { _, _, props in
            guard props["component"]?.string == TriggerComponent.arrow.rawValue else { return true }
            if let shape = SheetSkinApplier.firstShape(props), !SheetSkinApplier.keepsAppColor(shape["fillColor"], keepTokens) {
                shape["fillColor"] = SheetSkinApplier.colorJSON(color, scheme)
            }
            return false
        }
    }

    /// A gift tile (an `icon` zStack) becomes an image of its frame, the tile as its fallback, so the skin's picture can fill it.
    private static func iconTilesToImages(_ node: SkinJSON, _ still: String) {
        SheetSkinApplier.eachElement(node) { wrapper, kind, tile in
            guard kind == "zStack", tile["component"]?.string == TriggerComponent.icon.rawValue else { return true }
            let served = SkinObject(tile.entries.filter { $0.key != "component" })
            wrapper["zStack"] = nil
            let image = SkinObject([("component", .string(TriggerComponent.icon.rawValue)), ("url", .string(still)), ("contentMode", .string("fit"))])
            // Its frame and whether screen readers skip it, as the tile had them.
            let style = SkinObject()
            if let frame = tile["style"]?.object?["frame"]?.object { style["frame"] = .object(frame.deepCopy()) }
            if let hidden = tile["style"]?.object?["accessibilityHidden"] { style["accessibilityHidden"] = hidden.deepCopy() }
            image["style"] = .object(style)
            image["fallback"] = .object(SkinObject([("zStack", .object(served))]))
            wrapper["asyncImage"] = .object(image)
            return false
        }
    }

    /// The presented card's surface from `presentedSurface`, for `scheme`. An app `surface` keeps the card's fill.
    static func surface(_ skin: TriggerSkinParts, scheme: SkinScheme, keepTokens: Set<String> = []) -> TriggerSurfaceStyle {
        guard let style = skin.components[presentedSurface]?.base else { return TriggerSurfaceStyle() }
        func ink(_ color: SkinColor) -> TriggerSurfaceStyle.Ink? {
            let json = SheetSkinApplier.colorJSON(color, scheme).object
            return json?["hex"]?.string.map { TriggerSurfaceStyle.Ink(hex: $0, opacity: json?["opacity"]?.number) }
        }
        var surface = TriggerSurfaceStyle()
        surface.appFill = keepTokens.contains("surface") && style.fill != nil
        surface.fill = surface.appFill ? nil : style.fill.flatMap(ink)
        // The header draws in this ink, so a skin fill never hides the X or the ad label.
        if let solid = surface.fill.flatMap({ AppearanceHex.parse($0.hex) }) {
            surface.ink = TriggerSurfaceStyle.Ink(hex: solid.luminance > 0.179 ? "#000000" : "#FFFFFF", opacity: nil)
        }
        surface.cornerRadius = style.cornerRadius
        if let width = style.borderWidth, width > 0 {
            surface.borderWidth = width
            surface.borderColor = style.borderColor.flatMap(ink)
        }
        return surface
    }
}

/// The served portal skin for one palette, as a value: equal skins, schemes and app tokens compare equal, so a
/// redraw with the same look, skin, scheme and app tokens decodes the same tree.
struct TriggerPortalSkin: Hashable, Sendable {
    /// `values.skin` as sorted-key JSON.
    let json: Data
    let scheme: SkinScheme
    /// The appearance tokens app code set (``TriggerTheme/appTokens(_:)``): their colours win over the skin's.
    let keepTokens: Set<String>

    /// Nil for no skin or one that is not an object.
    init?(_ raw: JSONValue?, scheme: SkinScheme, keepTokens: Set<String> = []) {
        guard case .object? = raw, let raw else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let json = try? encoder.encode(raw) else { return nil }
        self.json = json
        self.scheme = scheme
        self.keepTokens = keepTokens
    }

    private var parsed: SkinJSON? { try? SkinJSON.parse(json) }

    /// The last few skinned trees: each mounted trigger redraws its own look on every body pass.
    final class Recent: @unchecked Sendable {
        private struct Entry { let skin: TriggerPortalSkin, root: JSONValue, appIcon: Bool, out: JSONValue }
        private let lock = NSLock()
        private var entries: [Entry] = []
        private var count = 0
        /// How many times a skin was parsed and applied; a redraw of the same look, skin, scheme and app tokens adds none.
        var applications: Int { lock.lock(); defer { lock.unlock() }; return count }

        func out(_ skin: TriggerPortalSkin, _ root: JSONValue, _ appIcon: Bool, make: () -> JSONValue) -> JSONValue {
            lock.lock()
            let hit = entries.first { $0.skin == skin && $0.appIcon == appIcon && $0.root == root }
            lock.unlock()
            if let hit { return hit.out }
            let out = make()
            lock.lock()
            count += 1
            entries = [Entry(skin: skin, root: root, appIcon: appIcon, out: out)] + entries.prefix(7)
            lock.unlock()
            return out
        }
    }
    static let recent = Recent()

    /// The look's root with the skin applied and its tags removed; the untagged root if anything fails.
    /// `appIcon` is true when the app's own icon image fills the slot: it wins over the skin's icon picture and Lottie.
    func apply(to root: JSONValue, appIcon: Bool = false) -> JSONValue {
        Self.recent.out(self, root, appIcon) { applied(to: root, appIcon: appIcon) }
    }

    private func applied(to root: JSONValue, appIcon: Bool) -> JSONValue {
        let raw = parsed
        let warn = Self.warner(id: raw?.object?["id"]?.string)
        let template = SkinJSON.object(SkinObject([("root", SkinJSON(root))]))
        var skin = TriggerSkinRules.read(raw, warn: warn)
        if appIcon {
            skin.components[TriggerComponent.icon.rawValue]?.base.image = nil
            skin.components[TriggerComponent.icon.rawValue]?.base.animation = nil
        }
        let skinned = TriggerSkinRules.apply(template, skin: skin, scheme: scheme, keepTokens: keepTokens, warn: warn)
        guard let out = skinned.object?["root"], let decoded = try? JSONDecoder().decode(JSONValue.self, from: out.serialized()) else {
            return TriggerSkinRules.withoutComponentTags(root)
        }
        return TriggerSkinRules.withoutComponentTags(decoded)
    }

    /// The presented card's surface for this palette.
    var surface: TriggerSurfaceStyle {
        TriggerSkinRules.surface(TriggerSkinRules.read(parsed, warn: { _ in }), scheme: scheme, keepTokens: keepTokens)
    }

    /// Keys already logged, behind one lock.
    private final class Logged: @unchecked Sendable {
        private let lock = NSLock()
        private var keys: Set<String> = []
        func first(_ key: String) -> Bool { lock.lock(); defer { lock.unlock() }; return keys.insert(key).inserted }
    }
    private static let logged = Logged()

    /// Logs once per skin id that the skinned look did not decode, so the view drew it without this skin.
    func warnUndecodable() {
        Self.warner(id: parsed?.object?["id"]?.string)("the skinned look does not decode; drawing it without the portal skin")
    }

    /// Logs each warning once per skin id and message.
    private static func warner(id: String?) -> (String) -> Void {
        { message in
            let fresh = logged.first("\(id ?? "")|\(message)")
            if fresh { Logger.warn(.presentation, "[SKIN] Trigger skin: \(id.map { "[skin \($0)] " } ?? "")\(message)") }
        }
    }
}
