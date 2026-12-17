import AgentGlanceCore
import SwiftUI

/// The whole floating surface. In compact view it rests as the pill and peeks open on hover.
/// Clicking an empty spot in the open list toggles compact view (remembered, same as the menu
/// item): off keeps the list open, on folds it back right away.
struct PanelView: View {
    let model: AppModel
    var onFocus: (Session) -> Void = { _ in }
    var onClose: (Session) -> Void = { _ in }
    var onMic: (Session?) -> Void = { _ in }
    var onSize: (CGSize) -> Void = { _ in }
    var onToggleCompact: () -> Void = {}
    /// "Connect…" in the empty list: the first-run question again.
    var onConnect: () -> Void = {}

    @State private var hovering = false
    /// After folding the list by click, ignore hover until the pointer leaves once.
    @State private var hoverSuppressed = false
    /// Width when the current edge drag began; non-nil while resizing (keeps the list open).
    @State private var dragStartWidth: CGFloat?
    @State private var hoverTask: Task<Void, Never>?
    @State private var listSize: CGSize = .zero
    @State private var pillSize = CGSize(width: 120, height: 34)
    static let motion = Animation.smooth(duration: 0.3)

    private var expanded: Bool {
        !model.compactView || (hovering && !hoverSuppressed) || model.dictatingKey != nil || dragStartWidth != nil
            || (model.noticeRevealed && model.notice != nil)
    }

