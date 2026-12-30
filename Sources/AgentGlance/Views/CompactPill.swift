import AgentGlanceCore
import SwiftUI

/// One icon per session. The empty pill indicates whether a source is connected.
struct CompactPill: View {
    let sessions: [Session]
    var connected = true

    var body: some View {
        HStack(spacing: 6) {
            if sessions.isEmpty {
                EmptyDot()
                if !connected {
                    Text("Not connected").font(Theme.status).foregroundStyle(Theme.text2)
                }
            }
            ForEach(sessions) { session in
                SessionIcon(source: session.key.source, state: session.state, halted: session.isHalted)
            }
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 28)
    }
}
