import SwiftUI
import ShepherdRemote
import ShepherdUI

/// "Check for updates" card on the Fleet page (FleetUpdatesStates, FleetUpdatesPhone, FleetUpdatesPad,
/// FleetUpdatesDuoClosed, FleetUpdatesDuoOpen): default, checking (shimmer, no spinner), up to date,
/// update available (lantern + primary Update pill), and failed (failedTint + Try again).
struct FleetUpdatesCard: View, Equatable {
    let check: ClientFleet.UpdateCheck
    let wide: Bool
    let now: Date
    let onCheck: () -> Void
    let onUpdate: () -> Void

    nonisolated static func == (a: FleetUpdatesCard, b: FleetUpdatesCard) -> Bool {
        a.check == b.check && a.wide == b.wide && Self.checkedAgo(a.check.checkedAt, now: a.now) == Self.checkedAgo(b.check.checkedAt, now: b.now)
    }

    var body: some View {
        let sh = Color.sh
        HStack(alignment: .center, spacing: SH.Space.l) {
            leading
                .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .padding(.vertical, SH.Space.l)
        .padding(.horizontal, MobileLayout.settingsRowInset)
        .frame(maxWidth: .infinity, minHeight: SH.Height.touch, alignment: .leading)
        .shCard(radius: MobileLayout.settingsCardRadius, fill: surfaceFill)
        .accessibilityElement(children: .contain)
    }

    private var surfaceFill: Color {
        let sh = Color.sh
        return switch check.phase {
        case .available: sh.lanternTint
        case .failed: sh.failedTint
        case .idle, .checking, .upToDate: sh.bgRaised
        }
    }

    @ViewBuilder
    private var leading: some View {
        let sh = Color.sh
        if wide {
            HStack(spacing: SH.Space.m) {
                if let dot = dotColor { FleetDot(color: dot) }
                titleView
                if let subtitle = subtitleText {
                    Text("·")
                        .font(.shSans(MobileLayout.settingsCaptionSize))
                        .foregroundStyle(sh.textTertiary)
                        .accessibilityHidden(true)
                    Text(subtitle)
                        .font(.shSans(MobileLayout.settingsCaptionSize))
                        .foregroundStyle(subtitleColor)
                        .lineLimit(1)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: SH.Space.xxs) {
                HStack(alignment: .firstTextBaseline, spacing: SH.Space.m) {
                    if let dot = dotColor { FleetDot(color: dot) }
                    titleView
                }
                if let subtitle = subtitleText {
                    Text(subtitle)
                        .font(.shSans(MobileLayout.settingsCaptionSize))
                        .foregroundStyle(subtitleColor)
                        .lineLimit(2)
                }
            }
        }
    }

    @ViewBuilder
    private var titleView: some View {
        let sh = Color.sh
        switch check.phase {
        case .idle:
            Text("Updates")
                .font(.sh(.ui, weight: .semibold))
                .foregroundStyle(sh.textPrimary)
        case .checking:
            SHBusyLabel("Checking for updates…", font: .sh(.ui, weight: .medium))
        case .upToDate:
            Text("Up to date")
                .font(.sh(.ui, weight: .semibold))
                .foregroundStyle(sh.textPrimary)
        case .available:
            Text("Update available")
                .font(.sh(.ui, weight: .semibold))
                .foregroundStyle(sh.lanternText)
        case .failed:
            Text("Couldn’t check for updates")
                .font(.sh(.ui, weight: .semibold))
                .foregroundStyle(sh.failed)
        }
    }

    @ViewBuilder
    private var trailing: some View {
        let sh = Color.sh
        switch check.phase {
        case .idle:
            Button("Check for updates", action: onCheck)
                .buttonStyle(.shTouchPill)
        case .checking:
            Text("Working")
                .font(.shSans(MobileLayout.settingsCaptionSize))
                .foregroundStyle(sh.textTertiary)
        case .upToDate:
            Button("Check again", action: onCheck)
                .buttonStyle(.shTouchPill)
        case .available:
            if check.installing {
                SHBusyLabel("Starting…", font: .shSans(MobileLayout.settingsCaptionSize))
            } else {
                Button("Update", action: onUpdate)
                    .buttonStyle(.shTouchPill(.primary))
            }
        case .failed:
            Button("Try again", action: onCheck)
                .buttonStyle(.shTouchPill)
        }
    }

    private var dotColor: Color? {
        let sh = Color.sh
        return switch check.phase {
        case .idle: nil
        case .checking: sh.running
        case .upToDate: sh.done
        case .available: sh.lantern
        case .failed: sh.failed
        }
    }

    private var subtitleColor: Color {
        let sh = Color.sh
        return switch check.phase {
        case .idle, .checking: sh.textTertiary
        case .upToDate, .available, .failed: sh.textSecondary
        }
    }

    private var subtitleText: String? {
        switch check.phase {
        case .idle:
            return Self.checkedAgo(check.checkedAt, now: now)
        case .checking(let count):
            return count == 1 ? "Asking 1 Mac" : "Asking \(count) Macs"
        case .upToDate(let version, let count):
            let subject = count == 1 ? "1 Mac" : "All \(count) Macs"
            if let version, !version.isEmpty { return "\(subject) on \(version)" }
            return "\(subject) up to date"
        case .available(let version, _, let macName, _, let count):
            let target = count > 1 ? "\(count) Macs" : macName
            return version.isEmpty ? "Ready for \(target)" : "\(version) ready for \(target)"
        case .failed(let reason):
            return reason
        }
    }

    nonisolated static func checkedAgo(_ date: Date?, now: Date) -> String? {
        guard let date else { return nil }
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "Checked just now" }
        let minutes = seconds / 60
        if minutes < 60 { return "Checked \(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "Checked \(hours)h ago" }
        return "Checked \(hours / 24)d ago"
    }
}
