import Darwin
import XCTest
@testable import PalmhelmMac

final class ListenConflictProbeTests: XCTestCase {
    typealias P = ListenConflictProbe

    func test_classifiesErrno() {
        XCTAssertEqual(P.classify(errno: 0), .bindable)
        XCTAssertEqual(P.classify(errno: EADDRINUSE), .inUse)
        XCTAssertEqual(P.classify(errno: EADDRNOTAVAIL), .addressGone)
        XCTAssertEqual(P.classify(errno: EACCES), .other(EACCES))
    }

    func test_parsesLsofIgnoringFdLinesAndMultipleListeners() {
        let text = "p123\ncnc\nf3\nn127.0.0.1:47821\np456\ncnode\nf9\nn*:47821\nf10\nn[::1]:47821\n"
        let l = P.parseLsof(text)
        XCTAssertEqual(l.map(\.pid), [123, 456, 456])
        XCTAssertEqual(l.map(\.name), ["nc", "node", "node"])
        XCTAssertEqual(l.map(\.address), ["127.0.0.1", "*", "[::1]"])
        XCTAssertTrue(P.parseLsof("").isEmpty)
    }

    func test_matchingPrefersExactAddressThenFallsBackAndDedupes() {
        let l = P.parseLsof("p1\ncnc\nn127.0.0.1:1\np2\ncnode\nn*:1\n")
        XCTAssertEqual(P.matching(l, bind: "127.0.0.1").map(\.pid), [1])
        XCTAssertEqual(P.matching(l, bind: "::1").map(\.pid), [1, 2])
        let two = P.parseLsof("p2\ncnode\nn*:1\nn[::1]:1\n")
        XCTAssertEqual(P.matching(two, bind: "10.0.0.1").map(\.pid), [2])
    }

    func test_describesInUseWithProcessWithoutPaths() {
        let r = P.Result(bind: "127.0.0.1", outcome: .inUse, listeners: [.init(pid: 123, name: "nc", address: "127.0.0.1")])
        let s = P.describe(port: 47821, results: [r])
        XCTAssertEqual(s, "[palmhelm] 启动失败：端口 47821 已被占用（127.0.0.1），占用进程 nc（pid 123）。停掉该进程，或在 设置 → 连接与设备 里换端口")
        XCTAssertFalse(s.contains("/"))
    }

    func test_describesBridgeUnknownAndInvisible() {
        var l = P.Listener(pid: 7, name: "palmhelm-bridge", address: "127.0.0.1"); l.isBridge = true
        XCTAssertTrue(P.describe(port: 1, results: [.init(bind: "127.0.0.1", outcome: .inUse, listeners: [l])]).contains("另一个 Palmhelm Bridge（pid 7）"))
        XCTAssertTrue(P.describe(port: 1, results: [.init(bind: "127.0.0.1", outcome: .inUse, listeners: nil)]).contains("未能查明占用进程"))
        XCTAssertTrue(P.describe(port: 1, results: [.init(bind: "127.0.0.1", outcome: .inUse, listeners: [])]).contains("进程不可见"))
    }

    func test_describesGoneOtherAndNotReproduced() {
        XCTAssertTrue(P.describe(port: 1, results: [.init(bind: "100.64.0.9", outcome: .addressGone)]).contains("地址 100.64.0.9 已不在本机"))
        XCTAssertTrue(P.describe(port: 1, results: [.init(bind: "::1", outcome: .other(EACCES))]).contains("错误 \(EACCES)"))
        XCTAssertTrue(P.describe(port: 1, results: [.init(bind: "127.0.0.1", outcome: .bindable)]).contains("未能复现"))
    }

    func test_lsofExitOneWithNoOutputMeansProcessNotVisibleNotUnknown() {
        XCTAssertEqual(P.lsofResult(status: 1, output: ""), [])
        XCTAssertEqual(P.lsofResult(status: 0, output: "p1\ncnc\nn127.0.0.1:1\n")?.map(\.pid), [1])
        XCTAssertNil(P.lsofResult(status: 2, output: ""))
        let c = P.Conflict(port: 9, results: [.init(bind: "127.0.0.1", outcome: .inUse, listeners: P.lsofResult(status: 1, output: ""))])
        XCTAssertTrue(c.logLine.contains("进程不可见"))
    }

    /// 真套接字：同地址被监听时报占用；通配监听者不应让探测误报（SO_REUSEADDR）。
    func test_bindErrnoMatchesGoSemantics() {
        func listener(_ ip: UInt32) -> (Int32, Int) {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var on: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, 4)
            var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET); a.sin_addr.s_addr = ip.bigEndian
            _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            Darwin.listen(fd, 1)
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
            return (fd, Int(UInt16(bigEndian: a.sin_port)))
        }
        let (fd, port) = listener(0x7F000001)
        defer { close(fd) }
        XCTAssertEqual(P.classify(errno: P.bindErrno("127.0.0.1", port: port)), .inUse)
        let (wfd, wport) = listener(0)
        defer { close(wfd) }
        XCTAssertEqual(P.classify(errno: P.bindErrno("127.0.0.1", port: wport)), .bindable)
    }
}
