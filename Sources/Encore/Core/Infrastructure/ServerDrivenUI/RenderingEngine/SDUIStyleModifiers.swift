//
//  SDUIStyleModifiers.swift
//  Encore
//
//  Style modifiers for Server-Driven UI elements
//

import SwiftUI

// MARK: - Style Modifier (broken into sub-modifiers for compiler performance)

/// Interpolates whatever changed when the state machine moved.
///
/// Applied unconditionally but INERT unless the element declares `stateStyles`,
/// so no shipped variant gains an animation it did not ask for.
@available(iOS 17.0, *)
struct SDUIStateAnimationModifier: ViewModifier {
    let spec: SDUIAnimationSpec?
    let state: String

    func body(content: Content) -> some View {
        if let animation = Self.animation(for: spec) {
            content.animation(animation, value: state)
        } else {
            content
        }
    }

    /// Nil means a hard cut, which is what every transition does today.
    static func animation(for spec: SDUIAnimationSpec?) -> Animation? {
        guard let spec else { return nil }
        let base = undelayed(spec)
        let delay = spec.resolvedDelay * SDUIPhase0TimeScale.value
        return delay > 0 ? base.delay(delay) : base
    }

    private static func undelayed(_ spec: SDUIAnimationSpec) -> Animation {
        if let token = spec.curveToken.flatMap(SDUIMotionToken.init(rawValue:)) {
            // The token applies the capture's slow motion itself.
            return token.animation(duration: spec.duration.map { _ in spec.resolvedDuration })
        }
        // A delayed (Phase 0) spec is slowed with its delay in a capture; everything else runs as on main.
        let duration = spec.resolvedDuration * (spec.delay != nil ? SDUIPhase0TimeScale.value : 1)
        switch spec.curve ?? .easeInOut {
        case .linear: return .linear(duration: duration)
        case .easeIn: return .easeIn(duration: duration)
        case .easeOut: return .easeOut(duration: duration)
        case .easeInOut: return .easeInOut(duration: duration)
        // Physics, but the template still sets the pace: `duration` is the
        // spring's RESPONSE. Floored, because a response of 0 is an infinitely
        // stiff spring and would turn `duration: 0` into a cut.
        case .spring:
            return .spring(response: spec.resolvedSpringResponse, dampingFraction: 0.6)
        }
    }
}

@available(iOS 17.0, *)
struct SDUIStyleModifier: ViewModifier {
    let style: SDUIStyle?

    /// The state, read as a value: through the context reference the read is untracked, so SwiftUI
    /// skipped this body on a state change and every per-state style stayed inert on a mounted sheet.
    @Environment(\.sduiCurrentState) private var currentState
    @Environment(\.sduiVerticalSpacing) private var verticalSpacing

    /// Shipped variants keep origin/main's rendering exactly (P1-3): only an element that uses a Phase 0
    /// motion key (`rotation3D`, `stateAnimation.delay` or `.curveToken`) takes the scoped path, whose state
    /// change animates its own opacity and transforms instead of the whole subtree.
    @ViewBuilder
    func body(content: Content) -> some View {
        if style?.usesPhase0Motion == true {
            scopedBody(content)
        } else {
            mainBody(content)
        }
    }

    // MARK: - origin/main's path, unchanged

    private func mainBody(_ content: Content) -> some View {
        // Resolved once: `applied` reads it 31 times, and each resolve copies a struct of ten heap-backed optionals.
        applied(content, active: style?.resolved(forState: currentState))
            // Keyed on the STATE, not on the resolved values. SwiftUI needs one
            // stable element whose properties changed, which is the whole
            // reason this rides a per-state style instead of a `conditional`:
            // a conditional swaps identity, so there is nothing to interpolate.
            .modifier(SDUIStateAnimationModifier(
                spec: style?.animatesStateChange == true ? style?.stateAnimation : nil,
                state: currentState
            ))
    }

    @ViewBuilder
    private func applied(_ content: Content, active: SDUIStyle?) -> some View {
        content
            .modifier(SDUILeadingStyleChain(active: active, verticalSpacing: verticalSpacing))
            .modifier(SDUIOpacityModifier(opacity: active?.opacity))
            .modifier(SDUIMiddleStyleChain(active: active))
            // Transforms applied last — after frame/background/overlay resolve —
            // so scale/rotation/offset move the fully-composed element.
            .modifier(SDUIScaleModifier(scale: active?.scale))
            .modifier(SDUIRotationModifier(degrees: active?.rotation))
            .modifier(SDUIOffsetModifier(offset: active?.offset))
            .modifier(SDUITrailingModifiers(active: active))
    }

    // MARK: - The Phase 0 path

    private func scopedBody(_ content: Content) -> some View {
        // Resolved once: `applied` reads it 31 times, and each resolve copies a struct of ten heap-backed optionals.
        let active = style?.resolved(forState: currentState)
        // Only the transforms and the opacity a state can change animate, each inside a scoped
        // `animation` body at its usual place in the chain: frame, padding and position never interpolate
        // from a state change (B3). Keyed implicitly on the state: only a state change moves these values.
        let animation = style?.animatesStateChange == true ? SDUIStateAnimationModifier.animation(for: style?.stateAnimation) : nil
        return scopedApplied(content, active: active, animation: animation)
    }

