import Testing
@testable import AgentGlanceCore

struct PanelMetricsTests {
    @Test func widthIsClampedBetween260And640() {
        #expect(PanelMetrics.clampedWidth(100) == 260)
        #expect(PanelMetrics.clampedWidth(900) == 640)
        #expect(PanelMetrics.clampedWidth(400) == 400)
    }

    @Test func defaultWidthIs330() {
        #expect(PanelMetrics.defaultWidth == 330)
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
