import SwiftUI
import ShepherdUI
import ShepherdProtocol
import ShepherdRemote

/// The bar over a thread whose Mac stopped answering (FleetRemote's `offline`): what happened, that work there keeps running, and
/// Retry. It stays above the thread, so a reader at the tail sees it. The thread under it is the last known one.
public struct HostAwayBar: View {
    let banner: FleetOfflineBanner
    /// A try is under way: the words say so and Retry waits, in the same place.
    let connecting: Bool
    let retry: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(banner: FleetOfflineBanner, connecting: Bool = false, retry: @escaping () -> Void) {
        self.banner = banner
        self.connecting = connecting
        self.retry = retry
    }

    #if os(iOS)
    private static let side: CGFloat = SH.Space.xl
    private static let buttonHeight: CGFloat = 32
    #else
    private static let side: CGFloat = SH.Space.xxl
    private static let buttonHeight: CGFloat = 26
    #endif

    public var body: some View {
        let sh = Color.sh
        // At the accessibility sizes the words take the whole width, with Retry under them.
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: SH.Space.m))
            : AnyLayout(HStackLayout(spacing: SH.Space.l))
        // The age moves on by itself.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            layout {
                HStack(spacing: SH.Space.l) {
                    Image(systemName: "wifi.slash")
                        .font(.sh(.ui, weight: .medium))
                        .accessibilityHidden(true)
                    Text(connecting ? banner.reconnecting : banner.message(now: context.date)).font(.sh(.ui, weight: .regular))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button(action: retry) {
                    Text("Retry")
                        .font(.sh(.caption, weight: .medium))
                        .padding(.horizontal, SH.Space.l)
                        .frame(height: Self.buttonHeight)
                        .shBorder(sh.lantern, radius: SH.Radius.s)
                        .shTouchTarget(height: Self.buttonHeight)
                }
                .buttonStyle(.plain)
                .disabled(connecting)
                .shEnabledOpacity(!connecting)
            }
            .foregroundStyle(sh.lanternText)
            .padding(.vertical, SH.Space.m)
            .padding(.horizontal, Self.side)
            .frame(maxWidth: .infinity)
            .background(sh.lanternTint)
            .background(sh.bgWindow)
            .overlay(alignment: .bottom) { SHHairline() }
            .accessibilityElement(children: .contain)
        }
    }
}