    private func scopedApplied(_ content: Content, active: SDUIStyle?, animation: Animation?) -> some View {
        content
            .modifier(SDUILeadingStyleChain(active: active, verticalSpacing: verticalSpacing))
            .modifier(SDUIAnimatedOpacity(opacity: active?.opacity, animation: animation))
            .modifier(SDUIMiddleStyleChain(active: active))
            // Transforms applied last — after frame/background/overlay resolve —
            // so scale/rotation/offset move the fully-composed element.
            .modifier(SDUIAnimatedTransforms(active: active, style: style, animation: animation))
            .modifier(SDUITrailingModifiers(active: active))
    }
}

/// Opacity, animated on a state change only when the element declares `stateStyles`; otherwise it
/// inherits whatever transaction a parent runs, as before.
@available(iOS 17.0, *)
struct SDUIAnimatedOpacity: ViewModifier {
    let opacity: CGFloat?
    let animation: Animation?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let animation {
            content.animation(animation) { $0.opacity(Double(opacity ?? 1)) }
        } else {
            content.modifier(SDUIOpacityModifier(opacity: opacity))
        }
    }
}

/// Scale, rotation, rotation3D and offset, scoped the same way.
@available(iOS 17.0, *)
struct SDUIAnimatedTransforms: ViewModifier {
    let active: SDUIStyle?
    let style: SDUIStyle?
    let animation: Animation?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let animation {
            content.animation(animation) { transforms($0) }
        } else {
            transforms(content)
        }
    }

    /// Identity values, not optional branches: a state that adds a scale animates from 1 instead of
    /// swapping the subtree (P2-4).
    private func transforms<V: View>(_ view: V) -> some View {
        view
            .scaleEffect(active?.scale ?? 1)
            .rotationEffect(.degrees(active?.rotation ?? 0))
            .modifier(SDUIRotation3DGate(style: style, rotation: active?.rotation3D))
            .offset(x: active?.offset?.x ?? 0, y: active?.offset?.y ?? 0)
    }
}

/// The style steps before opacity, shared by main's path and the Phase 0 path so a new key can't drift
/// between them (N-i7). The same modifiers in the same order as before; only the grouping is new.
@available(iOS 17.0, *)
struct SDUILeadingStyleChain: ViewModifier {
    let active: SDUIStyle?
    /// The parent's factor, read by the style modifier (this chain sets the children's).
    let verticalSpacing: CGFloat

    func body(content: Content) -> some View {
        content
            // Space inside a fixed height frees nothing, so the children keep their authored spacing. Always set,
            // so the structure is the same at every factor and a rotation never rebuilds the subtree.
            .environment(\.sduiVerticalSpacing, SDUIVerticalSpacing.childScale(active, factor: verticalSpacing))
            .modifier(SDUIContainerRelativeFrameModifier(config: active?.containerRelativeFrame))
            .modifier(SDUIRelativeFrameModifier(width: active?.relativeWidth, height: active?.relativeHeight))
            .modifier(SDUISafeAreaPaddingModifier(config: active?.safeAreaPadding))
            .modifier(SDUIPaddingModifier(
                padding: active?.padding,
                verticalScale: SDUIVerticalSpacing.paddingScale(active, factor: verticalSpacing)
            ))
            .modifier(SDUIFrameModifier(frame: active?.frame))
            .modifier(SDUIFixedSizeModifier(fixedSize: active?.fixedSize))
            // Over the laid-out frame, inside the element's clip and corner.
            .modifier(SDUIElementAnimationModifier(spec: active?.animation, persistKey: active?.persistKey?.value))
            .modifier(SDUIClippedModifier(clipped: active?.clipped))
            // Fill + corner-radius clip + shadow composed together so the drop
            // shadow is cast by the filled rounded SHAPE (behind the content,
            // outside the clip) and never clipped into a hard rectangle.
            .modifier(SDUISurfaceModifier(
                backgroundColor: active?.backgroundColor,
                cornerRadius: active?.cornerRadii == nil ? active?.cornerRadius : nil,
                cornerRadii: active?.cornerRadii,
                shadow: active?.shadow
            ))
            .modifier(SDUIBorderModifier(width: active?.borderWidth, color: active?.borderColor, cornerRadius: active?.cornerRadius))
            .modifier(SDUIGradientBorderModifier(border: active?.gradientBorder, fallbackCornerRadius: active?.cornerRadius))
            .modifier(SDUIInnerShadowModifier(innerShadow: active?.innerShadow, cornerRadius: active?.resolvedCornerRadius ?? 0))
    }
}

/// The style steps between opacity and the transforms, shared the same way.
@available(iOS 17.0, *)
struct SDUIMiddleStyleChain: ViewModifier {
    let active: SDUIStyle?

    func body(content: Content) -> some View {
        content
            .modifier(SDUIClipShapeModifier(clipShape: active?.clipShape))
            .modifier(SDUISafeAreaModifier(ignoresSafeArea: active?.ignoresSafeArea))
            .modifier(SDUILayoutPriorityModifier(priority: active?.layoutPriority))
    }
}

/// The modifiers that follow the transforms.
@available(iOS 17.0, *)
struct SDUITrailingModifiers: ViewModifier {
    let active: SDUIStyle?

