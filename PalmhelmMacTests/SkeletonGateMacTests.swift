import Foundation
import XCTest
import PalmhelmKit
@testable import PalmhelmMac

// 骨架门禁（transcriptShowsSkeleton）：失焦 / 非活跃 / 重新聚焦不把已有内容盖回骨架；切到别的线程仍先骨架。

private actor GateFakeMac: SearchTranscriptClient {
    func search(q: String, limit: Int) async throws -> SearchResponse { throw URLError(.notConnectedToInternet) }
    func transcript(targetId: String, before: String?, limit: Int) async throws -> TranscriptPage { throw URLError(.notConnectedToInternet) }
    func targetHistory(targetId: String, before: String?, limit: Int) async throws -> TargetHistoryPage { throw URLError(.notConnectedToInternet) }
    func transcriptConditional(targetId: String, before: String?, limit: Int, ifNoneMatch: String?, receipt: TranscriptReceiptRequest?) async throws -> TranscriptFetch {
        .page(TranscriptPage(status: "ok", sessionEpoch: "e", revision: "r", items: [TranscriptItem(id: "i-\(targetId)", role: "user", text: "你好")], nextBefore: nil, hasMore: false, partial: false), etag: "\"\(targetId)\"")
    }
}

private actor HangFake: SearchTranscriptClient {
    func search(q: String, limit: Int) async throws -> SearchResponse { throw URLError(.notConnectedToInternet) }
    func transcript(targetId: String, before: String?, limit: Int) async throws -> TranscriptPage { throw URLError(.notConnectedToInternet) }
    func targetHistory(targetId: String, before: String?, limit: Int) async throws -> TargetHistoryPage { throw URLError(.notConnectedToInternet) }
    func transcriptConditional(targetId: String, before: String?, limit: Int, ifNoneMatch: String?, receipt: TranscriptReceiptRequest?) async throws -> TranscriptFetch {
        try await Task.sleep(for: .seconds(60)); throw URLError(.timedOut)
    }
}

private actor FailFake: SearchTranscriptClient {
    func search(q: String, limit: Int) async throws -> SearchResponse { throw URLError(.notConnectedToInternet) }
    func transcript(targetId: String, before: String?, limit: Int) async throws -> TranscriptPage { throw URLError(.notConnectedToInternet) }
    func targetHistory(targetId: String, before: String?, limit: Int) async throws -> TargetHistoryPage { throw URLError(.notConnectedToInternet) }
    func transcriptConditional(targetId: String, before: String?, limit: Int, ifNoneMatch: String?, receipt: TranscriptReceiptRequest?) async throws -> TranscriptFetch { throw URLError(.notConnectedToInternet) }
}

