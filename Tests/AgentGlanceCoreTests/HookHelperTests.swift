import Darwin
import Foundation
import Testing
@testable import AgentGlanceCore

/// The stable copy of the hook helper the agents' settings point at (release spec D1).
struct HookHelperTests {
    let dir: URL
    let source: URL
    let bin: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ag-helper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        source = dir.appendingPathComponent("bundle-hook")
        bin = dir.appendingPathComponent("support/bin", isDirectory: true)
        try Data("#!/bin/sh\necho v1\n".utf8).write(to: source)
    }

    func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! NSNumber).intValue
    }

    func inode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as! NSNumber).intValue
    }

    func hasQuarantine(_ url: URL) -> Bool {
        getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }

    func setQuarantine(_ url: URL) {
        let value = "0081;00000000;Safari;"
        _ = setxattr(url.path, "com.apple.quarantine", value, value.utf8.count, 0, XATTR_NOFOLLOW)
    }

    @Test func installsIntoAFreshDirectoryAsRunnable() throws {
        let installed = try HookHelper.install(from: source, into: bin)
        #expect(installed == bin.appendingPathComponent("agent-glance-hook"))
        #expect(try Data(contentsOf: installed) == Data(contentsOf: source))
        #expect(try mode(installed) == 0o755)
    }

    @Test func leavesNoTempFilesBehind() throws {
        try HookHelper.install(from: source, into: bin)
        try Data("#!/bin/sh\necho v2\n".utf8).write(to: source)
        try HookHelper.install(from: source, into: bin)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bin.path) == ["agent-glance-hook"])
    }

    @Test func sameBytesAreNotRewritten() throws {
        let installed = try HookHelper.install(from: source, into: bin)
        let before = try inode(installed)
        try HookHelper.install(from: source, into: bin)
        #expect(try inode(installed) == before)
    }

    @Test func changedBytesAreReplacedAtomically() throws {
        let installed = try HookHelper.install(from: source, into: bin)
        let before = try inode(installed)
        let v2 = Data("#!/bin/sh\necho v2\n".utf8)
        try v2.write(to: source)
        try HookHelper.install(from: source, into: bin)
        #expect(try Data(contentsOf: installed) == v2)
        #expect(try inode(installed) != before)  // renamed over, not written into
        #expect(try mode(installed) == 0o755)
    }

    @Test func quarantineIsNotCarriedOverOrKept() throws {
        setQuarantine(source)
        #expect(hasQuarantine(source))
        let installed = try HookHelper.install(from: source, into: bin)
        #expect(!hasQuarantine(installed))
        // A mark added later (same bytes) is still removed on the next launch.
        setQuarantine(installed)
        try HookHelper.install(from: source, into: bin)
        #expect(!hasQuarantine(installed))
    }

    @Test func wrongModeIsRepairedEvenWhenBytesMatch() throws {
        let installed = try HookHelper.install(from: source, into: bin)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: installed.path)
        try HookHelper.install(from: source, into: bin)
        #expect(try mode(installed) == 0o755)
    }

    @Test func installedHelperRuns() throws {
        let installed = try HookHelper.install(from: source, into: bin)
        let p = Process()
        p.executableURL = installed
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        p.waitUntilExit()
        #expect(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == "v1\n")
    }

    @Test func missingSourceThrowsAndWritesNothing() throws {
        #expect(throws: (any Error).self) {
            try HookHelper.install(from: dir.appendingPathComponent("nope"), into: bin)
        }
        #expect(!FileManager.default.fileExists(atPath: bin.appendingPathComponent("agent-glance-hook").path))
    }
}