    func body(content: Content) -> some View {
        content
            // Motion and trigger vocabulary; each is a no-op when its key is absent.
            .modifier(SDUIMotionModifier(enter: active?.enter, loop: active?.loop, exit: active?.exit, persistKey: active?.persistKey?.value))
            .modifier(SDUIAfterModifier(after: active?.after))
            .modifier(SDUILayoutDirectionModifier(direction: active?.layoutDirection))
            .modifier(SDUIAccessibilityHiddenModifier(hidden: active?.accessibilityHidden))
            // Scroll-driven transforms wrap the composed element so they
            // animate the whole card (transform + fill) as it scrolls.
            .modifier(SDUIScrollTransitionModifier(transition: active?.scrollTransition))
            .modifier(SDUIScrollFadeModifier(fade: active?.scrollFade))
    }
}

/// `rotation3D` only on an element whose style mentions it anywhere (base or any state), so identity is
/// stable within that element and every other element pays nothing (P1-7).
@available(iOS 17.0, *)
struct SDUIRotation3DGate: ViewModifier {
    let style: SDUIStyle?
    let rotation: SDUIRotation3D?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let style, style.usesRotation3D {
            content.modifier(SDUIRotation3DModifier(rotation: rotation))
        } else {
            content
        }
    }
}

@available(iOS 17.0, *)
struct SDUIPaddingModifier: ViewModifier {
    let padding: SDUIPadding?
    var verticalScale: CGFloat = 1
    func body(content: Content) -> some View {
        content.padding(SDUIVerticalSpacing.scaled(padding?.edgeInsets ?? EdgeInsets(), vertical: verticalScale))
    }
}

@available(iOS 17.0, *)
struct SDUIFrameModifier: ViewModifier {
    let frame: SDUIFrame?
    @Environment(\.sduiFrameCaps) private var caps
    @Environment(\.sduiTriggerTree) private var triggerTree

    @ViewBuilder
    func body(content: Content) -> some View {
        let sized = content
            .environment(\.sduiFrameCaps, SDUIFrameCaps(frame, inside: caps))
            .frame(width: frame?.width, height: frame?.height)
        // In a trigger tree a finite maximum (with no minimum) only caps, as Android's widthIn
        // does: the content keeps its own size up to it. SwiftUI's frame would take the cap.
        let capWidth = triggerTree && frame?.minWidth == nil ? frame?.maxWidthValue.flatMap { $0.isFinite ? $0 : nil } : nil
        let capHeight = triggerTree && frame?.minHeight == nil ? frame?.maxHeightValue.flatMap { $0.isFinite ? $0 : nil } : nil
        if capWidth != nil || capHeight != nil {
            SDUICapFrameLayout(maxWidth: capWidth, maxHeight: capHeight) { sized }
                .frame(
                    minWidth: frame?.minWidth,
                    maxWidth: capWidth == nil ? frame?.maxWidthValue : nil,
                    minHeight: frame?.minHeight,
                    maxHeight: capHeight == nil ? frame?.maxHeightValue : nil,
                    alignment: frame?.alignment?.alignment ?? .center
                )
        } else {
            sized.frame(
                minWidth: frame?.minWidth,
                maxWidth: frame?.maxWidthValue,
                minHeight: frame?.minHeight,
                maxHeight: frame?.maxHeightValue,
                alignment: frame?.alignment?.alignment ?? .center
            )
        }
    }
}

/// Offers its child at most the cap on each capped axis and takes the child's own size there.
@available(iOS 17.0, *)
struct SDUICapFrameLayout: Layout {
    let maxWidth: CGFloat?
    let maxHeight: CGFloat?

    /// The cap applies to what is offered; an unbounded (ideal-size) proposal stays unbounded, so
    /// under `fixedSize` the content keeps its own size and a shape never grows to the cap.
    private func capped(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(
            width: maxWidth.map { cap in proposal.width.map { min($0, cap) } } ?? proposal.width,
            height: maxHeight.map { cap in proposal.height.map { min($0, cap) } } ?? proposal.height
        )
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let size = child.sizeThatFits(capped(proposal))
        return CGSize(width: maxWidth.map { min(size.width, $0) } ?? size.width, height: maxHeight.map { min(size.height, $0) } ?? size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// Keeps a fill image's overflow out of layout: a flexible frame reports a wider child's own width,
/// so a wide picture under `maxWidth: infinity` widened its whole column past the screen.
@available(iOS 17.0, *)
struct SDUIFillImageBound: ViewModifier {
    let active: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if active { SDUIProposalBoundLayout { content } } else { content }
    }
}

/// Takes the child's size, but no more than offered on a bounded axis; the child stays centred at its own size, as a fixed frame centres it.
@available(iOS 17.0, *)
struct SDUIProposalBoundLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let size = child.sizeThatFits(proposal)
        return CGSize(width: proposal.width.map { min($0, size.width) } ?? size.width,
                      height: proposal.height.map { min($0, size.height) } ?? size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: ProposedViewSize(bounds.size))
    }
}

@available(iOS 17.0, *)
struct SDUIClippedModifier: ViewModifier {
    let clipped: Bool?

    @ViewBuilder
    func body(content: Content) -> some View {
        if clipped == true {
            content.clipped()
        } else {
            content
        }
    }
}

