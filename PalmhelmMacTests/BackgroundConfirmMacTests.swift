import Foundation
import PalmhelmKit
import XCTest
@testable import PalmhelmMac

// #225 1d：空闲但有后台命令的会话，发送前要确认；所有发送入口经 deliver 一处拦截。
@MainActor
final class BackgroundConfirmMacTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        var value: Int { lock.withLock { n } }
        func bump() { lock.withLock { n += 1 } }
    }

    private func session(status: String, bg: String, count: Counter) -> MacSession {
        let s = MacSession()
        s.state = try! JSONDecoder().decode(BridgeState.self, from: Data("{\"occupancy\":\"free\",\"binding\":{\"targetId\":\"A\",\"projectName\":\"P\",\"agentName\":\"claude\"},\"targets\":[{\"id\":\"A\",\"projectName\":\"A\",\"agentName\":\"claude\",\"online\":true,\"status\":\"\(status)\"\(bg)}],\"history\":{\"highWater\":0,\"items\":[]}}".utf8))
        s.link = .connected
        s.device = try? JSONDecoder().decode(DeviceInfo.self, from: Data(#"{"id":"d","name":"mac","paused":false}"#.utf8))
        s.sendOverride = { _, id in count.bump(); return MessageReceipt.stub("ek-\(id.uuidString.prefix(6))") }
        s.stateOverride = { [unowned s] in await MainActor.run { s.state ?? BridgeState.empty } }
        s.selectTarget("A")
        return s
    }

    private func type(_ s: MacSession, _ text: String) {
        var d = MacSession.ComposerDraft(); d.text = text
        s.setDraft(d, for: "A")
    }

    func testIdleWithBackgroundBlocksWithoutConfirmAndKeepsDraft() async {
        let n = Counter(); let s = session(status: "idle", bg: ",\"backgroundCommands\":2", count: n)
        type(s, "你好")
        XCTAssertTrue(s.composerNeedsBackgroundConfirm(threadId: "A", agent: nil))
        _ = await s.submitComposer(threadId: "A", agent: nil)
        XCTAssertEqual(n.value, 0, "没有确认：零请求")
        XCTAssertEqual(s.draft("A").text, "你好", "草稿保留")
    }

    func testConfirmedSendGoesThroughOnce() async {
        let n = Counter(); let s = session(status: "idle", bg: ",\"backgroundCommands\":2", count: n)
        type(s, "你好")
        await BackgroundConfirm.$granted.withValue(true) { _ = await s.submitComposer(threadId: "A", agent: nil) }
        XCTAssertEqual(n.value, 1)
        XCTAssertFalse(BackgroundConfirm.granted, "确认只对那一次调用有效")
    }

    func testUnknownOrZeroOrWorkingDoNotBlock() async {
        for (status, bg) in [("idle", ""), ("idle", ",\"backgroundCommands\":0"), ("working", ",\"backgroundCommands\":3")] {
            let n = Counter(); let s = session(status: status, bg: bg, count: n)
            type(s, "你好")
            XCTAssertFalse(s.composerNeedsBackgroundConfirm(threadId: "A", agent: nil), "\(status)\(bg)")
            _ = await s.submitComposer(threadId: "A", agent: nil)
            XCTAssertEqual(n.value, 1, "\(status)\(bg)")
        }
    }

    func testEmptyDraftNeverAsks() {
        let s = session(status: "idle", bg: ",\"backgroundCommands\":2", count: Counter())
        XCTAssertFalse(s.composerNeedsBackgroundConfirm(threadId: "A", agent: nil))
    }

    func testDirectSendAndResendAreCovered() async {
        let n = Counter(); let s = session(status: "idle", bg: ",\"backgroundCommands\":1", count: n)
        type(s, "直达")
        XCTAssertTrue(s.composerNeedsBackgroundConfirm(threadId: "A", agent: "claude"))
        _ = await s.submitComposer(threadId: "A", agent: "claude")
        XCTAssertEqual(n.value, 0)
        let m = MacSession.Sent(id: UUID(), text: "原文", at: Date(), afterSeq: 0, targetId: "A", error: "失败", draft: "原文")
        s.sent = [m]
        XCTAssertTrue(s.resendNeedsBackgroundConfirm(m))
        _ = await s.resendFailed(m, threadId: "A")
        XCTAssertEqual(n.value, 0, "重试同样不绕过确认")
    }

    func testStatusLabelOnlyWhenIdleAndRunning() {
        let s = session(status: "idle", bg: ",\"backgroundCommands\":2", count: Counter())
        let t = s.state!.targets[0]
        XCTAssertEqual(s.activityText(t, at: Date()), ThreadIdentity.backgroundStatusLabel(t))
        let u = session(status: "idle", bg: "", count: Counter()).state!.targets[0]
        XCTAssertNil(ThreadIdentity.backgroundStatusLabel(u))
    }

    private func expired(_ s: MacSession, direct: String?) -> ApiCommand {
        var c = ApiCommand(key: "old", inboxSeq: 1, text: "原文", origin: "api", targetId: "A", state: "paused", reason: "queue_expired", lane: "ordinary")
        c.device = try! JSONDecoder().decode(ApiCommand.Device.self, from: Data(#"{"id":"d","name":"mac"}"#.utf8))
        c.directAgent = direct
        s.commands[c.key] = c
        return c
    }

    func testExpiredResendNeedsConfirmAndNeverFailsSilently() async {
        for direct in [nil, "claude"] as [String?] {
            let n = Counter(); let s = session(status: "idle", bg: ",\"backgroundCommands\":2", count: n)
            let c = expired(s, direct: direct)
            XCTAssertTrue(s.resendExpiredNeedsBackgroundConfirm(c), "direct=\(direct ?? "nil")")
            await s.resendExpired(c)
            XCTAssertEqual(n.value, 0, "未确认：零请求")
            XCTAssertNotNil(s.commandNotes[c.key], "不静默：留一条提示")
            await BackgroundConfirm.$granted.withValue(true) { await s.resendExpired(c) }
            XCTAssertEqual(n.value, 1, "确认后恰好发一次")
        }
    }

    func testExpiredResendWithoutBackgroundSendsDirectly() async {
        let n = Counter(); let s = session(status: "idle", bg: "", count: n)
        let c = expired(s, direct: nil)
        XCTAssertFalse(s.resendExpiredNeedsBackgroundConfirm(c))
        await s.resendExpired(c)
        XCTAssertEqual(n.value, 1)
    }

    func testRailRowCarriesTheLabel() {
        let s = session(status: "idle", bg: ",\"backgroundCommands\":2", count: Counter())
        s.lens = .spaces
        XCTAssertEqual(s.buildRail().rows["A"]?.backgroundLabel, ThreadIdentity.backgroundStatusLabel(s.state!.targets[0]))
    }
}
