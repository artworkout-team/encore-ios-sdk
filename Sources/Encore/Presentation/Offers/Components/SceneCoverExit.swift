// The SDK's own way out of a full-screen sheet whose screen may have no close of its own: a 3D scene (a store, a
// sealed pack), or a held screen whose claim can't run. A cover can't be swiped away, so the user could be stuck.

import SwiftUI

@available(iOS 17.0, *)
struct SceneCoverExit: View {
    /// Shown only on a full-screen sheet with a scene mounted, or a held screen whose claim can't run, and no served
    /// close on screen: a sheet swipes away, and a screen that draws its own close keeps it alone.
    static func isShown(isFullScreen: Bool, mountedScenes: Int, servedCloses: Int = 0, heldWithoutClaim: Bool = false) -> Bool {
        isFullScreen && (mountedScenes > 0 || heldWithoutClaim) && servedCloses == 0
    }

    static let size: CGFloat = 44
    /// The presentation's strings snapshot, so the label stays in the language the sheet was served in.
    let strings: SDKStrings
    let close: () -> Void
    @ScaledMetric(relativeTo: .footnote) private var glyphCircle: CGFloat = 30

    var body: some View {
        Button(action: close) {
            Image(systemName: "xmark")
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: glyphCircle, height: glyphCircle)
                .background(Circle().fill(.black.opacity(0.45)))
                .frame(minWidth: Self.size, minHeight: Self.size)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .accessibilityLabel(strings[.presentedClose])
        .accessibilityIdentifier("encore.scene.cover.close")
        .padding(.leading, 16)
        .padding(.top, 6)
    }
}