    var body: some View {
        // One slab of glass, sized to whichever of the pill and the list is showing. Folding
        // and unfolding resize that one slab; the contents cross-fade inside it.
        let surface = expanded ? listSize : pillSize
        ZStack(alignment: .topLeading) {
            // Invisible copies that measure both states: the list's size also sizes the
            // window, so expanding never resizes it.
            list.hidden()
                .environment(\.isMeasuringCopy, true)
                .transaction { $0.animation = nil }
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                    // A preview opening, or a row coming or going: the slab follows the rows
                    // with the same animation. Dragging the width follows the pointer exactly.
                    let animate = listSize != .zero && dragStartWidth == nil
                    withAnimation(animate ? SessionItem.motion : nil) { listSize = size }
                    // Room around the glass for its shadow.
                    onSize(CGSize(width: size.width + 2 * Theme.shadowMargin, height: size.height + 2 * Theme.shadowMargin))
                }
            pill.hidden()
                .environment(\.isMeasuringCopy, true)
                .transaction { $0.animation = nil }
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { pillSize = $0 }
            GlassSlab(cornerRadius: Theme.listCornerRadius)
                .frame(width: surface.width, height: surface.height)
            // A real container (not a Group), so the outgoing and incoming contents are both
            // clipped to the slab while it changes size.
            ZStack(alignment: .topLeading) {
                if expanded {
                    list
                        .animation(SessionItem.motion, value: openLine)
                        .overlay(alignment: .trailing) { resizeHandle }
                        .transition(.opacity)
                } else {
                    pill
                        .contentShape(.capsule)
                        .transition(.opacity)
                        .onTapGesture(perform: toggleCompact)
                }
            }
            .fixedSize()
            .frame(width: surface.width, height: surface.height, alignment: .topLeading)
            .clipShape(.rect(cornerRadius: Theme.listCornerRadius))
            .onHover(perform: hoverChanged)
            .zIndex(1)
        }
        .animation(Self.motion, value: expanded)
        .padding(Theme.shadowMargin)
        .fixedSize()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var pill: some View {
        CompactPill(sessions: model.store.sessions, connected: emptyState != .notConnected) {
            onMic(model.store.mostRecentAttention)
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.store.sessions.isEmpty {
                EmptyListView(state: emptyState, onConnect: onConnect)
            }
            ForEach(sections, id: \.source) { section in
                if model.store.showsSectionHeadings {
                    Text(Theme.sourceName(section.source))
                        .font(Theme.heading)
                        .foregroundStyle(Theme.text3)
                        .padding(.horizontal, 10)
                        .padding(.top, 5)
                        .padding(.bottom, 1)
                }
                ForEach(section.sessions) { session in
                    SessionItem(model: model, session: session,
                                onFocus: { onFocus(session) },
                                onMic: { onMic(session) },
                                onClose: { withAnimation(Self.motion) { onClose(session) } })
                }
            }
            if let problem = model.cloudProblem, model.store.sessions.contains(where: { $0.key.source == .cloud }) {
                Text(problem)
                    .font(Theme.status)
                    .foregroundStyle(Theme.text3)
                    .lineLimit(2)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
            }
            if let notice = model.notice {
                Text(notice)
                    .font(Theme.status)
                    .foregroundStyle(Theme.text2)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            }
            // With usage limits off the footer is gone entirely (and nothing is fetched).
            if model.showUsageLimits {
                if !usage.isEmpty {
                    UsageFooter(usage: usage, failures: model.usagePoller.failures)
                }
                // A provider with nothing to show yet still says why its refresh failed.
                ForEach(unexplainedFailures, id: \.self) { line in
                    Text(line)
                        .font(Theme.status)
                        .foregroundStyle(Theme.text3)
                        .lineLimit(2)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 2)
                }
            }
        }
        .padding(Theme.listPadding)
        .frame(width: model.listWidth, alignment: .leading)
        .contentShape(.rect(cornerRadius: Theme.listCornerRadius))
        .onTapGesture(perform: toggleCompact)  // rows and mic buttons handle their own clicks first
    }

    /// What is open under a row, if anything: the rows move for it in one animation.
    private var openLine: String {
        if let key = model.dictatingKey { return "dictating \(key)" }
        guard let key = model.previewKey, let session = model.store.sessions.first(where: { $0.key == key }),
              let preview = model.preview(for: session) else { return "" }
        return "\(key) \(preview.need ?? "") \(preview.said ?? "")"
    }

    /// A thin strip on the right edge (bottom-right corner included): drag it to change the
    /// width only. The left edge stays where the pill is.
    private var resizeHandle: some View {
        ResizeHandle(
            onBegin: { dragStartWidth = model.listWidth },
            onDrag: { dx in
                let start = dragStartWidth ?? model.listWidth
                model.listWidth = CGFloat(PanelMetrics.clampedWidth(Double(start + dx)))
            },
            onEnd: {
                AppSettings.listWidth = Double(model.listWidth)
                dragStartWidth = nil
            }
        )
        .frame(width: 8)
        .frame(maxHeight: .infinity)
        .accessibilityLabel("Resize width")
    }

    /// Claude (if Claude Code or cloud sessions are followed) then Codex.
    private var usage: [ProviderUsage] {
        let claudeOn = model.enabledSources.contains(.claude) || model.enabledSources.contains(.cloud)
        return [claudeOn ? model.usage[.claude] : nil,
                model.enabledSources.contains(.codex) ? model.usage[.codex] : nil].compactMap { $0 }
    }

    /// "Claude usage: no login found on this Mac" for a followed provider that has no numbers
    /// to show but whose last refresh failed.
    private var unexplainedFailures: [String] {
        let shown = Set(usage.map(\.source))
        let claudeOn = model.enabledSources.contains(.claude) || model.enabledSources.contains(.cloud)
        return [(Source.claude, "Claude", claudeOn), (.codex, "Codex", model.enabledSources.contains(.codex))]
            .compactMap { source, name, on in
                guard on, !shown.contains(source), let failure = model.usagePoller.failures[source] else { return nil }
                return "\(name) usage: \(failure.message)"
            }
    }

    private var emptyState: EmptyState {
        EmptyState.of(enabled: model.enabledSources, consentRecorded: model.consentRecorded,
                      codexHasEvents: model.codexHasEvents)
    }

    private struct Section { let source: Source; let sessions: [Session] }

    private var sections: [Section] {
        Source.allCases.compactMap { source in
            let rows = model.store.sessions.filter { $0.key.source == source }
            return rows.isEmpty ? nil : Section(source: source, sessions: rows)
        }
    }

    private func toggleCompact() {
        withAnimation(Self.motion) {
            if !model.compactView { hoverSuppressed = true }  // folding while hovered: close now
            onToggleCompact()
        }
    }

    /// Opens at once; closes after a short grace period so crossing the edge doesn't flicker.
    private func hoverChanged(_ inside: Bool) {
        hoverTask?.cancel()
        if inside {
            if !hovering { model.usagePoller.refreshIfStale() }
            withAnimation(Self.motion) { hovering = true }
            return
        }
        hoverTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            withAnimation(Self.motion) {
                hovering = false
                hoverSuppressed = false
            }
        }
    }
}

/// What the open list shows with no rows: an offer to connect, or where sessions will appear.
struct EmptyListView: View {
    let state: EmptyState
    let onConnect: () -> Void