@available(iOS 17.0, *)
struct SDUIFixedSizeModifier: ViewModifier {
    let fixedSize: SDUIFixedSize?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let fixedSize {
            content.fixedSize(
                horizontal: fixedSize.horizontal ?? false,
                vertical: fixedSize.vertical ?? false
            )
        } else {
            content
        }
    }
}

/// Composes an element's rounded fill, its corner-radius clip, and its drop
/// shadow as ONE unit so the shadow is cast by the filled rounded SHAPE and is
/// never caught inside the clip.
///
/// WHY: the old chain did `.background(color).cornerRadius(r).shadow(...)`. The
/// deprecated `.cornerRadius()` establishes a clip; applying `.shadow()` after a
/// clip — and then a `.rotationEffect()` on overlapping cards (the claimed
/// screen's tilted ±5° cards) — rasterizes the shadow into a HARD RECTANGULAR
/// cutoff on device. The SwiftUI-correct pattern is to let the filled rounded
/// SHAPE draw the shadow behind the content, OUTSIDE any content clip, so it
/// stays a soft blur.
///
/// Composition, by case:
/// - fill + rounding + shadow (the card): clip CONTENT to the rounded shape,
///   then `.background(shape.fill(color).shadow(...))` — shadow lives behind the
///   content and outside the clip.
/// - fill + rounding, no shadow: identical rounded fill, no shadow introduced.
/// - fill, no rounding: a plain rectangular fill (+ shadow if present).
/// - rounding, no fill: clip the content only (no shadow shape to cast from, so
///   any shadow falls back to the content silhouette).
/// - shadow only: apply the shadow to the content silhouette.
///
/// Replaces the old separate background / cornerRadius / cornerRadii modifiers.
@available(iOS 17.0, *)
struct SDUISurfaceModifier: ViewModifier {
    let backgroundColor: SDUIColor?
    let cornerRadius: CGFloat?
    let cornerRadii: SDUICornerRadii?
    let shadow: SDUIShadow?
    @Environment(\.sduiAppearance) private var appearance
    @Environment(\.sduiColorValues) private var colorValues

    /// The rounded shape used for BOTH the content clip and the fill+shadow, so
    /// the fill silhouette and the clip are always identical. A plain rectangle
    /// when no radius is set.
    private var roundedShape: AnyShape {
        if let cornerRadii {
            return AnyShape(UnevenRoundedRectangle(cornerRadii: cornerRadii.rectCornerRadii, style: .circular))
        }
        return AnyShape(RoundedRectangle(cornerRadius: cornerRadius ?? 0, style: .circular))
    }

    private var isRounded: Bool {
        cornerRadii != nil || (cornerRadius ?? 0) > 0
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        let fill = backgroundColor?.resolved(in: appearance, values: colorValues)
        // Clip the CONTENT ONLY (never the shadow) to the rounded shape.
        let clipped = clip(content)

        if let fill {
            // Filled surface: the fill is drawn as a background SHAPE that carries
            // the shadow, so the shadow renders behind the content and OUTSIDE the
            // content clip — a soft blur that rotates with the card.
            clipped.background(shapedFill(fill))
        } else if let shadow {
            // No fill to cast from — apply the shadow to the content silhouette.
            clipped.modifier(SDUIShadowModifier(shadow: shadow))
        } else {
            clipped
        }
    }

    @ViewBuilder
    private func clip(_ content: Content) -> some View {
        if isRounded {
            content.clipShape(roundedShape)
        } else {
            content
        }
    }

    /// The background fill shape (rounded when a radius is set, a plain rectangle
    /// otherwise) carrying the drop shadow so it renders as a soft, unclipped blur.
    @ViewBuilder
    private func shapedFill(_ fill: Color) -> some View {
        let filled = roundedShape.fill(fill)
        if let shadow {
            let shadowColor = shadow.color.resolved(in: appearance, values: colorValues)
            filled.shadow(
                color: shadowColor.opacity(shadow.opacity ?? 0.1),
                radius: shadow.radius,
                x: shadow.x,
                y: shadow.y
            )
        } else {
            filled
        }
    }
}

@available(iOS 17.0, *)
struct SDUIBorderModifier: ViewModifier {
    let width: CGFloat?
    let color: SDUIColor?
    let cornerRadius: CGFloat?
    @Environment(\.sduiAppearance) private var appearance
    @Environment(\.sduiColorValues) private var colorValues

    @ViewBuilder
    func body(content: Content) -> some View {
        if let width = width, let color = color {
            content.overlay(
                RoundedRectangle(cornerRadius: cornerRadius ?? 0, style: .circular)
                    .strokeBorder(color.resolved(in: appearance, values: colorValues), lineWidth: width)
            )
        } else {
            content
        }
    }
}

@available(iOS 17.0, *)
struct SDUIShadowModifier: ViewModifier {
    let shadow: SDUIShadow?
    @Environment(\.sduiAppearance) private var appearance
    @Environment(\.sduiColorValues) private var colorValues
    func body(content: Content) -> some View {
        let resolvedColor = shadow?.color.resolved(in: appearance, values: colorValues) ?? Color.clear
        return content.shadow(
            color: resolvedColor.opacity(shadow?.opacity ?? 0.1),
            radius: shadow?.radius ?? 0,
            x: shadow?.x ?? 0,
            y: shadow?.y ?? 0
        )
    }
}

