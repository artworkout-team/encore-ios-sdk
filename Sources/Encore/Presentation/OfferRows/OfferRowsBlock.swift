// The embedded rows' template: the sheet variant's tagged `offerBlock` lifted out of its sheet, on the raw
// JSON before decode, as the sheet skin works. See docs/architecture/embedded-offer-rows.md.

import Foundation

/// How a row tap claims in the embedded block (D-8).
internal enum OfferRowsTap: Equatable {
    /// The row's own button claims, or nothing selects: the block draws as served.
    case asServed
    /// The row selects and the variant's `primaryButton` runs this action for the selected offer.
    case primaryButton(Data)
}

/// The embedded template and what the rows view needs to know about it.
internal struct OfferRowsBlock {
    /// A sheet template whose `root` is the block, ready to decode as `SDUIConfig`.
    let template: SkinJSON
    let tap: OfferRowsTap
    /// The block draws its offers as a grid (a `forEach` with `columns`).
    let isGrid: Bool
    /// The first offers loop's `offset` and `limit`.
    var window: (offset: Int, limit: Int?) = (0, nil)

    /// How many of `total` offers the loop draws.
    func shownCount(of total: Int) -> Int {
        let rest = max(total - max(window.offset, 0), 0)
        return window.limit.map { min(max($0, 0), rest) } ?? rest
    }
}

internal enum OfferRowsBlockBuilder {
    static let blockTag = "offerBlock"

    /// Why a template has no embeddable block; the rows fall back to the default variant's (D-10).
    enum Refusal: String, Error {
        case noTag = "no_offer_block_tag"
        case scene = "scene"
        case noPrimaryButton = "no_primary_button"
        case nestedScroll = "nested_vertical_scroll"
    }

    /// The block from `raw`, or why it cannot stand alone.
    static func build(_ raw: SkinJSON) -> Result<OfferRowsBlock, Refusal> {
        guard let config = raw.object, let root = config["root"],
              let found = findTagged(blockTag, in: root, path: []) else { return .failure(.noTag) }
        let block = found.element.deepCopy()
        if contains(kind: "scene", in: block) { return .failure(.scene) }

        let tap: OfferRowsTap
        if rowsSelect(block) {
            guard let action = nearestPrimaryAction(in: root, to: found.path) else { return .failure(.noPrimaryButton) }
            tap = .primaryButton(action.serialized())
        } else {
            tap = .asServed
        }

        let cut = unwrap(block)
        if holdsVerticalScroll(cut, root: scrollContent(of: block) ?? cut) { return .failure(.nestedScroll) }

        let embedded = SkinObject(config.entries.map { ($0.key, $0.key == "root" ? cut : $0.value.deepCopy()) })
        return .success(OfferRowsBlock(template: .object(embedded), tap: tap, isGrid: hasGrid(block), window: window(of: block)))
    }

    // MARK: - The block's own box

    /// The block element without its own panel: no fill, no clip, no `infinity` frame entry (backend#1494 decision 2).
    /// Padding and fixed sizes stay. A vertical scroll view gives way to its content: the rows view owns the scroll.
    static func unwrap(_ element: SkinJSON) -> SkinJSON {
        guard let (kind, props) = single(element) else { return element }
        if let style = props["style"]?.object {
            style["backgroundColor"] = nil
            style["clipped"] = nil
            if let frame = style["frame"]?.object {
                for entry in frame.entries where entry.value.string == "infinity" { frame[entry.key] = nil }
                if frame.count == 0 { style["frame"] = nil }
            }
            if style.count == 0 { props["style"] = nil }
        }
        guard kind == "scrollView", (props["axis"]?.string ?? "vertical") == "vertical", let content = props["content"] else {
            return element
        }
        // Padding and the like on the scroll view stay, on a stack around its content.
        guard let style = props["style"], style.object?.count ?? 0 > 0 else { return content }
        return .object(SkinObject([("vStack", .object(SkinObject([("children", .array([content])), ("style", style)])))]))
    }

    /// A vertical scroll view's content: the cut's root even when the scroll's padding wraps it in a stack.
    private static func scrollContent(of element: SkinJSON) -> SkinJSON? {
        guard let (kind, props) = single(element), kind == "scrollView", props["axis"]?.string != "horizontal" else { return nil }
        return props["content"]
    }

    /// A vertical scroll or a lazy `vStack` below the cut's root, which the rows' own scroll cannot host (as Android and web).
    private static func holdsVerticalScroll(_ node: SkinJSON, root: SkinJSON) -> Bool {
        let rootProps = single(root)?.1
        var found = false
        eachProps(node) { object in
            guard object.count == 1, let (kind, props) = single(.object(object)) else { return }
            if kind == "scrollView", props["axis"]?.string != "horizontal" { found = true }
            if kind == "vStack", case .bool(true)? = props["lazy"], props !== rootProps { found = true }
        }
        return found
    }

