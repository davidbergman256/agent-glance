import Testing
@testable import AgentGlanceCore

struct PanelMetricsTests {
    @Test func widthIsClampedBetween230And640() {
        #expect(PanelMetrics.clampedWidth(100) == 230)
        #expect(PanelMetrics.clampedWidth(900) == 640)
        #expect(PanelMetrics.clampedWidth(400) == 400)
    }

    @Test func restoresPanelWidthWithoutTheOldButtonColumn() {
        #expect(PanelMetrics.restoredWidth(saved: 0, legacy: 0) == 300)
        #expect(PanelMetrics.restoredWidth(saved: 0, legacy: 446) == 416)
        #expect(PanelMetrics.restoredWidth(saved: 0, legacy: 260) == 230)
        #expect(PanelMetrics.restoredWidth(saved: 416, legacy: 446) == 416)
        #expect(PanelMetrics.restoredWidth(saved: 365, legacy: 446) == 365)
    }

    @Test func statusColumnIsFixedOnceTheListIsWide() {
        #expect(PanelMetrics.statusWidth(listWidth: 400) == 120)
        #expect(PanelMetrics.statusWidth(listWidth: 640) == 120)
    }

    @Test func statusColumnShrinksInANarrowList() {
        #expect(PanelMetrics.statusWidth(listWidth: 260) == 91)
        #expect(PanelMetrics.statusWidth(listWidth: 280) == 98)
    }
}

struct UsageRowTests {
    private func provider(_ source: Source, _ labels: [String]) -> ProviderUsage {
        ProviderUsage(source: source, windows: labels.map { UsageWindow(label: $0, percent: 42, resetsAt: nil) },
                      fetchedAt: .init(timeIntervalSince1970: source == .claude ? 100 : 200))
    }

    @Test func modelFillsTheFreeCellAndKeepsItsProvider() {
        let claude = provider(.claude, ["5h", "Week", "Fable"])
        let codex = provider(.codex, ["Week"])
        let rows = PanelMetrics.usageRows([claude, codex], columns: 2)
        #expect(rows.map { $0.meters.map(\.window.label) } == [["5h", "Week"], ["Week", "Fable"]])
        #expect(rows.last?.heading == codex)
        #expect(rows.last?.meters.last?.provider == claude)
    }

    @Test func fullAndSingleColumnLayoutsKeepProviderOrder() {
        let usage = [provider(.claude, ["5h", "Week", "Fable"]), provider(.codex, ["Week"])]
        let wide = PanelMetrics.usageRows(usage, columns: nil)
        #expect(wide.map { $0.meters.count } == [3, 1])
        let narrow = PanelMetrics.usageRows(usage, columns: 1)
        #expect(narrow.map { $0.meters.count } == [1, 1, 1, 1])
        #expect(narrow.map { $0.heading?.source } == [.claude, nil, nil, .codex])
    }

    @Test func noSharingWhenCodexIsAbsentOrBothItsCellsAreFull() {
        let claude = provider(.claude, ["5h", "Week", "Fable"])
        let codex = provider(.codex, ["5h", "Week"])
        #expect(PanelMetrics.usageRows([claude], columns: 2).map { $0.meters.count } == [2, 1])
        let rows = PanelMetrics.usageRows([claude, codex], columns: 2)
        #expect(rows.map { $0.meters.count } == [2, 1, 2])
        #expect(rows.last?.meters.allSatisfy { $0.provider == codex } == true)
    }
}