/// Inset (inner) shadow. SwiftUI has no native inner shadow, so we overlay the
/// element's rounded shape stroked in the shadow color, blur it, offset it by
/// (x,y), and MASK it to the same shape — so the soft band hugs the INSIDE of
/// the edges (stronger on the side the offset pushes toward) and is clipped to
/// the corner radius. No-op when absent; non-interactive so it never eats taps.
@available(iOS 17.0, *)
struct SDUIInnerShadowModifier: ViewModifier {
    let innerShadow: SDUIInnerShadow?
    let cornerRadius: CGFloat
    @Environment(\.sduiAppearance) private var appearance
    @Environment(\.sduiColorValues) private var colorValues

    @ViewBuilder
    func body(content: Content) -> some View {
        if let s = innerShadow {
            let base = s.color.resolved(in: appearance, values: colorValues)
            // The color already carries any author opacity transform; `opacity`
            // is an optional extra multiplier (parity with SDUIShadow). nil → 1.
            let tint = s.opacity.map { base.opacity(Double($0)) } ?? base
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .circular)
            content.overlay(
                shape
                    // A stroke wide enough to read after blurring; the blur
                    // softens it into a glow band along the inner edge.
                    .stroke(tint, lineWidth: max(s.radius, 1))
                    .blur(radius: s.radius)
                    .offset(x: s.x, y: s.y)
                    .mask(shape) // clip the glow to the element's shape (inside only)
                    .allowsHitTesting(false)
            )
        } else {
            content
        }
    }
}

@available(iOS 17.0, *)
struct SDUIOpacityModifier: ViewModifier {
    let opacity: CGFloat?
    func body(content: Content) -> some View {
        content.opacity(opacity ?? 1.0)
    }
}

@available(iOS 17.0, *)
struct SDUIClipShapeModifier: ViewModifier {
    let clipShape: SDUIClipShape?
    
    @ViewBuilder
    func body(content: Content) -> some View {
        if let clipShape = clipShape {
            switch clipShape {
            case .rectangle(let cornerRadius):
                content.clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            case .circle:
                content.clipShape(Circle())
            case .capsule:
                content.clipShape(Capsule())
            }
        } else {
            content
        }
    }
}

@available(iOS 17.0, *)
struct SDUISafeAreaModifier: ViewModifier {
    let ignoresSafeArea: Bool?

    @ViewBuilder
    func body(content: Content) -> some View {
        if ignoresSafeArea == true {
            content.ignoresSafeArea()
        } else {
            content
        }
    }
}

/// Insets an element by the device safe area on the configured edges via
/// `.safeAreaPadding(...)`. Paired with the fullScreenCover root-bleed: the root
/// bleeds (full-bleed background), and the content element opts back in here.
@available(iOS 17.0, *)
struct SDUISafeAreaPaddingModifier: ViewModifier {
    let config: SDUISafeAreaPadding?
    @Environment(\.sduiSafeAreaOverride) private var override

    @ViewBuilder
    func body(content: Content) -> some View {
        if let config = config, !config.edges.isEmpty {
            // A landscape column gives its own safe area, in scaled points. One structure, so a rotation keeps the tree.
            content
                .safeAreaPadding(override == nil ? config.edges : [])
                .padding(override.map { Self.insets($0, on: config.edges) } ?? EdgeInsets())
        } else {
            content
        }
    }

    static func insets(_ insets: EdgeInsets, on edges: Edge.Set) -> EdgeInsets {
        EdgeInsets(
            top: edges.contains(.top) ? insets.top : 0,
            leading: edges.contains(.leading) ? insets.leading : 0,
            bottom: edges.contains(.bottom) ? insets.bottom : 0,
            trailing: edges.contains(.trailing) ? insets.trailing : 0
        )
    }
}

/// Controls how the SDUI content root relates to the device safe area, applied
/// once at the presentation root (`OfferSheetView.sduiContent`).
///
/// The reliable model — don't depend on a child's `ignoresSafeArea` backing out
/// of a safe-area-respecting parent (it only extends as far as the parent's own
/// ignored region, so it bleeds horizontally but leaves the top/bottom safe
/// areas black):
///
/// - **fullScreenCover**: the root BLEEDS (`.ignoresSafeArea()`), so a full-bleed
///   background (the gradient) fills the entire screen including all four safe
///   areas. The CONTENT then opts back in with the per-element `safeAreaPadding`
///   style so text / cards / buttons clear the Dynamic Island & home indicator.
/// - **sheet**: NO root ignore — sheets already respect the safe area; leaving
///   natural behavior avoids regressing control.json and other sheet variants.
///
/// `respectsSafeArea: false` forces the bleed in BOTH presentations (variant
/// manages its own insets / opts out of content insetting entirely).
@available(iOS 17.0, *)
struct SDUIRootSafeAreaModifier: ViewModifier {
    /// Whether content should inset for the safe area (config `respectsSafeArea`,
    /// default true). When false the root always bleeds regardless of style.
    let respectsSafeArea: Bool
    /// The variant's presentation style — decides whether the root bleeds.
    let presentationStyle: SDUIPresentationStyle

