import Foundation
import XCTest
@testable import PalmhelmMac

final class CLIShimTests: XCTestCase {
    private var dir: URL!
    private let bid = "com.example.dev"

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("cli-shim-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func run(_ script: URL, _ args: [String]) throws -> (code: Int32, out: String) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = [script.path] + args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        try p.run(); p.waitUntilExit()
        return (p.terminationStatus, String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }

    private func fake(_ name: String) throws -> String {
        let f = dir.appendingPathComponent(name)
        try "#!/bin/sh\necho \"args:$*\"\necho \"dir:$BRIDGE_DATA_DIR\"\n".write(to: f, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
        return f.path
    }

    func testScriptPassesArgsAndDataDirVerbatimEvenWithAwkwardPaths() throws {
        for dd in ["/tmp/a b", "/tmp/it's", "/tmp/$HOME`x`", "/tmp/数据 目录"] {
            let bin = try fake("br it's $x")
            let s = try CLIShim.script(binary: bin, dataDir: dd, bundleId: bid)
            let f = dir.appendingPathComponent("shim"); try s.write(to: f, atomically: true, encoding: .utf8)
            let ok = try run(f, ["run", "claude", "--x"])
            XCTAssertEqual(ok.code, 0)
            XCTAssertTrue(ok.out.contains("args:run claude --x"), ok.out)
            XCTAssertTrue(ok.out.contains("dir:\(dd)\n"), ok.out)
            let short = try run(f, ["claude", "x"])
            XCTAssertEqual(short.code, 0)
            XCTAssertTrue(short.out.contains("args:run claude x\n"), "claude/codex 开头自动补 run：\(short.out)")
            let codex = try run(f, ["run", "codex"])
            XCTAssertTrue(codex.out.contains("args:run codex\n"), "run 原样透传：\(codex.out)")
        }
    }

    func testNonRunExitsTwoWithoutCallingBinary() throws {
        let marker = dir.appendingPathComponent("called")
        let bin = dir.appendingPathComponent("bin"); try "#!/bin/sh\ntouch '\(marker.path)'\n".write(to: bin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        let f = dir.appendingPathComponent("shim"); try CLIShim.script(binary: bin.path, dataDir: "/d", bundleId: bid).write(to: f, atomically: true, encoding: .utf8)
        XCTAssertEqual(try run(f, ["serve"]).code, 2)
        XCTAssertEqual(try run(f, []).code, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testNewlineOrNulInPathThrows() {
        for bad in ["/a\nb", "/a\rb", "/a\0b"] {
            XCTAssertThrowsError(try CLIShim.script(binary: bad, dataDir: "/d", bundleId: bid))
            XCTAssertThrowsError(try CLIShim.script(binary: "/b", dataDir: bad, bundleId: bid))
        }
    }

    func testStatusFourOutcomes() throws {
        let url = dir.appendingPathComponent("phd"), want = try CLIShim.script(binary: "/b", dataDir: "/d", bundleId: bid)
        XCTAssertEqual(CLIShim.status(at: url, expected: want, bundleId: bid), .absent)
        try CLIShim.install(at: url, expected: want, bundleId: bid)
        XCTAssertEqual(CLIShim.status(at: url, expected: want, bundleId: bid), .installed)
        let other = try CLIShim.script(binary: "/b2", dataDir: "/d", bundleId: bid)
        XCTAssertEqual(CLIShim.status(at: url, expected: other, bundleId: bid), .stale)
        let otherBundle = try CLIShim.script(binary: "/b", dataDir: "/d", bundleId: "com.other")
        try otherBundle.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(CLIShim.status(at: url, expected: want, bundleId: bid), .foreign)
        try "echo hi\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertEqual(CLIShim.status(at: url, expected: want, bundleId: bid), .foreign)
    }

    func testSymlinkFinalPathIsForeign() throws {
        let target = dir.appendingPathComponent("elsewhere"); let want = try CLIShim.script(binary: "/b", dataDir: "/d", bundleId: bid)
        try want.write(to: target, atomically: true, encoding: .utf8)
        let url = dir.appendingPathComponent("phd")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        XCTAssertEqual(CLIShim.status(at: url, expected: want, bundleId: bid), .foreign)
        XCTAssertThrowsError(try CLIShim.install(at: url, expected: want, bundleId: bid))
        XCTAssertThrowsError(try CLIShim.uninstall(at: url, expected: want, bundleId: bid))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
    }

    func testInstallIdempotentStaleReplacedForeignUntouched() throws {
        let url = dir.appendingPathComponent("sub/phd")
        let v1 = try CLIShim.script(binary: "/b", dataDir: "/d", bundleId: bid), v2 = try CLIShim.script(binary: "/b", dataDir: "/d2", bundleId: bid)
        try CLIShim.install(at: url, expected: v1, bundleId: bid)
        let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o755)
        let before = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int
        try CLIShim.install(at: url, expected: v1, bundleId: bid)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int, before, "已安装时不重写")
        try CLIShim.install(at: url, expected: v2, bundleId: bid)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), v2)
        try "mine\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try CLIShim.install(at: url, expected: v2, bundleId: bid)) { XCTAssertEqual($0 as? CLIShim.ShimError, .foreign) }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "mine\n")
    }

    func testInstallThroughSymlinkedParentDirectory() throws {
        let real = dir.appendingPathComponent("real"); try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let link = dir.appendingPathComponent("link"); try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let want = try CLIShim.script(binary: "/b", dataDir: "/d", bundleId: bid)
        try CLIShim.install(at: link.appendingPathComponent("phd"), expected: want, bundleId: bid)
        XCTAssertTrue(FileManager.default.fileExists(atPath: real.appendingPathComponent("phd").path))
    }

    func testUninstallOnlyOwnFiles() throws {
        let url = dir.appendingPathComponent("phd"), want = try CLIShim.script(binary: "/b", dataDir: "/d", bundleId: bid)
        try CLIShim.install(at: url, expected: want, bundleId: bid)
        try CLIShim.uninstall(at: url, expected: want, bundleId: bid)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try "mine\n".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try CLIShim.uninstall(at: url, expected: want, bundleId: bid))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testNames() {
        XCTAssertEqual(CLIShim.name(bundleId: "com.forsakesoul.palmhelm.mac"), "ph")
        XCTAssertEqual(CLIShim.name(bundleId: "com.forsakesoul.palmhelm.mac.dev"), "phd")
        XCTAssertTrue(CLIShim.installURL(bundleId: bid, home: "/h").path.hasSuffix("/h/.local/bin/phd"))
    }
}
