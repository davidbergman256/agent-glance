import Foundation
import Testing
@testable import AgentGlanceCore

/// Version parsing and ordering for the update check (spec D6).
struct AppVersionTests {
    func v(_ s: String) -> AppVersion { AppVersion(s)! }

    @Test func parsesTagsAndPlainVersions() {
        #expect(AppVersion("v1.2.3")?.components == [1, 2, 3])
        #expect(AppVersion("1.2.3")?.components == [1, 2, 3])
        #expect(AppVersion("V2")?.components == [2])
        #expect(AppVersion(" 1.10.0\n")?.components == [1, 10, 0])
        #expect(AppVersion("1.2.3-beta.1")?.components == [1, 2, 3])
        #expect(AppVersion("v1.2.3+build.7")?.components == [1, 2, 3])
        #expect(v("v1.2.3").description == "1.2.3")
    }

    @Test func remembersAPrereleaseSuffixButNotBuildMetadata() {
        #expect(v("1.2.3-beta.1").isPrerelease)
        #expect(v("v1.2.3-rc.1+build.7").isPrerelease)
        #expect(!v("1.2.3").isPrerelease)
        #expect(!v("1.2.3+build.7").isPrerelease)
        #expect(!v("1.2.3+build-7").isPrerelease)  // a '-' inside build metadata doesn't count
        #expect(!AppVersion([1, 2, 3]).isPrerelease)
    }

    @Test func rejectsWhatIsNotAVersion() {
        for s in ["", "v", "latest", "1..2", "1.2.", ".1", "1.x", "-1.2", "1.2 3", "١.٢", "v-beta"] {
            #expect(AppVersion(s) == nil, "\(s)")
        }
    }

    @Test func comparesNumerically() {
        #expect(v("1.2.3") < v("1.2.4"))
        #expect(v("1.9.0") < v("1.10.0"))
        #expect(v("0.9") < v("1.0"))
        #expect(v("1.2") < v("1.2.1"))
        #expect(!(v("2.0.0") < v("1.99.99")))
        #expect(v("v1.0.0") > v("0.99"))
        #expect([v("1.10"), v("1.2"), v("1.9.1")].sorted() == [v("1.2"), v("1.9.1"), v("1.10")])
    }

    @Test func trailingZerosAndSuffixesAreEqual() {
        #expect(v("1.2") == v("1.2.0"))
        #expect(v("1") == v("1.0.0"))
        #expect(!(v("1.2") < v("1.2.0")) && !(v("1.2.0") < v("1.2")))
        #expect(v("1.2.3-rc.1") == v("1.2.3"))
        #expect(Set([v("1.2"), v("1.2.0"), v("v1.2.0-beta")]).count == 1)
    }

    @Test func readsTheBundleVersion() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("ag-\(UUID().uuidString).app")
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleShortVersionString": "1.4.0", "CFBundleIdentifier": "com.example.\(UUID().uuidString)"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let bundle = try #require(Bundle(url: app))
        #expect(AppVersion(bundle: bundle) == v("1.4"))
    }
}