    @ViewBuilder
    func body(content: Content) -> some View {
        if !respectsSafeArea {
            // Opt-out: whole tree bleeds; the variant owns its insets.
            content.ignoresSafeArea()
        } else {
            switch presentationStyle {
            case .fullScreenCover:
                // Root bleeds so full-bleed backgrounds fill all four safe
                // areas; content insets itself via `style.safeAreaPadding`.
                content.ignoresSafeArea()
            case .sheet:
                // Sheets respect the safe area natively — leave as-is.
                content
            }
        }
    }
}

@available(iOS 17.0, *)
struct SDUILayoutPriorityModifier: ViewModifier {
    let priority: Double?
    func body(content: Content) -> some View {
        content.layoutPriority(priority ?? 0)
    }
}

@available(iOS 17.0, *)
struct SDUIContainerRelativeFrameModifier: ViewModifier {
    let config: SDUIContainerRelativeFrame?
    
    @ViewBuilder
    func body(content: Content) -> some View {
        if let config = config {
            switch config.axis ?? .horizontal {
            case .horizontal:
                content.containerRelativeFrame(.horizontal)
            case .vertical:
                content.containerRelativeFrame(.vertical)
            }
        } else {
            content
        }
    }
}

// MARK: - Generic Transform Modifiers

/// Fractional sizing relative to the nearest container, via
/// `containerRelativeFrame`. `relativeWidth: 0.7` makes the element 70% of the
/// container's width. No-op when neither fraction is set.
@available(iOS 17.0, *)
struct SDUIRelativeFrameModifier: ViewModifier {
    let width: CGFloat?
    let height: CGFloat?

    @ViewBuilder
    func body(content: Content) -> some View {
        switch (width, height) {
        case let (w?, h?):
            content
                .containerRelativeFrame(.horizontal) { length, _ in length * w }
                .containerRelativeFrame(.vertical) { length, _ in length * h }
        case let (w?, nil):
            content.containerRelativeFrame(.horizontal) { length, _ in length * w }
        case let (nil, h?):
            content.containerRelativeFrame(.vertical) { length, _ in length * h }
        case (nil, nil):
            content
        }
    }
}

@available(iOS 17.0, *)
struct SDUIScaleModifier: ViewModifier {
    let scale: CGFloat?
    @ViewBuilder
    func body(content: Content) -> some View {
        if let scale = scale {
            content.scaleEffect(scale)
        } else {
            content
        }
    }
}

@available(iOS 17.0, *)
struct SDUIRotationModifier: ViewModifier {
    let degrees: CGFloat?
    @ViewBuilder
    func body(content: Content) -> some View {
        if let degrees = degrees {
            content.rotationEffect(.degrees(degrees))
        } else {
            content
        }
    }
}

@available(iOS 17.0, *)
struct SDUIOffsetModifier: ViewModifier {
    let offset: SDUIOffset?
    @ViewBuilder
    func body(content: Content) -> some View {
        if let offset = offset {
            content.offset(x: offset.x ?? 0, y: offset.y ?? 0)
        } else {
            content
        }
    }
}

/// Gradient stroke around the element. Resolves each stop through the active
/// appearance + color values (so binding/transform stops work).
@available(iOS 17.0, *)
struct SDUIGradientBorderModifier: ViewModifier {
    let border: SDUIGradientBorder?
    let fallbackCornerRadius: CGFloat?
    @Environment(\.sduiAppearance) private var appearance
    @Environment(\.sduiColorValues) private var colorValues

    @ViewBuilder
    func body(content: Content) -> some View {
        if let border = border, !border.colors.isEmpty {
            let colors = border.colors.map { $0.resolved(in: appearance, values: colorValues) }
            let direction = border.direction ?? .leadingToTrailing
            content.overlay(
                RoundedRectangle(cornerRadius: border.cornerRadius ?? fallbackCornerRadius ?? 0, style: .circular)
                    .strokeBorder(
                        LinearGradient(
                            colors: colors,
                            startPoint: direction.startPoint,
                            endPoint: direction.endPoint
                        ),
                        lineWidth: border.width ?? 1
                    )
            )
        } else {
            content
        }
    }
}

/// Carousel cards derive a continuous phase from their frame in the horizontal
/// scroll-view coordinate space. Other scroll-transition elements keep
/// SwiftUI's native viewport-driven interactive phase.
@available(iOS 17.0, *)
struct SDUIScrollTransitionModifier: ViewModifier {
    let transition: SDUIScrollTransition?

    @Environment(\.sduiCarouselViewportWidth) private var carouselViewportWidth

