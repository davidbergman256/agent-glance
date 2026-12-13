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

    @State private var hovering = false
    /// After folding the list by click, ignore hover until the pointer leaves once.
    @State private var hoverSuppressed = false
    /// Width when the current edge drag began; non-nil while resizing (keeps the list open).
    @State private var dragStartWidth: CGFloat?
    @State private var hoverTask: Task<Void, Never>?
    @Namespace private var glass
    static let motion = Animation.smooth(duration: 0.3)

    private var expanded: Bool {
        !model.compactView || (hovering && !hoverSuppressed) || model.dictatingKey != nil || dragStartWidth != nil
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Invisible copy of the expanded list: sizes the window so expanding never resizes it.
            list.hidden()
                .environment(\.isMeasuringCopy, true)
                .transaction { $0.animation = nil }
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { size in
                    // Room around the glass for its shadow.
                    onSize(CGSize(width: size.width + 2 * Theme.shadowMargin, height: size.height + 2 * Theme.shadowMargin))
                }
            GlassEffectContainer {
                if expanded {
                    list
                        .overlay(alignment: .trailing) { resizeHandle }
                        .glassEffect(Theme.glass, in: .rect(cornerRadius: Theme.listCornerRadius, style: .continuous))
                        .glassEffectID("surface", in: glass)
                        .glassDepth(RoundedRectangle(cornerRadius: Theme.listCornerRadius, style: .continuous))
                        .transition(.asymmetric(
                            insertion: .scale(scale: 0.6, anchor: .topLeading).combined(with: .opacity),
                            removal: .scale(scale: 0.6, anchor: .topLeading).combined(with: .opacity)))
                } else {
                    CompactPill(sessions: model.store.sessions) {
                        onMic(model.store.mostRecentAttention)
                    }
                    .glassEffect(Theme.glass.interactive(), in: .capsule)
                    .glassEffectID("surface", in: glass)
                    .glassDepth(Capsule())
                    .transition(.opacity)
                    .onTapGesture(perform: toggleCompact)
                }
            }
            .onHover(perform: hoverChanged)
        }
        .padding(Theme.shadowMargin)
        .fixedSize()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.store.sessions.isEmpty {
                HStack(spacing: 8) {
                    StatusDot(state: nil)
                    Text("No active sessions").font(Theme.status).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .frame(height: Theme.rowHeight)
            }
            ForEach(sections, id: \.source) { section in
                if model.store.showsSectionHeadings {
                    Text(Theme.sourceName(section.source))
                        .font(Theme.heading)
                        .foregroundStyle(.tertiary)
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
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
            }
            if let notice = model.notice {
                Text(notice)
                    .font(Theme.status)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            }
            if !usage.isEmpty {
                UsageFooter(usage: usage)
            }
        }
        .padding(Theme.listPadding)
        .frame(width: model.listWidth, alignment: .leading)
        .contentShape(.rect(cornerRadius: Theme.listCornerRadius, style: .continuous))
        .onTapGesture(perform: toggleCompact)  // rows and mic buttons handle their own clicks first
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

/// The live transcript under a row while dictating.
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
    static let motion = Animation.easeOut(duration: 0.1)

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
        .animation(Self.motion, value: preview)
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
                    .foregroundStyle(.secondary)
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
                .foregroundStyle(transcript.isEmpty ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
            Text("Return to send · Esc to cancel")
                .font(Theme.status)
                .foregroundStyle(.tertiary)
        }
        .padding(.leading, 27)
        .padding(.trailing, 10)
        .padding(.top, 2)
        .padding(.bottom, 8)
    }
}
