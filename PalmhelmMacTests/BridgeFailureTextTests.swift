import XCTest
@testable import PalmhelmMac

// #267 S1：Bridge 启动失败原因码 → 一句结果 + 下一步。覆盖 Bridge configuration.md 白名单的全部 12 个原因码。
final class BridgeFailureTextTests: XCTestCase {
    typealias P = ListenConflictProbe
    private let whitelist = ["config_missing:BRIDGE_X", "config_invalid:BRIDGE_Y", "data_dir_invalid", "identity_invalid", "tls_unavailable", "tls_invalid",
                             "app_already_running", "app_lock_failed", "db_open_failed", "listen_failed", "start_failed", "shutdown_timeout"]

    func testEveryWhitelistedCodeAndAnUnknownOneGetsHeadlineAndNextStepWithoutTheRawCode() {
        for raw in whitelist + ["something_new", "x:/tmp/someone/path"] {
            let t = BridgeFailureText.describe(.code(raw))
            XCTAssertFalse(t.headline.isEmpty, raw)
            XCTAssertFalse(t.nextStep.isEmpty, raw)
            XCTAssertNotEqual(t.headline, raw, raw)
            for piece in [raw, raw.split(separator: ":").first.map(String.init) ?? raw] where piece.contains("_") || piece.contains("/") {
                XCTAssertFalse(t.headline.contains(piece) || t.nextStep.contains(piece), "不回显原因码原文：\(raw)")
            }
        }
    }

    func testUnknownCodeNeverEchoesItsArgument() {
        let t = BridgeFailureText.describe(.code("weird:/tmp/someone/secret"))
        XCTAssertFalse((t.headline + t.nextStep).contains("someone"))
    }

    func testConfigCodesNameTheVariable() {
        XCTAssertTrue(BridgeFailureText.describe(.code("config_missing:BRIDGE_X")).headline.contains("BRIDGE_X"))
        XCTAssertTrue(BridgeFailureText.describe(.code("config_invalid:BRIDGE_Y")).headline.contains("BRIDGE_Y"))
    }

    func testLocalReasonIsShownAsIs() {
        let t = BridgeFailureText.describe(.local("退出码 1"))
        XCTAssertEqual(t.headline, "Bridge 没能启动：退出码 1")
    }

    private func inUse(_ listeners: [P.Listener]?, bind: String = "127.0.0.1") -> P.Conflict {
        P.Conflict(port: 47821, results: [P.Result(bind: bind, outcome: .inUse, listeners: listeners)])
    }

    func testListenFailedWithProcessNamesPortAndProcessWithoutRawCodeOrJSON() {
        let t = BridgeFailureText.describe(.code("listen_failed", conflict: inUse([.init(pid: 123, name: "nc", address: "127.0.0.1")])))
        XCTAssertEqual(t.headline, "Bridge 没能启动：端口 47821 被占用")
        XCTAssertTrue(t.nextStep.contains("nc（pid 123）") && t.nextStep.contains("设置 → 连接与设备"))
        XCTAssertFalse((t.headline + t.nextStep).contains("listen_failed") || (t.headline + t.nextStep).contains("{"))
    }

    func testListenFailedVariants() {
        var bridge = P.Listener(pid: 7, name: "palmhelm-bridge", address: "127.0.0.1"); bridge.isBridge = true
        XCTAssertTrue(BridgeFailureText.describe(.code("listen_failed", conflict: inUse([bridge]))).nextStep.contains("另一个 Palmhelm Bridge"))
        XCTAssertTrue(BridgeFailureText.describe(.code("listen_failed", conflict: inUse([]))).nextStep.contains("不可见"))
        XCTAssertTrue(BridgeFailureText.describe(.code("listen_failed", conflict: inUse(nil))).nextStep.contains("未能查明"))
        let gone = P.Conflict(port: 1, results: [P.Result(bind: "100.64.0.9", outcome: .addressGone)])
        XCTAssertEqual(BridgeFailureText.describe(.code("listen_failed", conflict: gone)).headline, "Bridge 没能启动：地址 100.64.0.9 已不在本机")
    }

    func testListenFailedWithoutConflictOrNotReproducedUsesTheGeneralText() {
        let general = BridgeFailureText.describe(.code("listen_failed"))
        XCTAssertEqual(general.headline, "Bridge 没能启动：监听端口不可用")
        let free = P.Conflict(port: 1, results: [P.Result(bind: "127.0.0.1", outcome: .bindable)])
        XCTAssertEqual(BridgeFailureText.describe(.code("listen_failed", conflict: free)), general)
    }

    /// 菜单栏、主窗口与设置页三处显示的标题逐字相同：它们分别经 Status.label（菜单栏、设置）与 ConnectionPhase.label（主窗口），都取 describe 的 headline。
    func testStatusAndPhaseShowTheSameHeadlineForListenFailed() {
        let reason = FailureReason.code("listen_failed", conflict: inUse([.init(pid: 123, name: "nc", address: "127.0.0.1")]))
        let headline = BridgeFailureText.describe(reason).headline
        XCTAssertEqual(BridgeEngine.Status.failed(reason).label, headline)
        XCTAssertEqual(ConnectionPhase.engineFailed(reason).label, headline)
    }
}
