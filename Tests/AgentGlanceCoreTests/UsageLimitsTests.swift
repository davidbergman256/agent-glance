import Foundation
import Testing
@testable import AgentGlanceCore

struct UsageLimitsTests {
    @Test func claudeLimitsArray() throws {
        let json = #"""
        {"five_hour":{"utilization":13.0,"resets_at":"2026-12-12T04:49:59.566766+00:00"},
         "limits":[
          {"kind":"session","group":"session","percent":13,"percent_precise":13.0,"resets_at":"2026-12-12T04:49:59.566766+00:00","scope":null},
          {"kind":"weekly_all","group":"weekly","percent":40,"resets_at":"2026-12-12T08:59:59.566786+00:00","scope":null},
          {"kind":"weekly_scoped","group":"weekly","percent":45,"percent_precise":44.2,"resets_at":"2026-12-12T08:59:59Z",
           "scope":{"model":{"id":null,"display_name":"Fable"},"surface":null}}]}
        """#
        let w = try #require(UsageLimits.parseClaude(Data(json.utf8)))
        #expect(w.map(\.label) == ["5h", "Week", "Fable"])
        #expect(w.map(\.percent) == [13, 40, 44.2])
        #expect(abs(w[0].resetsAt!.timeIntervalSince1970 - 1_797_050_999.57) < 0.01)
        #expect(w[2].resetsAt == Date(timeIntervalSince1970: 1_797_065_999))
    }

    @Test func claudeOlderShape() throws {
        let json = #"{"five_hour":{"utilization":5,"resets_at":null},"seven_day":{"utilization":61.5,"resets_at":"2026-12-12T08:59:59+00:00"},"seven_day_opus":null}"#
        let w = try #require(UsageLimits.parseClaude(Data(json.utf8)))
        #expect(w.map(\.label) == ["5h", "Week"])
        #expect(w[1].percent == 61.5)
    }

    @Test func codexAPI() throws {
        let json = #"{"plan_type":"plus","rate_limit":{"allowed":true,"primary_window":{"used_percent":32,"limit_window_seconds":18000,"reset_at":1797061419},"secondary_window":{"used_percent":21,"limit_window_seconds":604800,"reset_at":1797564179}}}"#
        let w = try #require(UsageLimits.parseCodex(Data(json.utf8)))
        #expect(w.map(\.label) == ["5h", "Week"])
        #expect(w.map(\.percent) == [32, 21])
        #expect(w[0].resetsAt == Date(timeIntervalSince1970: 1_797_061_419))
    }

    @Test func codexLogFallbackTakesTheLastEntry() throws {
        let line = { (p: Int) in
            #"{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":"# + "\(p)" + #","window_minutes":300,"resets_at":1797061419},"secondary":{"used_percent":21.0,"window_minutes":10080,"resets_at":1797564179}}}}"#
        }
        let w = try #require(UsageLimits.parseCodexLog([line(10), "{}", line(30)].joined(separator: "\n")))
        #expect(w.map(\.label) == ["5h", "Week"])
        #expect(w[0].percent == 30)
    }

    @Test func garbageIsNil() {
        #expect(UsageLimits.parseClaude(Data("nope".utf8)) == nil)
        #expect(UsageLimits.parseCodex(Data(#"{"rate_limit":null}"#.utf8)) == nil)
        #expect(UsageLimits.parseCodexLog("x\ny") == nil)
    }
}
