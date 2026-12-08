import Foundation
import XCTest
@testable import PalmhelmMac

// #261 S4：dirs 子命令的调用契约、原因码映射、串行与添加/删除后的列表刷新（假进程，不碰真实 Bridge）。
@MainActor
final class LaunchDirsTests: XCTestCase {
    private func json(_ s: String) -> Data { Data(s.utf8) }

    func testArgumentsAlwaysCarryDataDirAndEnvironmentIsPinned() {
        XCTAssertEqual(LaunchDirsCommand.arguments(.list, dataDir: "/d"), ["dirs", "--data-dir", "/d", "list"])
        XCTAssertEqual(LaunchDirsCommand.arguments(.add("/a b"), dataDir: "/d"), ["dirs", "--data-dir", "/d", "add", "/a b"])
        XCTAssertEqual(LaunchDirsCommand.arguments(.remove("/-x"), dataDir: "/d"), ["dirs", "--data-dir", "/d", "remove", "/-x"])
        XCTAssertEqual(LaunchDirsCommand.environment(dataDir: "/d", home: "/h"), ["PATH": "/usr/bin:/bin", "HOME": "/h", "BRIDGE_DATA_DIR": "/d"])
    }

    func testExitZeroParsesDirsAndMissing() {
        let out = LaunchDirsCommand.parse(status: 0, stdout: json(#"{"ok":true,"dirs":[{"path":"/a","missing":false},{"path":"/b","missing":true}]}"#))
        XCTAssertEqual(out, .ok([LaunchDirItem(path: "/a", missing: false), LaunchDirItem(path: "/b", missing: true)]))
        XCTAssertEqual(LaunchDirsCommand.parse(status: 0, stdout: json(#"{"ok":true,"dirs":[]}"#)), .ok([]))
    }

    func testExitOneStillParsesStdoutAndMapsEveryReason() {
        for r in ["not_absolute", "not_clean", "not_found", "not_directory", "limit_reached", "file_unsafe", "data_dir_unavailable", "internal"] {
            XCTAssertEqual(LaunchDirsCommand.parse(status: 1, stdout: json(#"{"ok":false,"reason":"\#(r)"}"#)), .failed(r), r)
            XCTAssertFalse(LaunchDirsCommand.message(for: r).isEmpty)
        }
        XCTAssertEqual(LaunchDirsCommand.parse(status: 1, stdout: json(#"{"ok":false,"reason":"surprise"}"#)), .failed("failed"), "未知原因码不回显")
        XCTAssertEqual(LaunchDirsCommand.message(for: "file_unsafe"), "文件权限异常")
    }

    func testExitTwoAndGarbageNeverLookLikeSuccess() {
        XCTAssertEqual(LaunchDirsCommand.parse(status: 2, stdout: Data()), .failed("usage"))
        XCTAssertEqual(LaunchDirsCommand.parse(status: 0, stdout: Data()), .failed("failed"))
        XCTAssertEqual(LaunchDirsCommand.parse(status: 0, stdout: json(#"{"ok":false,"reason":"not_found"}"#)), .failed("not_found"), "退出码 0 但应答 ok:false：按失败")
        XCTAssertEqual(LaunchDirsCommand.parse(status: 137, stdout: json(#"{"ok":true,"dirs":[]}"#)), .failed("failed"))
    }

    private final class Fake: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var calls: [LaunchDirsCommand.Action] = []
        private var running = 0
        private(set) var maxRunning = 0
        private var dirs: [String] = []
        var failNext: String?
        func run(_ a: LaunchDirsCommand.Action) async -> LaunchDirsCommand.Outcome {
            lock.withLock { calls.append(a); running += 1; maxRunning = max(maxRunning, running) }
            try? await Task.sleep(for: .milliseconds(20))
            return lock.withLock {
                running -= 1
                if let f = failNext { failNext = nil; return .failed(f) }
                switch a {
                case .list: break
                case .add(let p): if !dirs.contains(p) { dirs.append(p) }
                case .remove(let p): dirs.removeAll { $0 == p }
                }
                return .ok(dirs.map { LaunchDirItem(path: $0, missing: false) })
            }
        }
    }

    private func settle(_ m: LaunchDirsModel) async { while m.busy { try? await Task.sleep(for: .milliseconds(10)) } }

    func testAddAndRemoveRefreshTheListAndRunSerially() async {
        let f = Fake(), m = LaunchDirsModel()
        let runner: LaunchDirsModel.Runner = { await f.run($0) }
        m.submit(.list, runner: runner); m.submit(.add("/a"), runner: runner); m.submit(.add("/b"), runner: runner)
        await settle(m)
        XCTAssertEqual(f.maxRunning, 1, "同一时刻只有一个进程在跑")
        XCTAssertEqual(f.calls, [.list, .add("/a"), .add("/b")], "按提交顺序")
        XCTAssertEqual(m.dirs.map(\.path), ["/a", "/b"])
        m.submit(.remove("/a"), runner: runner)
        await settle(m)
        XCTAssertEqual(m.dirs.map(\.path), ["/b"])
        XCTAssertNil(m.note)
    }

    func testFailureKeepsListShowsNoteAndNextSuccessClearsIt() async {
        let f = Fake(), m = LaunchDirsModel()
        let runner: LaunchDirsModel.Runner = { await f.run($0) }
        m.submit(.add("/a"), runner: runner); await settle(m)
        f.failNext = "limit_reached"
        m.submit(.add("/b"), runner: runner); await settle(m)
        XCTAssertEqual(m.dirs.map(\.path), ["/a"], "失败不改列表")
        XCTAssertEqual(m.note, LaunchDirsCommand.message(for: "limit_reached"))
        m.submit(.list, runner: runner); await settle(m)
        XCTAssertNil(m.note)
    }

    func testFirstReadFailureShowsTheNoteInsteadOfStayingOnReading() async {
        let f = Fake(), m = LaunchDirsModel()
        let runner: LaunchDirsModel.Runner = { await f.run($0) }
        XCTAssertEqual(m.emptyPlaceholder, String(localized: "正在读取…"))
        f.failNext = "file_unsafe"
        m.submit(.list, runner: runner); await settle(m)
        XCTAssertEqual(m.note, "文件权限异常")
        XCTAssertNil(m.emptyPlaceholder, "失败提示已显示，不再停在“正在读取…”")
        m.submit(.list, runner: runner); await settle(m)
        XCTAssertEqual(m.emptyPlaceholder, String(localized: "还没有常用目录"))
    }

    func testResetDropsStaleReplies() async {
        let f = Fake(), m = LaunchDirsModel()
        let runner: LaunchDirsModel.Runner = { await f.run($0) }
        m.submit(.add("/old"), runner: runner)
        m.reset()
        await settle(m)
        XCTAssertTrue(m.dirs.isEmpty && !m.loaded, "换数据目录后旧应答不写入")
    }

    func testSettingsPaneIsLocalOnly() {
        XCTAssertTrue(SettingsView.Pane.visible(for: .local).contains(.launchDirs))
        XCTAssertFalse(SettingsView.Pane.visible(for: .remote).contains(.launchDirs))
        XCTAssertEqual(SettingsView.Pane.launchDirs.label, String(localized: "常用目录"))
    }
}
