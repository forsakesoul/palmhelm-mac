import Foundation
import PalmhelmKit
import XCTest
@testable import PalmhelmMac

// #140：运行在普通终端的会话（capabilities.send == false）经 deliver 一处本地拒绝：零请求、草稿保留；owner 操作不拦；ph 与 Herdr 目标照常发送。
@MainActor
final class ReadOnlyTargetSendMacTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var n = 0
        var value: Int { lock.withLock { n } }
        func bump() { lock.withLock { n += 1 } }
    }

    /// extra 是目标对象里追加的字段（含前导逗号）。
    private func session(extra: String, count: Counter) -> MacSession {
        let s = MacSession()
        s.state = try! JSONDecoder().decode(BridgeState.self, from: Data("{\"occupancy\":\"free\",\"binding\":{\"targetId\":\"A\",\"projectName\":\"P\",\"agentName\":\"claude\"},\"targets\":[{\"id\":\"A\",\"projectName\":\"A\",\"agentName\":\"claude\",\"online\":true,\"status\":\"idle\"\(extra)}],\"history\":{\"highWater\":0,\"items\":[]}}".utf8))
        s.link = .connected
        s.device = try? JSONDecoder().decode(DeviceInfo.self, from: Data(#"{"id":"d","name":"mac","paused":false}"#.utf8))
        s.sendOverride = { _, id in count.bump(); return MessageReceipt.stub("ek-\(id.uuidString.prefix(6))") }
        s.stateOverride = { [unowned s] in await MainActor.run { s.state ?? BridgeState.empty } }
        s.selectTarget("A")
        return s
    }

    private let plain = ",\"runtime\":\"plain\",\"capabilities\":{\"steer\":false,\"nativeSteer\":false,\"queueDeadline\":true,\"send\":false}"
    private let ph = ",\"runtime\":\"palmhelm-run\""

    private func type(_ s: MacSession, _ text: String) {
        var d = MacSession.ComposerDraft(); d.text = text
        s.setDraft(d, for: "A")
    }

    func testReadOnlyTargetRefusesLocallyWithoutRequestAndKeepsDraft() async {
        for agent in [nil, "claude"] as [String?] {
            let n = Counter(); let s = session(extra: plain, count: n)
            type(s, "你好")
            _ = await s.submitComposer(threadId: "A", agent: agent)
            XCTAssertEqual(n.value, 0, "只读目标：零请求（agent=\(agent ?? "nil")）")
            XCTAssertEqual(s.draft("A").text, "你好", "草稿保留")
        }
    }

    func testReadOnlyRefusalIsThePlainNote() async {
        let s = session(extra: plain, count: Counter())
        XCTAssertTrue(s.targetReadOnly("A", wire: "你好", direct: false))
        XCTAssertTrue(s.targetReadOnly("A", wire: "你好", direct: true))
        for agent in [nil, "claude"] as [String?] {
            type(s, "你好")
            _ = await s.submitComposer(threadId: "A", agent: agent)
            XCTAssertEqual(s.composerNote("A")?.text, LText(SendGuard.plainTargetNote).text, "deliver 的 refusal 就是只读说明（agent=\(agent ?? "nil")）")
        }
    }

    func testOwnerOperationToReadOnlyTargetIsNotBlocked() async {
        let n = Counter(); let s = session(extra: plain, count: n)
        XCTAssertFalse(s.targetReadOnly("A", wire: "切换到 A", direct: false))
        XCTAssertTrue(s.targetReadOnly("A", wire: "切换到 A", direct: true), "直达的正文只是消息，不是 owner 操作")
    }

    func testPalmhelmRunAndHerdrTargetsStillSend() async {
        for extra in [ph, ""] {
            let n = Counter(); let s = session(extra: extra, count: n)
            type(s, "你好")
            _ = await s.submitComposer(threadId: "A", agent: nil)
            XCTAssertEqual(n.value, 1, "extra=\(extra)")
        }
    }
}
