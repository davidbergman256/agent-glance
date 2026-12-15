import Foundation
import Testing
@testable import AgentGlanceCore

/// The support directory is private to the user (spec: Paths 0700).
struct PathsTests {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ag-paths-\(UUID().uuidString)")

    func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! NSNumber).intValue
    }

    @Test func createsTheDirectoryAs0700() throws {
        let support = dir.appendingPathComponent("AgentGlance", isDirectory: true)
        Paths.ensurePrivateDirectory(support)
        #expect(try mode(support) == 0o700)
    }

    @Test func tightensALooserExistingDirectory() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let file = dir.appendingPathComponent("sessions.json")
        try Data("[]".utf8).write(to: file)
        Paths.ensurePrivateDirectory(dir)
        #expect(try mode(dir) == 0o700)
        #expect(try Data(contentsOf: file) == Data("[]".utf8))  // contents untouched
    }

    @Test func leavesAPrivateDirectoryAlone() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        Paths.ensurePrivateDirectory(dir)
        #expect(try mode(dir) == 0o700)
    }
}
