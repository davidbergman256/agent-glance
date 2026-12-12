import AgentGlanceCore
import SwiftUI

/// One session: state dot, title, live status line, mic. Red and yellow rows get a tint.
/// Clicking the row opens the session and keeps the row; hovering the dot turns it into a
/// close button, the only way to remove a row by hand.
struct SessionRow: View {
    let session: Session
    var recording = false
    var statusWidth = PanelMetrics.statusMaxWidth
    let onFocus: () -> Void
    let onMic: () -> Void
    var onClose: () -> Void = {}
    /// The pointer entered or left the status text (opens the row's preview).
    var onStatusHover: (Bool) -> Void = { _ in }
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            CloseableDot(state: session.state, onClose: onClose)
            Text(session.title)
                .font(Theme.title)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            Text(session.status)
                .font(Theme.status)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: statusWidth, alignment: .leading)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
                .onHover(perform: onStatusHover)
            MicButton(recording: recording, action: onMic)
        }
        .padding(.leading, 7.5)
        .padding(.trailing, 6)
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

/// The row's state dot; under the pointer it becomes an × that closes the row.
struct CloseableDot: View {
    let state: SessionState
    let onClose: () -> Void
    @State private var hovering = false
    @Environment(\.isMeasuringCopy) private var measuring

    var body: some View {
        ZStack {
            if hovering && !measuring {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            } else {
                StatusDot(state: state)
            }
        }
        .frame(width: 14, height: Theme.rowHeight)
        .contentShape(.rect)
        .onHover { inside in withAnimation(.easeOut(duration: 0.12)) { hovering = inside } }
        .onTapGesture(perform: onClose)
        .accessibilityElement()
        .accessibilityLabel("Close row")
        .accessibilityAddTraits(.isButton)
        .help("Remove from list")
    }
}
