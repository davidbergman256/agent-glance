import AgentGlanceCore
import SwiftUI

/// One dot per session. The empty pill indicates whether a source is connected.
struct CompactPill: View {
    let sessions: [Session]
    var connected = true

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
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 28)
    }
}
