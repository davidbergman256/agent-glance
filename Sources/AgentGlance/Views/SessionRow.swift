import AgentGlanceCore
import SwiftUI

/// One session: its app's logo in the color of its state, title (with a small cloud when it runs
/// there) and live status. Red and yellow rows get a tint.
/// Clicking the row opens the session and keeps the row; hovering the logo turns it into a
/// close button, the only way to remove a row by hand.
struct SessionRow: View {
    let session: Session
    var statusWidth = PanelMetrics.statusMaxWidth
    let onFocus: () -> Void
    var onClose: () -> Void = {}
    /// The pointer entered or left the status text (opens the row's preview).
    var onStatusHover: (Bool) -> Void = { _ in }
    /// For a row halted by a usage limit: when that limit resets, for a countdown.
    var limitResetsAt: Date?
    @State private var hovering = false

    var body: some View {
        HStack(spacing: Theme.iconGap) {
            CloseableIcon(session: session, onClose: onClose)
            HStack(spacing: 5) {
                Text(session.title)
                    .font(Theme.title)
                    .foregroundStyle(session.isHalted || session.state == .ended ? Theme.text2 : Color.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if session.key.source.isCloud {
                    Image(systemName: "cloud")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Theme.text3)
                        .help("Runs in the cloud")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(session.title), \(session.key.source.isCodex ? "Codex" : "Claude Code")\(session.key.source.isCloud ? ", cloud" : "")")
            HStack(spacing: 4) {
                statusText
                    .font(Theme.status)
                    .foregroundStyle(session.state.needsUser ? Color.primary : Theme.text2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if session.state == .ended {
                    Button(action: onFocus) {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.text2)
                            .frame(width: 22, height: 22)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("Reopen session")
                    .accessibilityLabel("Reopen session")
                }
            }
            .frame(width: statusWidth, alignment: .trailing)
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
            .onHover(perform: onStatusHover)
        }
        .padding(.leading, Theme.rowLeading)
        .padding(.trailing, Theme.rowTrailing)
        .frame(height: Theme.rowHeight)
        .background {
            RoundedRectangle(cornerRadius: Theme.rowCornerRadius, style: .continuous)
                .fill(Theme.tint(session.state) ?? (hovering ? Color.primary.opacity(0.06) : .clear))
        }
        .contentShape(.rect(cornerRadius: Theme.rowCornerRadius, style: .continuous))
        .onHover { hovering = $0 }
        .onTapGesture(perform: onFocus)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

extension SessionRow {
    /// The status, with a live countdown on a row stopped by a used-up limit.
    @ViewBuilder var statusText: some View {
        if session.isHalted, session.halt == .usageLimit, let reset = limitResetsAt {
            TimelineView(.periodic(from: .now, by: 15)) { context in
                Text(reset > context.date
                     ? "Limit · " + UsageLimits.countdownText(to: reset, now: context.date)
                     : "Usage is back")
            }
        } else {
            Text(session.status)
        }
    }
}

/// The row's logo; under the pointer it becomes an × that closes the row.
struct CloseableIcon: View {
    let session: Session
    let onClose: () -> Void
    @State private var hovering = false
    @Environment(\.isMeasuringCopy) private var measuring

    var body: some View {
        ZStack {
            if hovering && !measuring {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.text2)
                    .transition(.opacity)
            } else {
                SessionIcon(source: session.key.source, state: session.state, halted: session.isHalted)
            }
        }
        .frame(width: Theme.iconSize, height: Theme.rowHeight)
        .contentShape(.rect)
        .onHover { inside in withAnimation(.easeOut(duration: 0.12)) { hovering = inside } }
        .onTapGesture(perform: onClose)
        .accessibilityElement()
        .accessibilityLabel("Close row")
        .accessibilityAddTraits(.isButton)
        .help("Remove from list")
    }
}
