import Darwin
import XCTest
@testable import PalmhelmMac

// #267：启动失败原因的说明、端口占用探测与「报告问题」诊断的脱敏。
final class BridgeStartFailureTests: XCTestCase {
    func testReasonsAreExplainedAndKeepTheCode() {
        let listen = BridgeStartFailure.text("listen_failed")
        XCTAssertTrue(listen.contains("端口") && listen.hasSuffix("（listen_failed）"))
        XCTAssertTrue(BridgeStartFailure.text("config_missing:FEISHU_APP_ID").contains("FEISHU_APP_ID"))
        let unknown = BridgeStartFailure.text("something_new")
        XCTAssertTrue(unknown.hasSuffix("（something_new）"), "未知码回落通用文案，仍带原码")
    }

    /// #44：数据目录与飞书设置不一致时，文案要说明去哪里恢复，而不是只说“改正配置”。
    func testScopeMismatchExplainsWhereToFixIt() {
        let scope = BridgeStartFailure.text("config_invalid:BRIDGE_LOCAL_API_SCOPE")
        XCTAssertTrue(scope.contains("数据目录") && scope.contains("设置 → 飞书") && scope.contains("设置 → 引擎"))
        XCTAssertTrue(scope.hasSuffix("（config_invalid:BRIDGE_LOCAL_API_SCOPE）"))
        XCTAssertFalse(scope.contains("在设置里改正"))
        let other = BridgeStartFailure.text("config_invalid:BRIDGE_ACCOUNT_SOURCES_FILE")
        XCTAssertTrue(other.contains("在设置里改正") && other.hasSuffix("（config_invalid:BRIDGE_ACCOUNT_SOURCES_FILE）"))
    }

    func testLsofOutputKeepsOnlyPidAndName() {
        let out = "p123\ncnode\nf12\np456\ncpalmhelm-bridge\nf7\nf8\n"
        XCTAssertEqual(PortProbe.parseLsof(out), [.init(pid: 123, name: "node"), .init(pid: 456, name: "palmhelm-bridge")])
        XCTAssertEqual(PortProbe.parseLsof(""), [])
    }

    func testSummaryNamesTheHolderOrSaysItIsHidden() {
        let other = PortConflict(port: 47821, busy: ["127.0.0.1"], holders: [.init(pid: 9, name: "node")]).summary
        XCTAssertTrue(other.contains("47821") && other.contains("node") && other.contains("9"))
        let bridge = PortConflict(port: 47821, busy: ["127.0.0.1"], holders: [.init(pid: 9, name: "palmhelm-bridge")]).summary
        XCTAssertTrue(bridge.contains("Palmhelm Bridge"))
        let hidden = PortConflict(port: 47821, busy: ["127.0.0.1"], holders: []).summary
        XCTAssertTrue(hidden.contains("看不到占用进程"))
        let free = PortConflict(port: 47821, busy: [], holders: []).summary
        XCTAssertTrue(free.contains("没有被占用"))
    }

    /// 真实回环端口：本进程占住时探测得到 EADDRINUSE 与自己的 pid，释放后探测为空。
    func testProbeFindsARealListenerAndItsProcess() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(Darwin.listen(fd, 1), 0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        let port = Int(UInt16(bigEndian: addr.sin_port))

        let held = PortProbe.probe(binds: ["127.0.0.1"], port: port)
        XCTAssertEqual(held.busy, ["127.0.0.1"])
        XCTAssertTrue(held.holders.contains { $0.pid == Int(getpid()) })

        Darwin.close(fd)
        XCTAssertEqual(PortProbe.busyAddresses(["127.0.0.1"], port: port), [])
    }

    func testRedactionRemovesPrivateValuesButKeepsLoopbackAndTimes() {
        let home = "/Users/alice"
        let s = BridgeDiagnostics.redact("[palmhelm] 启动 /Users/alice/Code/secret-proj/bin 监听 192.168.1.9,127.0.0.1,::1,fe80::1 主机 mac.tail1234.ts.net 群 oc_abc123 于 17:34:04", home: home)
        XCTAssertFalse(s.contains("alice") || s.contains("secret-proj") || s.contains("192.168") || s.contains("tail1234") || s.contains("oc_abc123") || s.contains("fe80"))
        XCTAssertTrue(s.contains("127.0.0.1") && s.contains("::1") && s.contains("17:34:04") && s.contains("~/…"))
    }

    func testBridgeLinesKeepOnlyWhitelistedFields() {
        let line = #"{"ts":"t","level":"error","msg":"bridge_start_failed","reason":"listen_failed","cwd":"/Users/alice/x","title":"秘密会话"}"#
        let out = BridgeDiagnostics.sanitize(line, home: "/Users/alice")
        XCTAssertEqual(out, #"{"ts":"t","level":"error","msg":"bridge_start_failed","reason":"listen_failed"}"#)
        XCTAssertNil(BridgeDiagnostics.sanitize("raw child output /Users/alice", home: "/Users/alice"), "非 JSON 的子进程输出不进诊断")
    }

    func testReportAndIssueLink() {
        let facts = BridgeDiagnostics.Facts(appVersion: "1.0", build: "166", bridgeVersion: "0.3.22", os: "27.0.0", mode: "local", status: "启动失败", reason: "listen_failed", port: 47821)
        let short = BridgeDiagnostics.report(facts, logs: ["[palmhelm] 启动"], home: "/Users/alice")
        XCTAssertTrue(short.contains("Reason: listen_failed") && short.contains("Recent log:"))
        let url = BridgeDiagnostics.issueURL(title: "Bridge: listen_failed", body: short).absoluteString
        XCTAssertTrue(url.hasPrefix(BridgeDiagnostics.issueBase + "?"))

        let long = BridgeDiagnostics.report(facts, logs: Array(repeating: "[palmhelm] " + String(repeating: "长", count: 200), count: 40), home: "")
        let trimmed = BridgeDiagnostics.issueURL(title: "t", body: long)
        XCTAssertLessThanOrEqual(trimmed.absoluteString.count, BridgeDiagnostics.urlLimit, "过长时链接只带摘要")
        let body = URLComponents(url: trimmed, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "body" }?.value ?? ""
        XCTAssertTrue(body.contains("Reason: listen_failed") && !body.contains("Recent log:"))
    }
}