@MainActor
final class SkeletonGateMacTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 30_000)
    private func session() -> MacSession {
        let s = MacSession(); s.link = .connected; s.searchClientOverride = { GateFakeMac() }; return s
    }
    private func open(_ s: MacSession, _ id: String, confirm: Bool = true, at: Date) async {
        s.setTranscriptActive(id)
        guard confirm, let token = s.transcriptActivation.current else { return }
        await s.activeTranscriptTick(token, now: at)
    }

    func test_firstOpenBeforeConfirmationShowsTheSkeleton() {
        let s = session()
        s.setTranscriptActive("A")
        XCTAssertTrue(s.transcriptShowsSkeleton("A"))
        XCTAssertFalse(s.transcriptSettled("A"))
    }
    func test_losingFocusAfterConfirmationKeepsTheContent() async {
        let s = session()
        await open(s, "A", at: t0)
        XCTAssertTrue(!s.transcriptShowsSkeleton("A") && s.transcriptSettled("A"))
        s.setTranscriptActive(nil) // 失焦 / 场景非活跃
        XCTAssertFalse(s.transcriptSettled("A"), "transcriptSettled 语义不变")
        XCTAssertFalse(s.transcriptShowsSkeleton("A"), "已有内容不回到骨架")
    }
    func test_reactivatingTheSameThreadBeforeItsNewTokenConfirmsDoesNotFlashTheSkeleton() async {
        let s = session()
        await open(s, "A", at: t0)
        s.setTranscriptActive(nil)
        s.setTranscriptActive("A") // 重新聚焦，新 token 尚未确认
        XCTAssertTrue(!s.transcriptSettled("A") && !s.transcriptShowsSkeleton("A"))
    }
    func test_switchingThreadsStillShowsTheSkeletonUntilTheFirstReply() async {
        let s = session()
        await open(s, "A", at: t0)
        await open(s, "B", confirm: false, at: t0)
        XCTAssertTrue(s.transcriptShowsSkeleton("B"), "A→B 未确认且 B 无缓存：骨架")
        await open(s, "B", at: t0.addingTimeInterval(2))
        XCTAssertFalse(s.transcriptShowsSkeleton("B"))
        s.setTranscriptActive("A")
        XCTAssertFalse(s.transcriptShowsSkeleton("A"), "A→B→A：A 有内存缓存，先显示缓存，不回骨架（#202）")
        XCTAssertEqual(s.transcriptContentState("A"), .updating)
        s.link = .connecting
        XCTAssertFalse(s.transcriptShowsSkeleton("A"), "未连接不显示骨架（原行为）")
    }

    // MARK: #202 首读截止与呈现状态
    private func waitUntil(_ cond: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<200 { if cond() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return cond()
    }

    func test_hangingFirstReadExpiresIntoRetry() async {
        let s = session(); s.searchClientOverride = { HangFake() }; s.firstReadDeadline = .milliseconds(60)
        s.setTranscriptActive("X")
        XCTAssertEqual(s.transcriptContentState("X"), .skeleton)
        let expired = await waitUntil { s.transcriptContentState("X") == .noContentRetry }
        XCTAssertTrue(expired, "挂住的首读到期后显示重试")
        s.setTranscriptActive(nil)
    }
    func test_deadlineIsCancelledWithTheActivation() async {
        let s = session(); s.searchClientOverride = { HangFake() }; s.firstReadDeadline = .milliseconds(60)
        s.setTranscriptActive("X")
        s.setTranscriptActive(nil)
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(s.transcriptFirstReadExpired, "停用后不再写到期标记")
    }
    func test_firstResponseFailureIsImmediateRetry() async {
        let s = session(); s.searchClientOverride = { FailFake() }
        await open(s, "X", at: t0)
        XCTAssertEqual(s.transcriptContentState("X"), .noContentRetry)
        XCTAssertNil(s.transcriptFirstReadExpired, "没等到截止")
    }
    func test_retryRearmsTheDeadlineAndExpiresAgain() async {
        let s = session(); s.searchClientOverride = { HangFake() }; s.firstReadDeadline = .milliseconds(60)
        s.setTranscriptActive("X")
        let first = await waitUntil { s.transcriptContentState("X") == .noContentRetry }
        XCTAssertTrue(first)
        s.firstReadDeadline = .milliseconds(300)
        let retry = Task { await s.retryTranscript("X") }
        let cleared = await waitUntil { s.transcriptFirstReadExpired == nil }
        XCTAssertTrue(cleared, "重试清到期标记")
        XCTAssertEqual(s.transcriptContentState("X"), .skeleton)
        let again = await waitUntil { s.transcriptContentState("X") == .noContentRetry }
        XCTAssertTrue(again, "重试后再次到期回到重试")
        retry.cancel(); s.setTranscriptActive(nil)
    }
    // 失焦 / 非活跃时，最近一次确认的线程按已同步显示，不常驻「正在更新」。
    func test_losingFocusAfterConfirmationStaysContent() async {
        let s = session()
        await open(s, "A", at: t0)
        s.setTranscriptActive(nil)
        XCTAssertEqual(s.transcriptContentState("A"), .content)
    }
    func test_losingFocusBeforeConfirmationStaysUpdating() {
        let s = session()
        var th = TranscriptThread(); th.applyLatest(TranscriptPage(status: "ok", sessionEpoch: "e", revision: "r", items: [TranscriptItem(id: "i", role: "user", text: "x")], nextBefore: nil, hasMore: false, partial: false))
        s.transcripts["A"] = th // 恢复的缓存，从未确认
        s.setTranscriptActive(nil)
        XCTAssertEqual(s.transcriptContentState("A"), .updating)
    }
    func test_losingFocusOnAnUnconfirmedThreadAfterConfirmingAnotherStaysUpdating() async {
        let s = session()
        await open(s, "B", at: t0)
        await open(s, "A", at: t0.addingTimeInterval(1))
        s.setTranscriptActive("B") // B 有缓存但本次激活未确认
        s.setTranscriptActive(nil)
        XCTAssertEqual(s.transcriptContentState("B"), .updating, "确认的是 A，不是 B")
        XCTAssertEqual(s.transcriptContentState("A"), .content)
    }
    func test_losingFocusWhileConnectingStaysUpdating() async {
        let s = session()
        await open(s, "A", at: t0)
        s.setTranscriptActive(nil); s.link = .connecting
        XCTAssertEqual(s.transcriptContentState("A"), .updating)
    }
    func test_cachedContentWithFailedRefreshIsStaleCached() async {
        let s = session()
        await open(s, "A", at: t0)
        s.searchClientOverride = { FailFake() }
        _ = await s.refreshLatest("A")
        XCTAssertEqual(s.transcriptContentState("A"), .staleCached)
    }
}

// #202 M3/M4：分帧挂载与后挂载的行不淡入。
final class TranscriptMountPlanTests: XCTestCase {
    func test_clickFrameMountsNothingThenLatestTenThenTheRest() {
        let all = (0..<25).map { "r\($0)" }
        var plan = TranscriptMountPlan()
        XCTAssertTrue(plan.rows(all, for: "A").isEmpty, "未开始：0 行")
        plan.begin("A")
        XCTAssertTrue(plan.rows(all, for: "A").isEmpty, "begin 后仍是 0 行，等让出一帧")
        XCTAssertFalse(plan.advance(total: all.count))
        XCTAssertEqual(plan.rows(all, for: "A"), Array(all.suffix(10)), "先挂最新 10 行")
        XCTAssertFalse(plan.advance(total: all.count))
        XCTAssertEqual(plan.rows(all, for: "A").count, 20)
        XCTAssertTrue(plan.advance(total: all.count))
        XCTAssertEqual(plan.rows(all, for: "A"), all)
        XCTAssertTrue(plan.rows(all, for: "B").isEmpty, "换线程的首帧不沿用上一个线程的进度")
        XCTAssertEqual(plan.rows(all + ["new"], for: "A").count, 26, "补完后新增的行直接显示")
    }
    func test_firstFrameBeforeKnownIdsAreRecordedDoesNotFadeTheWholeColumn() {
        XCTAssertFalse(TranscriptFade.enabled(settled: true, baseline: nil, order: TranscriptFade.index(["r0"]), itemId: "r0"), "没有基线：不整列淡入")
    }
}