    // MARK: - Row container (D-6, D-11)

    /// Strips every row and card container's fill, border, shadow and selected outline, in place.
    /// Returns false, changing nothing, when an offer text inside a row draws in a fixed colour.
    @discardableResult
    static func makeTransparent(_ template: SkinJSON) -> Bool {
        var containers: [SkinObject] = []
        eachProps(template) { props in
            if let tag = props["component"]?.string, tag == "offerRow" || tag == "offerCard" { containers.append(props) }
        }
        if containers.contains(where: { hasFixedTextColour(.object($0)) }) { return false }
        for props in containers {
            guard let style = props["style"]?.object else { continue }
            // `backgroundElement` is the row's fill layer: a skin's fill twin or background image.
            for key in ["backgroundColor", "backgroundElement", "shadow", "borderWidth", "borderColor", "gradientBorder"] { style[key] = nil }
        }
        _ = blankSelectedOutlines(template)
        return true
    }

    /// Every `offerRowSelected` element as `empty`, in place, as web's `transparentRows` does (the shared golden).
    private static func blankSelectedOutlines(_ node: SkinJSON) -> SkinJSON {
        if let props = single(node)?.1, props["component"]?.string == "offerRowSelected" {
            return .object(SkinObject([("empty", .object(SkinObject([])))]))
        }
        switch node {
        case .object(let object):
            for entry in object.entries { object[entry.key] = blankSelectedOutlines(entry.value) }
            return node
        case .array(let items):
            return .array(items.map(blankSelectedOutlines))
        default:
            return node
        }
    }

    // MARK: - Grid as a carousel (D-13)

    /// A carousel card's share of the slot: two cards and a peek of the third.
    static let carouselCardFraction = 1 / 2.4

    /// Each offer grid as a one-row horizontal scroll of cards, each `carouselCardFraction` of the slot wide.
    static func makeCarousel(_ template: SkinJSON) -> SkinJSON {
        mapElements(template) { element in
            guard let (kind, props) = single(element), kind == "forEach", isOfferGrid(props) else { return nil }
            let loop = element.deepCopy()
            guard let loopProps = single(loop)?.1 else { return nil }
            let spacing = loopProps["gridSpacing"] ?? .number(12)
            loopProps["columns"] = nil
            loopProps["gridSpacing"] = nil
            if let item = loopProps["itemTemplate"] {
                // A stack sized against the scroll view around the card, whatever element the card is.
                let frame = SkinJSON.object(SkinObject([("relativeWidth", .number(carouselCardFraction))]))
                loopProps["itemTemplate"] = .object(SkinObject([("vStack", .object(SkinObject([
                    ("children", .array([item])), ("style", frame),
                ])))]))
            }
            let row = SkinJSON.object(SkinObject([("hStack", .object(SkinObject([
                ("spacing", spacing), ("alignment", .string("top")), ("children", .array([loop])),
            ])))]))
            return .object(SkinObject([("scrollView", .object(SkinObject([
                ("axis", .string("horizontal")), ("showsIndicators", .bool(false)), ("content", row),
            ])))]))
        }
    }

    /// A copy of `node` with every element `replace` answers for swapped, outermost first.
    private static func mapElements(_ node: SkinJSON, _ replace: (SkinJSON) -> SkinJSON?) -> SkinJSON {
        if single(node) != nil, let replaced = replace(node) { return replaced }
        switch node {
        case .object(let object):
            return .object(SkinObject(object.entries.map { ($0.key, mapElements($0.value, replace)) }))
        case .array(let items):
            return .array(items.map { mapElements($0, replace) })
        default:
            return node
        }
    }

    // MARK: - Walks

    private struct Found {
        let element: SkinJSON
        let path: [String]
    }

    /// `{kind: props}`, the shape of every element.
    private static func single(_ element: SkinJSON) -> (String, SkinObject)? {
        guard let object = element.object, object.count == 1, let entry = object.entries.first,
              let props = entry.value.object else { return nil }
        return (entry.key, props)
    }

    private static func findTagged(_ tag: String, in node: SkinJSON, path: [String]) -> Found? {
        switch node {
        case .object(let object):
            if object.count == 1, let entry = object.entries.first, entry.value.object?["component"]?.string == tag {
                return Found(element: node, path: path)
            }
            for entry in object.entries {
                if let found = findTagged(tag, in: entry.value, path: path + [entry.key]) { return found }
            }
        case .array(let items):
            for (index, item) in items.enumerated() {
                if let found = findTagged(tag, in: item, path: path + ["\(index)"]) { return found }
            }
        default: break
        }
        return nil
    }