    @ViewBuilder
    func body(content: Content) -> some View {
        if let transition, let carouselViewportWidth {
            content.visualEffect { view, geometryProxy in
                view
                    .scaleEffect(Self.scale(
                        transition: transition,
                        frame: geometryProxy.frame(in: .scrollView(axis: .horizontal)),
                        viewportWidth: carouselViewportWidth
                    ))
                    .opacity(Self.opacity(
                        transition: transition,
                        frame: geometryProxy.frame(in: .scrollView(axis: .horizontal)),
                        viewportWidth: carouselViewportWidth
                    ))
                    .rotationEffect(.degrees(Self.rotation(
                        transition: transition,
                        frame: geometryProxy.frame(in: .scrollView(axis: .horizontal)),
                        viewportWidth: carouselViewportWidth
                    )))
                    .offset(y: Self.yOffset(
                        transition: transition,
                        frame: geometryProxy.frame(in: .scrollView(axis: .horizontal)),
                        viewportWidth: carouselViewportWidth
                    ))
            }
        } else if let transition {
            // Single trailing expression (no intermediate `let`s / explicit
            // `return`): a multi-statement closure that returns the opaque
            // `some VisualEffect` fails return-type inference on stricter
            // toolchains ("add explicit type to disambiguate"), which can't be
            // annotated for an opaque type. `mag` = 0 centered → 1 at extreme.
            content.scrollTransition(.interactive) { view, phase in
                view
                    .scaleEffect(1 - (1 - Double(transition.scale ?? 1)) * min(1.0, abs(phase.value)))
                    .opacity(1 - (1 - Double(transition.opacity ?? 1)) * min(1.0, abs(phase.value)))
                    .rotationEffect(.degrees(Double(transition.rotation ?? 0) * phase.value))
                    .offset(y: Double(transition.yOffset ?? 0) * min(1.0, abs(phase.value)))
            }
        } else {
            content
        }
    }

    private nonisolated static func phase(frame: CGRect, viewportWidth: CGFloat) -> Double {
        guard frame.width > 0 else { return 0 }
        let position = Double(frame.midX - viewportWidth / 2) / Double(frame.width)
        return min(1, max(-1, position))
    }

    private nonisolated static func magnitude(frame: CGRect, viewportWidth: CGFloat) -> Double {
        abs(phase(frame: frame, viewportWidth: viewportWidth))
    }

    private nonisolated static func scale(
        transition: SDUIScrollTransition,
        frame: CGRect,
        viewportWidth: CGFloat
    ) -> Double {
        1 - (1 - Double(transition.scale ?? 1)) * magnitude(frame: frame, viewportWidth: viewportWidth)
    }

    private nonisolated static func opacity(
        transition: SDUIScrollTransition,
        frame: CGRect,
        viewportWidth: CGFloat
    ) -> Double {
        1 - (1 - Double(transition.opacity ?? 1)) * magnitude(frame: frame, viewportWidth: viewportWidth)
    }

    private nonisolated static func rotation(
        transition: SDUIScrollTransition,
        frame: CGRect,
        viewportWidth: CGFloat
    ) -> Double {
        Double(transition.rotation ?? 0) * phase(frame: frame, viewportWidth: viewportWidth)
    }

    private nonisolated static func yOffset(
        transition: SDUIScrollTransition,
        frame: CGRect,
        viewportWidth: CGFloat
    ) -> Double {
        Double(transition.yOffset ?? 0) * magnitude(frame: frame, viewportWidth: viewportWidth)
    }
}

/// Opacity crossfade tied to which carousel card is centered. Drives opacity
/// from `centeredOpacity` on the focused card to `offCenterOpacity` on every
/// other card. Layer a colored face with this over a white face to reveal the
/// brand fill (and a checkmark badge) only on the centered card.
///
/// WHY NOT SCROLL GEOMETRY: every geometry/`.scrollTransition` approach failed
/// in the real app (a live `fullScreenCover` with a finger-driven scroll):
///   1. a NESTED `.scrollTransition` on this layer never receives a continuous
///      `phase.value` (SwiftUI collapses it to discrete states) → the fill
///      snaps 0↔1;
///   2. `visualEffect` + the implicit `.scrollView` space returns nil bounds
///      inside the scaled/nested card → everything reads centered → always
///      filled;
///   3. `visualEffect` + a NAMED coordinate space on the ScrollView works in the
///      headless snapshot harness but STILL resolves every card as centered in
///      the running app.
/// So we DON'T read scroll geometry at all. Instead `renderForEach` publishes
/// each card's distance from the centered index (`abs(index - currentIndex)`,
/// the same signal that drives the working per-card `.zIndex`) into the
/// environment; this layer — a descendant of the card — reads it. That value is
/// plain state that always resolves correctly in the real app. The trade-off is
/// a snap-at-center-change rather than finger-tracking, so we `.animation(...)`
/// the opacity on `distance` changes for a smooth crossfade as the centered card
/// changes. Reliable beats continuous-but-broken.
///
/// Default distance `0` (no carousel / static context) → `centeredOpacity`, so
/// non-scroll renders show the layer at full opacity as before.
@available(iOS 17.0, *)
struct SDUIScrollFadeModifier: ViewModifier {
    let fade: SDUIScrollFade?

    /// Distance of the enclosing card from the centered card, published by
    /// `renderForEach`. `0` on the focused card, `>= 1` on the rest.
    @Environment(\.sduiScrollFadeDistance) private var distance

    @ViewBuilder
    func body(content: Content) -> some View {
        if let f = fade {
            let op = Self.scrollFadeOpacity(
                distance: distance,
                centeredOpacity: Double(f.centeredOpacity ?? 1),
                offCenterOpacity: Double(f.offCenterOpacity ?? 0)
            )
            content
                .opacity(op)
                // Crossfade when the centered card changes (distance flips
                // between 0 and >=1) instead of snapping.
                .animation(.easeInOut(duration: 0.25), value: distance)
        } else {
            content
        }
    }