    var body: some View {
        switch state {
        case .notConnected:
            HStack(spacing: 8) {
                StatusDot(state: nil)
                Text("Not connected").font(Theme.status).foregroundStyle(Theme.text2)
                Spacer(minLength: 8)
                Text("Connect…")
                    .font(Theme.status.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .frame(height: Theme.rowHeight - 8)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                    .contentShape(Capsule())
                    .onTapGesture(perform: onConnect)
                    .accessibilityAddTraits(.isButton)
                    .help("Choose what Agent Glance connects to")
            }
            .padding(.horizontal, 10)
            .frame(height: Theme.rowHeight)
        case .waiting(let message, let codexHint):
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    StatusDot(state: nil)
                    Text(message).font(Theme.status).foregroundStyle(Theme.text2).lineLimit(2)
                }
                .frame(minHeight: Theme.rowHeight)
                if let codexHint {
                    Text(codexHint)
                        .font(Theme.status)
                        .foregroundStyle(Theme.text3)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 22)
                        .padding(.bottom, 6)
                }
            }
            .padding(.horizontal, 10)
        }
    }
}

/// A row plus what opens under it: the dictation line while dictating, or a preview of the
/// agent's latest words (and, on a red or yellow row, the full question or command) while the
/// pointer is on the row's status text or on the preview itself.
struct SessionItem: View {
    let model: AppModel
    let session: Session
    let onFocus: () -> Void
    let onMic: () -> Void
    let onClose: () -> Void
    @State private var overStatus = false
    @State private var overPreview = false
    @State private var pending: Task<Void, Never>?
    @Environment(\.isMeasuringCopy) private var measuring
    /// Just enough that sliding past a status doesn't open it.
    static let openDelay: Duration = .milliseconds(90)
    /// Time to move from the status down into the preview before it closes.
    static let closeDelay: Duration = .milliseconds(150)
    static let motion = Animation.easeOut(duration: 0.14)

    private var preview: RowPreview? {
        guard model.previewKey == session.key, model.dictatingKey != session.key else { return nil }
        return model.preview(for: session)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SessionRow(session: session,
                       recording: model.dictatingKey == session.key,
                       statusWidth: PanelMetrics.statusWidth(listWidth: Double(model.listWidth)),
                       onFocus: {
                           pending?.cancel()
                           model.showPreview(nil)
                           onFocus()
                       },
                       onMic: onMic,
                       onClose: onClose,
                       onStatusHover: { overStatus = $0; update() },
                       limitResetsAt: session.isHalted && session.halt == .usageLimit ? model.limitResetsAt(for: session.key.source) : nil)
            if model.dictatingKey == session.key {
                DictationLine(transcript: model.transcript)
            } else if let preview {
                PreviewLine(preview: preview)
                    .onHover { overPreview = $0; update() }
                    .transition(.opacity)
            }
        }
        .onChange(of: preview == nil) { _, closed in if closed { overPreview = false } }
        .onHover { inside in
            // Anywhere on the row: read the transcript now so the preview opens instantly.
            if inside && !measuring { model.loadPreview(session.key) }
        }
    }

    private func update() {
        guard !measuring else { return }
        pending?.cancel()
        let key = session.key
        if overStatus || overPreview {
            guard model.previewKey != key else { return }
            pending = Task {
                try? await Task.sleep(for: Self.openDelay)
                if !Task.isCancelled { model.showPreview(key) }
            }
        } else if model.previewKey == key {
            pending = Task {
                try? await Task.sleep(for: Self.closeDelay)
                if !Task.isCancelled, model.previewKey == key { model.showPreview(nil) }
            }
        }
    }
}

/// What a row's preview shows: what a red or yellow row needs, and the agent's latest words.
struct RowPreview: Equatable {
    var need: String?
    var said: String?
}

struct PreviewLine: View {
    let preview: RowPreview

    private func rendered(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let need = preview.need {
                Text(rendered(need))
                    .foregroundStyle(.primary)
                    .lineLimit(4)
            }
            if let said = preview.said {
                Text(rendered(said))
                    .foregroundStyle(Theme.text2)
                    .lineLimit(preview.need == nil ? 6 : 4)
            }
        }
        .font(Theme.status)
        .truncationMode(.tail)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 29.5)
        .padding(.trailing, 36)
        .padding(.top, 1)
        .padding(.bottom, 7)
        .contentShape(.rect)
    }
}

struct DictationLine: View {
    let transcript: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(transcript.isEmpty ? "Listening…" : transcript)
                .font(Theme.title.weight(.regular))
                .foregroundStyle(transcript.isEmpty ? Theme.text2 : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Return to send · Esc to cancel")
                .font(Theme.status)
                .foregroundStyle(Theme.text3)
        }
        .padding(.leading, 27)
        .padding(.trailing, 10)
        .padding(.top, 2)
        .padding(.bottom, 8)
    }
}