    /// The `primaryButton` on the block's screen: of those whose `stateEquals` gates admit the block's state, the
    /// one whose path shares the longest prefix with the block's. Other conditions (a selection) do not count.
    private static func nearestPrimaryAction(in root: SkinJSON, to blockPath: [String]) -> SkinJSON? {
        var blockGate = StateGate()
        var candidates: [(path: [String], gate: StateGate, action: SkinJSON)] = []
        func visit(_ node: SkinJSON, _ path: [String], _ gate: StateGate) {
            if path == blockPath { blockGate = gate }
            switch node {
            case .object(let object):
                if let (kind, props) = single(node) {
                    if props["component"]?.string == "primaryButton", let action = props["action"] {
                        candidates.append((path, gate, action))
                    }
                    if kind == "conditional" {
                        for entry in props.entries {
                            let inner = ["ifTrue", "ifFalse"].contains(entry.key)
                                ? gate.entering(props["condition"], branch: entry.key) : gate
                            visit(entry.value, path + [kind, entry.key], inner)
                        }
                        return
                    }
                }
                for entry in object.entries { visit(entry.value, path + [entry.key], gate) }
            case .array(let items):
                for (index, item) in items.enumerated() { visit(item, path + ["\(index)"], gate) }
            default: break
            }
        }
        visit(root, [], StateGate())
        var best: (shared: Int, action: SkinJSON)?
        for candidate in candidates where candidate.gate.admitsTogether(with: blockGate) {
            let shared = zip(candidate.path, blockPath).prefix { $0 == $1 }.count
            if shared > (best?.shared ?? -1) { best = (shared, candidate.action) }
        }
        return best?.action
    }

    /// The states a path's `stateEquals` conditionals allow: those it must be in, and those it must not.
    private struct StateGate {
        var must: Set<String> = []
        var mustNot: Set<String> = []

        func entering(_ condition: SkinJSON?, branch: String) -> StateGate {
            var gate = self
            let holds = branch == "ifTrue"
            if let state = condition?.object?["stateEquals"]?.string {
                if holds { gate.must.insert(state) } else { gate.mustNot.insert(state) }
            } else if let state = condition?.object?["not"]?.object?["stateEquals"]?.string {
                if holds { gate.mustNot.insert(state) } else { gate.must.insert(state) }
            }
            return gate
        }

        /// Some one state shows both paths.
        func admitsTogether(with other: StateGate) -> Bool {
            let must = must.union(other.must)
            return must.count <= 1 && must.isDisjoint(with: mustNot.union(other.mustNot))
        }
    }

    /// Whether an offer row's own tap selects rather than claims.
    private static func rowsSelect(_ block: SkinJSON) -> Bool {
        var selects = false
        var claims = false
        eachProps(block) { props in
            guard props["dataSource"]?.string == "offers", let item = props["itemTemplate"] else { return }
            eachProps(item) { inner in
                switch inner["action"]?.object?["type"]?.string {
                case "selectOffer", "setOfferIndex": selects = true
                case "claimOffer": claims = true
                default: break
                }
            }
        }
        return selects && !claims
    }

    private static func hasGrid(_ block: SkinJSON) -> Bool {
        var grid = false
        eachProps(block) { props in
            if isOfferGrid(props) { grid = true }
        }
        return grid
    }

    /// An offers loop of two or more columns, the test Android and web use; `columns: 1` draws a list.
    private static func isOfferGrid(_ props: SkinObject) -> Bool {
        props["dataSource"]?.string == "offers" && (props["columns"]?.number ?? 0) >= 2
    }

    private static func window(of block: SkinJSON) -> (offset: Int, limit: Int?) {
        var found: SkinObject?
        eachProps(block) { props in
            if found == nil, props["dataSource"]?.string == "offers", props["itemTemplate"] != nil { found = props }
        }
        return (Int(found?["offset"]?.number ?? 0), found?["limit"]?.number.map { Int($0) })
    }

    private static func contains(kind: String, in node: SkinJSON) -> Bool {
        var found = false
        eachProps(node) { object in
            if object.count == 1, object.entries.first?.key == kind, object.entries.first?.value.object != nil { found = true }
        }
        return found
    }

    /// An offer title or detail coloured by a literal hex, which cannot follow the host's scheme. A CTA's own
    /// label sits on its button's fill, so it does not count (as on Android and web).
    private static func hasFixedTextColour(_ node: SkinJSON) -> Bool {
        var fixed = false
        eachProps(node) { object in
            guard object.count == 1, let props = object.entries.first?.value.object,
                  let tag = props["component"]?.string, offerTexts.contains(tag) else { return }
            if props["color"]?.object?["hex"] != nil { fixed = true }
        }
        return fixed
    }

    private static let offerTexts: Set<String> = ["offerTitle", "offerDetail"]

    /// Every object in the tree, depth first.
    private static func eachProps(_ node: SkinJSON, _ visit: (SkinObject) -> Void) {
        switch node {
        case .object(let object):
            visit(object)
            for entry in object.entries { eachProps(entry.value, visit) }
        case .array(let items):
            for item in items { eachProps(item, visit) }
        default: break
        }
    }
}
