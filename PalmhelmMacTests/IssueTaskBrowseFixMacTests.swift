import Foundation
import XCTest
import PalmhelmKit
@testable import PalmhelmMac

// 预览票据留在 Mac（指南 kit-browse-migration §3）：降权后迟到的预览不显示；只读不发起预览。
/// 可控的延迟屏障（预览专用）：未释放前 wait() 挂起，release() 后放行。
actor PreviewGate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        open = true
        for w in waiters { w.resume() }
        waiters = []
    }
}

/// 预览测试的可变状态：由主 actor 上的任务与测试体共享。
@MainActor final class PreviewFlags {
    var canControl = true
    var started = false
}

@MainActor
final class IssueTaskBrowseFixMacTests: XCTestCase {
    // 降权后迟到的预览不显示（指南 §4.2 / §6）：预览在闸门后挂起，降权并失效后放行，结果必须被丢弃。
    func testLatePreviewAfterReadOnlyDowngradeIsDiscarded() async throws {
        let ticket = IssueTaskPreviewTicket()
        let gate = PreviewGate()
        let flags = PreviewFlags()
        let pending = Task { @MainActor in
            await ticket.perform(canControl: { flags.canControl }) {
                flags.started = true
                await gate.wait()
                return "late preview"
            }
        }
        for _ in 0..<2000 where !flags.started { await Task.yield() }
        XCTAssertTrue(flags.started, "预览已在途")

        flags.canControl = false
        ticket.invalidate() // 与视图里 onChange(canControl) 的失效一致
        await gate.release()
        let late = await pending.value
        XCTAssertNil(late, "降权后迟到的预览不交给视图")
    }

    // 只读设备不发起预览（操作闭包不执行）；可控且未失效时结果照常返回（正控）。
    func testPreviewRunsOnlyWhileControllableAndCurrent() async throws {
        let ticket = IssueTaskPreviewTicket()
        var ran = false
        let blocked = await ticket.perform(canControl: { false }) { ran = true; return "x" }
        XCTAssertNil(blocked)
        XCTAssertFalse(ran, "只读时不执行预览操作")

        let shown = await ticket.perform(canControl: { true }) { "ok" }
        XCTAssertEqual(try XCTUnwrap(shown).get(), "ok")
    }
}
