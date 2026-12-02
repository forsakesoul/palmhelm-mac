import Foundation
import PalmhelmKit
import XCTest
@testable import PalmhelmMac

// M1–M3 §2/§4 假传输验收（A1-013 必改）：Options 挂起期间的广播排空、挂起期间旧预览/候选的丢弃、
// 广播后重读失败时 GitHub 门禁保持关闭、结果未知后的原样重投时序。全部用可控 continuation 与假传输。

/// 可控的挂起点：未释放前 wait() 不返回。
actor AcceptanceGate {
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

/// 测试用的可变盒子（主 actor 上共享）。
@MainActor
final class AcceptanceBox<T> {
    var value: T
    init(_ value: T) { self.value = value }
}

@MainActor
final class IssueTaskAcceptanceMacTests: XCTestCase {
    private func options(_ sources: String) throws -> IssueTaskOptions {
        try JSONDecoder().decode(IssueTaskOptions.self, from: Data(
            "{\"createSupported\":true,\"dispatchEnabled\":true,\"github\":{\"available\":true,\"createSupported\":true},\"sources\":[\(sources)],\"targets\":[],\"maxPromptUnits\":8000}".utf8))
    }

    private func request(_ clientMsgId: String, instructions: String = "x") -> IssueTaskRequest {
        IssueTaskRequest(targetId: "t1", destinationVersion: "dv", source: .manual(title: "T", description: "D", referenceUrl: nil),
                         instructions: instructions, ackClosed: false, clientMsgId: clientMsgId, textDigest: "digest")
    }

    private func created(accepted: Bool, eventKey: String) throws -> IssueTaskCreated {
        try JSONDecoder().decode(IssueTaskCreated.self, from: Data(
            "{\"accepted\":\(accepted),\"eventKey\":\"\(eventKey)\"}".utf8))
    }

    /// 同一条待核对记录（身份相同）：重投结果会更新 lastOutcome，比较身份而不是整条记录。
    private func sameRecord(_ a: IssuePendingEnvelope?, _ b: IssuePendingEnvelope) -> Bool {
        guard let a else { return false }
        return IssuePendingExpectation(a) == IssuePendingExpectation(b)
    }

    /// 连接到内存槽的协调器（M5 R1）：绑定固定为 bridge-a / dev-1。
    private func wiredCoordinator() -> IssueTaskSubmitCoordinator {
        let c = IssueTaskSubmitCoordinator()
        c.slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        c.slotKey = { IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1") }
        return c
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<2000 where !condition() { await Task.yield() }
    }




    // P1 视图接缝（Mac 侧）：门禁允许时协调器实际发出 1 次预览请求（门禁判断由调用方做，协调器不重复判断）。
    func testFirstReadThroughGateSendsOnePreview() async throws {
        let revision = AcceptanceBox(4)
        let loader = IssueTaskOptionsLoader()
        loader.revision = { revision.value }
        let opts = try options(#"{"sourceId":"0123456789abcdef","repo":"octo/a"}"#)
        loader.read = { _ in opts }
        let gate = IssueTaskSourceGate()
        gate.revision = { revision.value }
        let sent = AcceptanceBox(0)
        let coordinator = wiredCoordinator()
        coordinator.preview = { _ in sent.value += 1; throw URLError(.timedOut) }
        let fetchedOptional = try await gate.fetchOptions(loader, recheck: false, stillCurrent: { true })
        let fetched = try XCTUnwrap(fetchedOptional)
        if gate.gitHubReady(base: fetched.options, targeted: opts, sourceId: "0123456789abcdef", hasIssue: true) {
            _ = await coordinator.requestPreview(request("00000000-0000-4000-8000-0000000000bc"), ticket: gate.previewGate, canControl: { true })
        }
        XCTAssertEqual(sent.value, 1, "首读后预览实际发出 1 次请求")
    }

    // §4（用例 4）：结果未知后的原样重投时序：门禁拦截零请求→明确拒绝保留同一记录→异常 202 仍未知→有效受理才清除。
    func testUnknownReplayKeepsExactRequestThroughBlockedAndRefusedAttempts() async throws {
        let coordinator = wiredCoordinator()
        let calls = AcceptanceBox<[IssueTaskRequest]>([])
        let script = AcceptanceBox<[(Int) async throws -> IssueTaskCreated]>([])
        let blocker = AcceptanceBox<String?>(nil)
        let recorded = AcceptanceBox(0)
        coordinator.blocker = { blocker.value }
        let currentEpoch = AcceptanceBox(1)
        coordinator.epoch = { currentEpoch.value }
        coordinator.record = { _, _, _, _, _ in recorded.value += 1; return true }
        coordinator.create = { req in
            calls.value.append(req)
            let index = calls.value.count
            let step = script.value[index - 1]
            return try await step(index)
        }

        let original = request("00000000-0000-4000-8000-0000000000aa")
        script.value = [
            { _ in throw URLError(.timedOut) },                                   // 首次：结果未知
            { _ in throw IssueTaskError.http(status: 403, code: "read_only", reason: nil, holderLabel: nil) }, // 重投 1：明确拒绝
            { _ in throw IssueTaskError.http(status: 423, code: "bridge_busy", reason: nil, holderLabel: nil) }, // 重投 2：明确拒绝（409 stale 为终态，见 M4 R7）
            { _ in try self.created(accepted: false, eventKey: "api:d:u") },      // 重投 3：异常 202，仍未知
            { _ in try self.created(accepted: true, eventKey: "api:d:u") },       // 重投 4：有效受理
        ]

        let first = await coordinator.submit(original, summary: "[任务] x", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(first, .unknown)
        let saved = try XCTUnwrap(coordinator.pending)
        XCTAssertEqual(saved.record.request, original)
        XCTAssertEqual(calls.value.count, 1)

        // R1：点击与 Task 之间连接已变，或页面已关闭：零请求，记录保留。
        currentEpoch.value = 2
        let staleEpoch = await coordinator.replay(saved, startedEpoch: 1, alive: { true })
        XCTAssertEqual(staleEpoch, .noRequest, "连接已变零请求")
        let closed = await coordinator.replay(saved, startedEpoch: 2, alive: { false })
        XCTAssertEqual(closed, .noRequest, "页面已关闭零请求")
        XCTAssertEqual(calls.value.count, 1, "连接已变或页面已关闭：零 create")
        XCTAssertEqual(coordinator.pending, saved)
        currentEpoch.value = 1

        // 本机门禁拦截：零请求，记录保留。
        blocker.value = "勿扰中，暂停发送"
        let blocked = await coordinator.replay(saved, startedEpoch: 1, alive: { true })
        XCTAssertEqual(blocked, .blocked("勿扰中，暂停发送"))
        XCTAssertEqual(calls.value.count, 1, "门禁拦截零请求")
        XCTAssertEqual(coordinator.pending, saved)

        // 门禁放行后的明确拒绝：记录保留，同一 UUID 与请求体。
        blocker.value = nil
        let refused403 = await coordinator.replay(saved, startedEpoch: 1, alive: { true })
        if case .refused = refused403 {} else { XCTFail("403 应为明确拒绝") }
        XCTAssertTrue(sameRecord(coordinator.pending, saved), "403 后保留同一记录")
        XCTAssertEqual(calls.value.last, original, "同一请求体")

        let refused409 = await coordinator.replay(saved, startedEpoch: 1, alive: { true })
        if case .refused = refused409 {} else { XCTFail("423 应为明确拒绝") }
        XCTAssertTrue(sameRecord(coordinator.pending, saved), "423 后保留同一记录")
        XCTAssertEqual(calls.value.count, 3)

        // 异常 202（缺 accepted）：仍按未知，记录保留。
        let malformed = await coordinator.replay(saved, startedEpoch: 1, alive: { true })
        XCTAssertEqual(malformed, .unknown)
        XCTAssertTrue(sameRecord(coordinator.pending, saved), "异常回包不清除记录")
        XCTAssertEqual(recorded.value, 0, "未知结果不落账")

        // 有效受理：清除记录，落账一次。
        let accepted = await coordinator.replay(saved, startedEpoch: 1, alive: { true })
        XCTAssertEqual(accepted, .accepted(eventKey: "api:d:u", epoch: 1))
        XCTAssertNil(coordinator.pending)
        XCTAssertNil(coordinator.notice, "受理后清空说明（L1）")
        XCTAssertEqual(recorded.value, 1, "有效受理只落账一次")
        XCTAssertTrue(calls.value.allSatisfy { $0 == original }, "所有重投都是同一请求")
    }

    // R1/D1：连接已变或页面已关闭时首次提交零请求；请求已发出后连接变了，即使回了有效 202 也按未知保存同一对象；重连后原样重投一次即落账。
    func testSubmitAfterEpochOrCloseSendsNothingAndDiscardedIsRecoverableByReplay() async throws {
        let coordinator = wiredCoordinator()
        let currentEpoch = AcceptanceBox(1)
        let calls = AcceptanceBox<[IssueTaskRequest]>([])
        let recorded = AcceptanceBox(0)
        coordinator.epoch = { currentEpoch.value }
        coordinator.record = { _, _, _, _, _ in recorded.value += 1; return true }
        coordinator.create = { req in
            calls.value.append(req)
            if calls.value.count == 1 {
                currentEpoch.value = 2   // 请求已发出并收到有效 202，但连接随后变了：结果属于原连接，仍按未知（D1）
                return try self.created(accepted: true, eventKey: "api:d:u")
            }
            return try self.created(accepted: true, eventKey: "api:d:u")
        }
        let req = request("00000000-0000-4000-8000-0000000000cc")
        let closed = await coordinator.submit(req, summary: "s", targetId: "t1", startedEpoch: 1, alive: { false }, stillCurrent: { true })
        XCTAssertEqual(closed, .noRequest)
        XCTAssertEqual(calls.value.count, 0, "页面已关闭零请求")
        let stale = await coordinator.submit(req, summary: "s", targetId: "t1", startedEpoch: 0, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(stale, .noRequest)
        XCTAssertEqual(calls.value.count, 0, "连接已变零请求")

        let outcome = await coordinator.submit(req, summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(outcome, .unknown, "已发出但连接已变：结果未知")
        let saved = try XCTUnwrap(coordinator.pending)
        XCTAssertEqual(saved.record.request, req, "保存完整请求，供原样重投")
        XCTAssertEqual(recorded.value, 0, "未知结果不落账")

        let replayed = await coordinator.replay(saved, startedEpoch: 2, alive: { true })
        XCTAssertEqual(replayed, .accepted(eventKey: "api:d:u", epoch: 2))
        XCTAssertEqual(calls.value.count, 2, "重投恰好一次")
        XCTAssertTrue(calls.value.allSatisfy { $0 == req }, "重投是同一请求（同 UUID）")
        XCTAssertEqual(recorded.value, 1, "受理只落账一次")
        XCTAssertNil(coordinator.pending)
    }

    // M4 R3/R4/R7：410 不落账且无 eventKey；409 为终态；本机门禁抛出的 IssueTaskBlocked 零发送且保留记录；重投被拒时记录保留。
    func testCoordinatorMapsReceiptExpiredStaleAndBlocked() async throws {
        let coordinator = wiredCoordinator()
        let recorded = AcceptanceBox(0)
        let calls = AcceptanceBox(0)
        let script = AcceptanceBox<[(Int) async throws -> IssueTaskCreated]>([])
        coordinator.epoch = { 1 }
        coordinator.record = { _, _, _, _, _ in recorded.value += 1; return true }
        coordinator.create = { _ in
            calls.value += 1
            return try await script.value[calls.value - 1](calls.value)
        }
        let req = request("00000000-0000-4000-8000-0000000000dd")
        script.value = [
            { _ in throw IssueTaskBlocked(reason: "勿扰中，暂停发送") },                                  // 1 本机门禁：零发送
            { _ in throw IssueTaskError.http(status: 410, code: "receipt_expired", reason: nil, holderLabel: nil) }, // 2 410
            { _ in throw IssueTaskError.http(status: 409, code: "stale_request", reason: nil, holderLabel: nil) },   // 3 409 终态
            { _ in throw URLError(.timedOut) },                                                          // 4 未知，保存记录
            { _ in throw IssueTaskBlocked(reason: "勿扰中，暂停发送") },                                  // 5 重投：门禁抛出，记录保留
            { _ in throw IssueTaskError.http(status: 403, code: "read_only", reason: nil, holderLabel: nil) },    // 6 重投被明确拒绝，记录保留
        ]

        let blocked = await coordinator.submit(req, summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(blocked, .blocked("勿扰中，暂停发送"))
        XCTAssertNil(coordinator.pending, "首次本机拦截：没有待核对记录")
        XCTAssertEqual(coordinator.notice, "勿扰中，暂停发送")

        let expired = await coordinator.submit(req, summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(expired, .receiptExpired(epoch: 1))
        XCTAssertNil(coordinator.pending, "410 清除记录")
        XCTAssertEqual(recorded.value, 0, "410 不落账")

        let stale = await coordinator.submit(req, summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        if case .refused = stale {} else { XCTFail("409 应为终态拒绝") }
        XCTAssertNil(coordinator.pending, "409 终态清除记录")

        let unknown = await coordinator.submit(req, summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(unknown, .unknown)
        let saved = try XCTUnwrap(coordinator.pending)

        let blockedReplay = await coordinator.replay(saved, startedEpoch: 1, alive: { true })
        XCTAssertEqual(blockedReplay, .blocked("勿扰中，暂停发送"))
        XCTAssertTrue(sameRecord(coordinator.pending, saved), "重投被本机门禁拦截：记录保留")

        let refusedReplay = await coordinator.replay(saved, startedEpoch: 1, alive: { true })
        if case .refused = refusedReplay {} else { XCTFail("403 应为明确拒绝") }
        XCTAssertTrue(sameRecord(coordinator.pending, saved), "重投被拒：记录保留")
        XCTAssertEqual(calls.value, 6)
        XCTAssertEqual(recorded.value, 0)
    }

    // 协调器映射：fake Create 结果————受理落账一次且清记录；413 拒绝不落账；网络未知保存同一对象。
    func testCoordinatorAcceptedTooLargeUnknown() async throws {
        let coordinator = wiredCoordinator()
        let recorded = AcceptanceBox(0)
        let calls = AcceptanceBox(0)
        let script = AcceptanceBox<[(Int) async throws -> IssueTaskCreated]>([])
        coordinator.epoch = { 1 }
        coordinator.record = { _, _, _, _, _ in recorded.value += 1; return true }
        coordinator.create = { _ in
            calls.value += 1
            return try await script.value[calls.value - 1](calls.value)
        }
        let req = request("00000000-0000-4000-8000-0000000000ff")
        script.value = [
            { _ in try self.created(accepted: true, eventKey: "api:d:u") },
            { _ in throw IssueTaskError.http(status: 413, code: "prompt_too_large", reason: nil, holderLabel: nil) },
            { _ in throw URLError(.networkConnectionLost) },
        ]
        let accepted = await coordinator.submit(req, summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(accepted, .accepted(eventKey: "api:d:u", epoch: 1))
        XCTAssertEqual(recorded.value, 1, "受理落账一次")
        XCTAssertNil(coordinator.pending)

        let tooLarge = await coordinator.submit(req, summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        if case .refused = tooLarge {} else { XCTFail("413 为明确拒绝") }
        XCTAssertEqual(recorded.value, 1, "413 不落账")

        let unknown = await coordinator.submit(req, summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(unknown, .unknown)
        XCTAssertEqual(try XCTUnwrap(coordinator.pending).record.request, req, "未知结果保存同一请求")
        XCTAssertEqual(calls.value, 3)
    }

    // O1-186 第 3 项：重投前置更新失败（目录同步失败）时零 POST；第 5 项：v2 关闭时重投在标记前即拒绝，槽不变、零 Create。
    func testReplayGatesRunBeforeAnyCreate() async throws {
        let backend = FailingDirectoryBackend()
        let slots = IssuePendingSlots(backend: backend)
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        let c = wiredCoordinator()
        c.slots = slots
        c.epoch = { 1 }
        let calls = AcceptanceBox(0)
        c.create = { _ in calls.value += 1; throw URLError(.timedOut) }
        let req = request("00000000-0000-4000-8000-0000000000c9")
        _ = await c.submit(req, summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(calls.value, 1)
        let saved = try XCTUnwrap(c.pending)

        // 第 3 项：标记的写入失败（目录同步失败）→ 重投零 Create。
        backend.failSync = true
        let syncFailed = await c.replay(saved, startedEpoch: 1, alive: { true })
        XCTAssertEqual(syncFailed, .noRequest)
        XCTAssertEqual(calls.value, 1, "目录同步失败：重投零 Create")

        // 第 5 项：v2 关闭时，即使是已保存的 v2 记录，也在标记之前拒绝。
        backend.failSync = false
        let v2 = IssueTaskRequest(targetId: "t1", destinationVersion: "dv", source: .manual(title: "T", description: "D", referenceUrl: nil),
                                  instructions: "x", ackClosed: false, clientMsgId: "00000000-0000-4000-8000-0000000000c8", textDigest: "digest", templateVersion: 1)
        let kit = try XCTUnwrap(IssueTaskPendingRecord.make(bridgeScope: "bridge-a", deviceId: "dev-1", draftId: nil, createdAt: 1, request: v2))
        let v2Env = IssuePendingEnvelope(record: kit, summary: "s", targetId: "t1")
        XCTAssertTrue(try slots.clear(expecting: IssuePendingExpectation(saved), for: key), "先清掉前面的记录")
        XCTAssertTrue(try slots.reserve(v2Env, for: key))
        let before = slots.state(for: key)
        let v2Outcome = await c.replay(v2Env, startedEpoch: 1, alive: { true })
        XCTAssertEqual(v2Outcome, .blocked(IssueTaskDispatchCopy.v2CreateDisabled))
        XCTAssertEqual(slots.state(for: key), before, "v2 关闭时槽内容不变")
        XCTAssertEqual(calls.value, 1, "零 Create")
    }
}

/// 内存后端包装：可注入写入失败，用于验证重投的前置更新失败零 POST。
final class FailingDirectoryBackend: IssuePendingSlotBackend {
    let memory = MemoryIssuePendingSlotBackend()
    var failSync = false

    func read(_ key: IssuePendingSlotKey) -> IssuePendingSlotRead { memory.read(key) }

    func write(_ data: Data?, for key: IssuePendingSlotKey) throws {
        if failSync { throw PrivateFile.Failure.io("dir_sync") }
        try memory.write(data, for: key)
    }
}
