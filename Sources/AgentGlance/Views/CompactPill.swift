import AgentGlanceCore
import SwiftUI

/// The resting view: one dot per session, a hairline divider, and the mic. With no source
/// connected it says so (the open list offers "Connect…").
struct CompactPill: View {
    let sessions: [Session]
    var connected = true
    let onMic: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if sessions.isEmpty {
                StatusDot(state: nil)
                if !connected {
                    Text("Not connected").font(Theme.status).foregroundStyle(Theme.text2)
                }
            }
            ForEach(sessions) { session in
                StatusDot(state: session.state, halted: session.isHalted)
            }
            Rectangle()
                .fill(.separator)
                .frame(width: 0.5, height: 14)
                .padding(.horizontal, 2)
            MicButton(action: onMic)
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
    }
}