    /// Pure distance→opacity mapping (extracted for deterministic testing).
    ///
    /// - centered card (`distance == 0`) → `centeredOpacity`
    /// - any other card (`distance >= 1`) → `offCenterOpacity`
    ///
    /// `distance` is clamped into `[0, 1]` so the interpolation saturates at one
    /// card away — every non-centered card resolves to exactly `offCenterOpacity`
    /// regardless of how far it is. Monotonic and continuous in `distance`.
    nonisolated static func scrollFadeOpacity(
        distance: Double,
        centeredOpacity: Double,
        offCenterOpacity: Double
    ) -> Double {
        let mag = min(1, max(0, abs(distance)))
        return centeredOpacity + (offCenterOpacity - centeredOpacity) * mag
    }
}

// MARK: - ScrollView Extensions

@available(iOS 17.0, *)
extension View {
    @ViewBuilder
    func applyScrollTargetBehavior(_ behavior: SDUIScrollTargetBehavior?) -> some View {
        if let behavior = behavior {
            switch behavior {
            case .viewAligned:
                self.scrollTargetBehavior(.viewAligned(limitBehavior: .always))
            case .paging:
                self.scrollTargetBehavior(.paging)
            }
        } else {
            self
        }
    }
    
    /// Content margins for a scroll view. `centersItems` (see
    /// `SDUIElementRenderer.centersSnappedItems`) swaps the fixed horizontal
    /// margin for one derived from the viewport and card widths.
    @ViewBuilder
    func applyScrollContentMargins(_ margins: SDUIPadding?, axis: Axis.Set, centersItems: Bool, scrollTarget: @escaping () -> Int?) -> some View {
        if centersItems {
            self.modifier(SDUICenteredScrollMarginsModifier(
                fallbackMargin: margins?.edgeInsets.leading ?? 0,
                alignment: .center,
                scrollTarget: scrollTarget
            ))
        } else {
            self.applyContentMargins(margins, axis: axis)
        }
    }

    @ViewBuilder
    func applyContentMargins(_ margins: SDUIPadding?, axis: Axis.Set) -> some View {
        if let margins = margins {
            if axis == .horizontal {
                self.contentMargins(.horizontal, margins.edgeInsets.leading, for: .scrollContent)
            } else {
                self.contentMargins(.vertical, margins.edgeInsets.top, for: .scrollContent)
            }
        } else {
            self
        }
    }

    @ViewBuilder
    func applyContentMargin(_ margin: CGFloat?, axis: Axis.Set) -> some View {
        if let margin = margin {
            if axis == .horizontal {
                self.contentMargins(.horizontal, margin, for: .scrollContent)
            } else {
                self.contentMargins(.vertical, margin, for: .scrollContent)
            }
        } else {
            self
        }
    }
}

// MARK: - Centered Carousel Margins

/// Laid-out width of the first offer card in a carousel, published by
/// `renderForEach` so the enclosing scroll view can center snapped cards.
struct SDUICarouselItemWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

/// Content margins for a `scrollAlignment: center` scroll view: the horizontal
/// margin is derived at layout time as `(viewport − card) / 2` from the measured
/// scroll-view width and the first offer card's width, and re-derived when the
/// viewport changes width (rotation, split view). The template's margin is the
/// fallback until both are known.
@available(iOS 17.0, *)
struct SDUICenteredScrollMarginsModifier: ViewModifier {
    /// The template's horizontal margin — the pre-`scrollAlignment` behavior.
    let fallbackMargin: CGFloat
    /// The alignment this modifier was selected for, which supplies the anchor.
    let alignment: SDUIScrollAlignment
    /// The card the carousel is bound to (`context.focusedIndex`); re-aligned
    /// after every margin change so an inset shift never leaves a neighbour
    /// snapped in the middle while the selection stays put.
    let scrollTarget: () -> Int?

    @State private var viewportWidth: CGFloat = 0
    @State private var measuredItemWidth: CGFloat = 0
    /// The viewport width the card was measured under. One measurement per
    /// viewport width: a card whose width depends on the margin (a relative
    /// width) would otherwise re-measure after every margin change and ratchet.
    @State private var measuredAtViewportWidth: CGFloat = -1

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .contentMargins(.horizontal, resolvedMargin, for: .scrollContent)
                .background(
                    GeometryReader { geometry in
                        Color.clear
                            .onAppear { viewportWidth = geometry.size.width }
                            .onChange(of: geometry.size.width) { _, newWidth in viewportWidth = newWidth }
                    }
                )
                .onPreferenceChange(SDUICarouselItemWidthKey.self) { [$measuredItemWidth, $measuredAtViewportWidth, $viewportWidth] width in
                    guard width > 0, $measuredAtViewportWidth.wrappedValue != $viewportWidth.wrappedValue else { return }
                    $measuredItemWidth.wrappedValue = width
                    $measuredAtViewportWidth.wrappedValue = $viewportWidth.wrappedValue
                }
                .onChange(of: resolvedMargin) { _, _ in
                    guard let target = scrollTarget() else { return }
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { proxy.scrollTo(target, anchor: alignment.unitPoint) }
                }
        }
    }

    private var resolvedMargin: CGFloat {
        SDUIScrollLayout.horizontalMargin(
            viewportWidth: viewportWidth,
            itemWidth: measuredItemWidth,
            fallback: fallbackMargin
        )
    }
}
