import Foundation
import Testing
@testable import AgentGlanceCore

/// Translocation and Applications-folder checks behind the move-to-Applications alert (spec D3).
struct AppLocationTests {
    let home = "/Users/alex"

    @Test func translocatedPathIsDetected() {
        let path = "/private/var/folders/xy/abc/T/AppTranslocation/1C2D3E4F-0000/d/Agent Glance.app"
        #expect(AppLocation.isTranslocated(bundlePath: path))
        #expect(AppLocation.shouldSuggestMove(bundlePath: path, home: home))
        #expect(!AppLocation.isTranslocated(bundlePath: "/Applications/Agent Glance.app"))
    }

    @Test func applicationsFoldersCount() {
        #expect(AppLocation.isInApplications(bundlePath: "/Applications/Agent Glance.app", home: home))
        #expect(AppLocation.isInApplications(bundlePath: "/Applications/Dev/Agent Glance.app", home: home))
        #expect(AppLocation.isInApplications(bundlePath: "/Users/alex/Applications/Agent Glance.app", home: home))
        #expect(AppLocation.isInApplications(bundlePath: "/Users/alex/Applications/Agent Glance.app/", home: "/Users/alex/"))
        #expect(AppLocation.isInApplications(bundlePath: "/applications/Agent Glance.app", home: home))
        #expect(!AppLocation.shouldSuggestMove(bundlePath: "/Applications/Agent Glance.app", home: home))
    }

    @Test func otherPlacesDoNot() {
        for path in [
            "/Users/alex/Downloads/Agent Glance.app",
            "/Volumes/Agent Glance/Agent Glance.app",
            "/Users/bob/Applications/Agent Glance.app",
            "/ApplicationsOld/Agent Glance.app",
            "/Applications",
            "/Applications/../Users/alex/Desktop/Agent Glance.app",
            "/System/Applications/Agent Glance.app",
        ] {
            #expect(!AppLocation.isInApplications(bundlePath: path, home: home), "\(path)")
            #expect(AppLocation.shouldSuggestMove(bundlePath: path, home: home), "\(path)")
        }
    }
}
