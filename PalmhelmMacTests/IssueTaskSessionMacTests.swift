import XCTest
import PalmhelmKit
@testable import PalmhelmMac

// M5 R5 V1–V3：待核对记录由槽持有，关闭 sheet、换连接、换 Bridge 的语义。
// 用两个协调器共享同一内存槽模拟「关闭后重开」；绑定与 epoch 由可变盒子控制。
@MainActor
final class IssueTaskSessionMacTests: XCTestCase {
    private func request(_ id: String) -> IssueTaskRequest {
        IssueTaskRequest(targetId: "t1", destinationVersion: "dv", source: .manual(title: "T", description: "D", referenceUrl: nil),
                         instructions: "x", ackClosed: false, clientMsgId: id, textDigest: "digest")
    }

    private func record(bridge: String, device: String) throws -> IssuePendingEnvelope {
        let kit = try XCTUnwrap(IssueTaskPendingRecord.make(bridgeScope: bridge, deviceId: device, draftId: nil, createdAt: 1,
                                                            request: request("00000000-0000-4000-8000-0000000000a9")))
        return IssuePendingEnvelope(record: kit, summary: "[任务] x", targetId: "t1")
    }

    private func created(_ eventKey: String = "api:d:u") throws -> IssueTaskCreated {
        try JSONDecoder().decode(IssueTaskCreated.self, from: Data("{\"accepted\":true,\"eventKey\":\"\(eventKey)\"}".utf8))
    }

    private func coordinator(_ slots: IssuePendingSlots, key: AcceptanceBox<IssuePendingSlotKey?>, epoch: AcceptanceBox<Int>,
                             calls: AcceptanceBox<[IssueTaskRequest]>, recorded: AcceptanceBox<Int>,
                             script: @escaping (IssueTaskRequest, Int) async throws -> IssueTaskCreated) -> IssueTaskSubmitCoordinator {
        let c = IssueTaskSubmitCoordinator()
        c.slots = slots
        c.slotKey = { key.value }
        c.epoch = { epoch.value }
        c.record = { _, _, _, _, _ in recorded.value += 1; return true }
        c.create = { req in
            calls.value.append(req)
            return try await script(req, calls.value.count)
        }
        return c
    }

    // V1：首发得到未知 → 关闭 sheet（丢弃协调器）→ 重开读到同一槽：显示待核对；新草稿（新 UUID）零 Create；原样重投是原 UUID。
    func testReopenAfterCloseShowsPendingAndBlocksNewCreate() async throws {
        let slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        let key = AcceptanceBox<IssuePendingSlotKey?>(IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1"))
        let epoch = AcceptanceBox(1)
        let calls = AcceptanceBox<[IssueTaskRequest]>([])
        let recorded = AcceptanceBox(0)
        let first = coordinator(slots, key: key, epoch: epoch, calls: calls, recorded: recorded) { _, _ in throw URLError(.timedOut) }
        let original = request("00000000-0000-4000-8000-0000000000c1")
        let outcome = await first.submit(original, summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(outcome, .unknown)

        // 关闭 sheet：只丢弃协调器，槽仍在。重开：新协调器读到待核对记录。
        let reopened = coordinator(slots, key: key, epoch: epoch, calls: calls, recorded: recorded) { _, _ in try self.created() }
        reopened.refreshPending()
        let pending = try XCTUnwrap(reopened.pending)
        XCTAssertEqual(pending.record.request.clientMsgId, original.clientMsgId, "显示的是原请求")

        // 新草稿（新 UUID）不能新建：槽已占用，零 Create。
        let fresh = await reopened.submit(request("00000000-0000-4000-8000-0000000000c2"), summary: "s2", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(fresh, .noRequest)
        XCTAssertEqual(calls.value.count, 1, "新草稿零 Create")

        // 原样重投：原 UUID。
        let replayed = await reopened.replay(pending, startedEpoch: 1, alive: { true })
        XCTAssertEqual(replayed, .accepted(eventKey: "api:d:u", epoch: 1))
        XCTAssertEqual(calls.value.count, 2)
        XCTAssertEqual(calls.value.last?.clientMsgId, original.clientMsgId, "重投是原 UUID")
        XCTAssertNil(reopened.pending, "受理后清除")
        XCTAssertEqual(recorded.value, 1, "只落账一次")
    }

    // V2：发出后连接 epoch 改变（D1），随后同一 Bridge 的新 epoch 重新认证：待核对仍在，原样重投受理一次。
    func testConnectionChangeKeepsPendingForSameBridge() async throws {
        let slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        let key = AcceptanceBox<IssuePendingSlotKey?>(IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1"))
        let epoch = AcceptanceBox(1)
        let calls = AcceptanceBox<[IssueTaskRequest]>([])
        let recorded = AcceptanceBox(0)
        let first = coordinator(slots, key: key, epoch: epoch, calls: calls, recorded: recorded) { _, _ in
            epoch.value = 2   // 请求已发出，随后连接换了 epoch
            return try self.created()
        }
        let original = request("00000000-0000-4000-8000-0000000000d1")
        let outcome = await first.submit(original, summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(outcome, .unknown, "D1：连接已变，结果按未知保留")

        let reopened = coordinator(slots, key: key, epoch: epoch, calls: calls, recorded: recorded) { _, _ in try self.created() }
        reopened.refreshPending()
        let pending = try XCTUnwrap(reopened.pending)
        let replayed = await reopened.replay(pending, startedEpoch: 2, alive: { true })
        XCTAssertEqual(replayed, .accepted(eventKey: "api:d:u", epoch: 2))
        XCTAssertEqual(calls.value.last?.clientMsgId, original.clientMsgId)
        XCTAssertEqual(recorded.value, 1, "受理只落账一次")
    }

    // V3：记录只能重投到创建它的 Bridge：切到 B 看不到、不能重投（零 POST）；在 B 上的新提交不影响 A 的槽；切回 A 原样重投。
    func testPendingNeverReplaysToAnotherBridge() async throws {
        let slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        let keyA = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        let keyB = IssuePendingSlotKey(bridgeScope: "bridge-b", deviceId: "dev-1")
        let key = AcceptanceBox<IssuePendingSlotKey?>(keyA)
        let epoch = AcceptanceBox(1)
        let callsA = AcceptanceBox<[IssueTaskRequest]>([])
        let callsB = AcceptanceBox<[IssueTaskRequest]>([])
        let recorded = AcceptanceBox(0)
        let onA = coordinator(slots, key: key, epoch: epoch, calls: callsA, recorded: recorded) { _, _ in throw URLError(.timedOut) }
        let original = request("00000000-0000-4000-8000-0000000000e1")
        _ = await onA.submit(original, summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        let saved = try XCTUnwrap(onA.pending)

        // 切到 B：投影为空，用 A 的记录重投零 POST。
        key.value = keyB
        let onB = coordinator(slots, key: key, epoch: epoch, calls: callsB, recorded: recorded) { _, _ in try self.created("api:b:u") }
        onB.refreshPending()
        XCTAssertNil(onB.pending, "B 上看不到 A 的记录")
        let crossReplay = await onB.replay(saved, startedEpoch: 1, alive: { true })
        XCTAssertEqual(crossReplay, .noRequest)
        XCTAssertEqual(callsB.value.count, 0, "零 POST 到 B")

        // 在 B 上新提交：新 UUID 进入 B 的槽，A 的槽不变。
        let bNew = request("00000000-0000-4000-8000-0000000000e2")
        let bOutcome = await onB.submit(bNew, summary: "b", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(bOutcome, .accepted(eventKey: "api:b:u", epoch: 1))
        XCTAssertEqual(slots.state(for: keyA), .pending(saved), "A 的槽不变")

        // 切回 A：投影恢复为原记录，原样重投是原 UUID，A 上 1 次 POST。
        key.value = keyA
        let backOnA = coordinator(slots, key: key, epoch: epoch, calls: callsA, recorded: recorded) { _, _ in try self.created() }
        backOnA.refreshPending()
        let restored = try XCTUnwrap(backOnA.pending)
        let replayed = await backOnA.replay(restored, startedEpoch: 1, alive: { true })
        XCTAssertEqual(replayed, .accepted(eventKey: "api:d:u", epoch: 1))
        XCTAssertEqual(callsA.value.count, 2, "A 上原请求 1 次重投（首次 1 次 + 重投 1 次）")
        XCTAssertEqual(callsA.value.last?.clientMsgId, original.clientMsgId)
    }

    // W1：没有 bundle ID 时 fail closed：读取失败、写入拒绝，不回落到正式 bundle ID。
    func testMissingBundleIdentifierFailsClosed() {
        let backend = MacSession.makeIssuePendingBackend(bundleId: nil)
        let slots = IssuePendingSlots(backend: backend)
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        XCTAssertEqual(slots.state(for: key), .unreadable)
        XCTAssertFalse((try? slots.reserve(try record(bridge: "bridge-a", device: "dev-1"), for: key)) ?? true, "不能新建")
    }

    // W2：重投的写入失败即零 POST；本机拦截在标记之前，记录不改动。
    func testReplayWriteFailureIsZeroPostAndBlockedLeavesRecordUnmarked() async throws {
        let backend = FailingWriteBackend()
        let slots = IssuePendingSlots(backend: backend)
        let calls = AcceptanceBox<[IssueTaskRequest]>([])
        let blocker = AcceptanceBox<String?>(nil)
        let recorded = AcceptanceBox(0)
        let c = IssueTaskSubmitCoordinator()
        c.slots = slots
        c.slotKey = { IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1") }
        c.epoch = { 1 }
        c.blocker = { blocker.value }
        c.record = { _, _, _, _, _ in recorded.value += 1; return true }
        c.create = { req in
            calls.value.append(req)
            throw URLError(.timedOut)
        }
        let req = request("00000000-0000-4000-8000-0000000000f1")
        let first = await c.submit(req, summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(first, .unknown)
        let saved = try XCTUnwrap(c.pending)

        // 本机拦截：零请求，记录不被标记。
        blocker.value = "勿扰中"
        let blocked = await c.replay(saved, startedEpoch: 1, alive: { true })
        XCTAssertEqual(blocked, .blocked("勿扰中"))
        XCTAssertNil(c.pending?.record.lastOutcome, "被拦截时不改动记录")
        XCTAssertEqual(calls.value.count, 1)

        // 标记落盘失败：零 POST。
        blocker.value = nil
        backend.failWrites = true
        let failed = await c.replay(saved, startedEpoch: 1, alive: { true })
        XCTAssertEqual(failed, .noRequest)
        XCTAssertEqual(calls.value.count, 1, "写入失败零 POST")
    }

    // O1-106：v2 请求在开关关闭时在预留之前被拒：不写记录、不发请求。
    func testV2RequestRefusedBeforeReserve() async throws {
        let backend = MemoryIssuePendingSlotBackend()
        let slots = IssuePendingSlots(backend: backend)
        let calls = AcceptanceBox(0)
        let c = IssueTaskSubmitCoordinator()
        c.slots = slots
        c.slotKey = { IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1") }
        c.epoch = { 1 }
        c.create = { _ in calls.value += 1; throw URLError(.timedOut) }
        let v2 = IssueTaskRequest(targetId: "t1", destinationVersion: "dv", source: .manual(title: "T", description: "D", referenceUrl: nil),
                                  instructions: "x", ackClosed: false, clientMsgId: "00000000-0000-4000-8000-0000000000f2", textDigest: "digest", templateVersion: 1)
        let outcome = await c.submit(v2, summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(outcome, .blocked(IssueTaskDispatchCopy.v2CreateDisabled))
        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(slots.state(for: IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")), .empty, "没有预留记录")
    }

    // O1-106：lost 与 unreadable 保留完整状态；lost 只能在确认后清除。
    func testLostAndUnreadableKeepStateAndClearLostNeedsConfirmation() async throws {
        let backend = MemoryIssuePendingSlotBackend()
        let slots = IssuePendingSlots(backend: backend)
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        try backend.write(try record(bridge: "bridge-z", device: "dev-1").encoded(), for: key)
        let c = IssueTaskSubmitCoordinator()
        c.slots = slots
        c.slotKey = { key }
        c.epoch = { 1 }
        c.refreshPending()
        XCTAssertEqual(c.slotState, .lost, "lost 不投影成 nil")
        let fingerprint = try XCTUnwrap(slots.lostFingerprint(for: key))
        XCTAssertFalse(c.clearLost(fingerprint: "其他字节", expecting: key, startedEpoch: 1), "指纹不符不清除")
        XCTAssertTrue(c.clearLost(fingerprint: fingerprint, expecting: key, startedEpoch: 1))
        XCTAssertEqual(c.slotState, .empty)

        backend.markUnreadable(key)
        c.refreshPending()
        XCTAssertEqual(c.slotState, .unreadable, "unreadable 保留状态")
        XCTAssertFalse(c.clearLost(fingerprint: fingerprint, expecting: key, startedEpoch: 1), "unreadable 不能清除")
    }
    // O1-188 第 4 项：两个 sheet（两个协调器共享会话的单飞）同槽重投只发 1 次。
    func testTwoSheetsReplayingSameSlotSendOnce() async throws {
        let slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        let flight = IssuePendingWriteFlight()
        let calls = AcceptanceBox(0)
        let gate = AcceptanceGate()
        let keyBox = AcceptanceBox<IssuePendingSlotKey?>(key)
        let epoch = AcceptanceBox(1)
        let first = coordinator(slots, key: keyBox, epoch: epoch, calls: AcceptanceBox([]), recorded: AcceptanceBox(0)) { _, _ in throw URLError(.timedOut) }
        first.writeFlight = flight
        _ = await first.submit(request("00000000-0000-4000-8000-0000000000d7"), summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        let saved = try XCTUnwrap(first.pending)

        let sheetB = coordinator(slots, key: keyBox, epoch: epoch, calls: AcceptanceBox([]), recorded: AcceptanceBox(0)) { _, _ in
            calls.value += 1
            await gate.wait()
            return try self.created()
        }
        sheetB.writeFlight = flight
        let sheetA = coordinator(slots, key: keyBox, epoch: epoch, calls: AcceptanceBox([]), recorded: AcceptanceBox(0)) { _, _ in
            calls.value += 1
            return try self.created()
        }
        sheetA.writeFlight = flight
        sheetA.refreshPending()

        let inFlight = Task { @MainActor in await sheetB.replay(saved, startedEpoch: 1, alive: { true }) }
        var spins = 0
        while calls.value == 0 && spins < 2000 {
            await Task.yield()
            spins += 1
        }
        let second: IssueTaskSubmitCoordinator.Outcome = await sheetA.replay(saved, startedEpoch: 1, alive: { true })
        XCTAssertEqual(second, .noRequest, "同槽已有在途写入：另一个 sheet 零请求")
        XCTAssertEqual(calls.value, 1, "同槽重投只发一次")
        await gate.release()
        _ = await inFlight.value
    }

    // O1-188 第 4 项：放弃执行时记录已变（身份不符）则零清除。
    func testDiscardRefusesWhenRecordChangedSinceFrozen() async throws {
        let slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        let keyBox = AcceptanceBox<IssuePendingSlotKey?>(key)
        let c = coordinator(slots, key: keyBox, epoch: AcceptanceBox(1), calls: AcceptanceBox([]), recorded: AcceptanceBox(0)) { _, _ in
            throw IssueTaskError.http(status: 403, code: "read_only", reason: nil, holderLabel: nil)
        }
        let base = try envelope("00000000-0000-4000-8000-0000000000da")
        XCTAssertTrue(try slots.reserve(base, for: key))
        c.refreshPending()
        let frozenSnapshot = try XCTUnwrap(c.pending)
        let refused = await c.replay(frozenSnapshot, startedEpoch: 1, alive: { true })
        if case .refused = refused {} else { XCTFail("403 应为明确拒绝") }
        let frozen = try XCTUnwrap(c.pending)
        XCTAssertTrue(frozen.record.canDiscard)

        // 冻结之后记录被换成另一条（身份不同）：放弃零清除。
        let other = try envelope("00000000-0000-4000-8000-0000000000db")
        XCTAssertTrue(try slots.clear(expecting: IssuePendingExpectation(frozen), for: key))
        XCTAssertTrue(try slots.reserve(other, for: key))
        XCTAssertFalse(c.discard(frozenKey: key, expecting: IssuePendingExpectation(frozen)), "记录已变：零清除")
        XCTAssertEqual(slots.state(for: key), .pending(other), "新记录保留")
    }

    // 前置（A1 #1/#2）：只计「可控 → 不可控」，A→B→A 能被计数识别。
    func testControlRevocationCountsOnlyControlToReadOnly() throws {
        let s = MacSession()
        s.connectionModeProvider = { .remote }
        let control = try JSONDecoder().decode(DeviceInfo.self, from: Data(#"{"id":"d1","name":"Mac","paused":false,"permission":"control"}"#.utf8))
        let readOnly = try JSONDecoder().decode(DeviceInfo.self, from: Data(#"{"id":"d1","name":"Mac","paused":false,"permission":"readonly"}"#.utf8))
        s.link = .connected
        s.device = control
        XCTAssertEqual(s.controlRevocations, 0)
        s.device = readOnly
        XCTAssertEqual(s.controlRevocations, 1, "可控 → 只读 计一次")
        s.device = readOnly
        XCTAssertEqual(s.controlRevocations, 1, "只读 → 只读 不变")
        s.device = control
        XCTAssertEqual(s.controlRevocations, 1, "只读 → 可控 不计")
        s.link = .offline(LText("断开"))
        XCTAssertEqual(s.controlRevocations, 2, "连接断开导致不可控：计一次")
    }

    // A1 #2：首次确认在 reserve 之前、POST 之前复核草稿证据；重投只看槽与门禁。
    func testSourceRevokedAfterClickMakesNoReserveNoCreate() async throws {
        let slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        let key = AcceptanceBox<IssuePendingSlotKey?>(IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1"))
        let epoch = AcceptanceBox(1)
        let calls = AcceptanceBox<[IssueTaskRequest]>([])
        let recorded = AcceptanceBox(0)
        let c = coordinator(slots, key: key, epoch: epoch, calls: calls, recorded: recorded) { _, _ in try self.created() }
        let outcome = await c.submit(request("00000000-0000-4000-8000-0000000000e1"), summary: "s", targetId: "t1",
                                     startedEpoch: 1, alive: { true }, stillCurrent: { false })
        XCTAssertEqual(outcome, .noRequest)
        XCTAssertEqual(calls.value.count, 0)
        XCTAssertEqual(c.slotState, .empty)
    }

    func testControlRoundTripAfterClickMakesNoCreate() async throws {
        let s = MacSession()
        s.connectionModeProvider = { .remote }
        let control = try JSONDecoder().decode(DeviceInfo.self, from: Data(#"{"id":"d1","name":"Mac","paused":false,"permission":"control"}"#.utf8))
        let readOnly = try JSONDecoder().decode(DeviceInfo.self, from: Data(#"{"id":"d1","name":"Mac","paused":false,"permission":"readonly"}"#.utf8))
        s.link = .connected
        s.device = control
        let frozen = s.controlRevocations
        s.device = readOnly
        s.device = control
        XCTAssertEqual(s.controlRevocations, frozen + 1, "可控 → 只读 → 可控：撤权计数已推进")
        let slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        let key = AcceptanceBox<IssuePendingSlotKey?>(IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1"))
        let epoch = AcceptanceBox(1)
        let calls = AcceptanceBox<[IssueTaskRequest]>([])
        let recorded = AcceptanceBox(0)
        let c = coordinator(slots, key: key, epoch: epoch, calls: calls, recorded: recorded) { _, _ in try self.created() }
        let outcome = await c.submit(request("00000000-0000-4000-8000-0000000000e2"), summary: "s", targetId: "t1",
                                     startedEpoch: 1, alive: { true }, stillCurrent: { s.controlRevocations == frozen })
        XCTAssertEqual(outcome, .noRequest)
        XCTAssertEqual(calls.value.count, 0)
        XCTAssertEqual(c.slotState, .empty)
    }

    func testEvidenceLostBetweenReserveAndSendClearsSlot() async throws {
        let slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        let key = AcceptanceBox<IssuePendingSlotKey?>(IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1"))
        let epoch = AcceptanceBox(1)
        let calls = AcceptanceBox<[IssueTaskRequest]>([])
        let recorded = AcceptanceBox(0)
        let c = coordinator(slots, key: key, epoch: epoch, calls: calls, recorded: recorded) { _, _ in try self.created() }
        // 第 1 次：顶部；第 2 次：reserve 之前；第 3 次：POST 之前（此时已预留）。
        let checks = AcceptanceBox(0)
        let outcome = await c.submit(request("00000000-0000-4000-8000-0000000000e3"), summary: "s", targetId: "t1",
                                     startedEpoch: 1, alive: { true }, stillCurrent: { checks.value += 1; return checks.value < 3 })
        XCTAssertEqual(outcome, .noRequest)
        XCTAssertEqual(checks.value, 3)
        XCTAssertEqual(calls.value.count, 0)
        XCTAssertEqual(c.slotState, .empty, "预留后证据失效：确定零发送，预留已清除")
    }

    func testReplayIgnoresDraftEvidence() async throws {
        let slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        let key = AcceptanceBox<IssuePendingSlotKey?>(IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1"))
        let epoch = AcceptanceBox(1)
        let calls = AcceptanceBox<[IssueTaskRequest]>([])
        let recorded = AcceptanceBox(0)
        let c = coordinator(slots, key: key, epoch: epoch, calls: calls, recorded: recorded) { _, n in
            if n == 1 { throw URLError(.timedOut) }
            return try self.created()
        }
        let original = request("00000000-0000-4000-8000-0000000000e4")
        let first = await c.submit(original, summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(first, .unknown)
        let saved = try XCTUnwrap(c.pending)
        // 草稿证据已经失效（这里没有任何参数可传入）：重投仍只看槽与门禁，用原 UUID 发出。
        let outcome = await c.replay(saved, startedEpoch: 1, alive: { true })
        XCTAssertEqual(outcome, .accepted(eventKey: "api:d:u", epoch: 1))
        XCTAssertEqual(calls.value.count, 2)
        XCTAssertEqual(calls.value.last?.clientMsgId, original.clientMsgId)
    }

    // A1 #3：文件后端的目录同步失败时，预留与重投标记都零 POST。
    func testReserveDirSyncFailureMakesZeroCreate() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("w2-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ok = AcceptanceBox(false)
        let slots = IssuePendingSlots(backend: FileIssuePendingSlotBackend(root: root, syncDirectory: { _ in ok.value }))
        let key = AcceptanceBox<IssuePendingSlotKey?>(IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1"))
        let calls = AcceptanceBox<[IssueTaskRequest]>([])
        let recorded = AcceptanceBox(0)
        let c = coordinator(slots, key: key, epoch: AcceptanceBox(1), calls: calls, recorded: recorded) { _, _ in try self.created() }
        let outcome = await c.submit(request("00000000-0000-4000-8000-0000000000e5"), summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(outcome, .noRequest)
        XCTAssertEqual(calls.value.count, 0)
        XCTAssertEqual(c.slotState, .empty)
    }

    func testReplayMarkDirSyncFailureMakesZeroCreate() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("w2-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ok = AcceptanceBox(true)
        let slots = IssuePendingSlots(backend: FileIssuePendingSlotBackend(root: root, syncDirectory: { _ in ok.value }))
        let key = AcceptanceBox<IssuePendingSlotKey?>(IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1"))
        let calls = AcceptanceBox<[IssueTaskRequest]>([])
        let recorded = AcceptanceBox(0)
        let c = coordinator(slots, key: key, epoch: AcceptanceBox(1), calls: calls, recorded: recorded) { _, _ in throw URLError(.timedOut) }
        let first = await c.submit(request("00000000-0000-4000-8000-0000000000e6"), summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(first, .unknown)
        let saved = try XCTUnwrap(c.pending)
        ok.value = false
        let outcome = await c.replay(saved, startedEpoch: 1, alive: { true })
        XCTAssertEqual(outcome, .noRequest)
        XCTAssertEqual(calls.value.count, 1, "标记 unknown 的写入失败：不得再 POST")
    }

    // A1 #4：确认框打开时的键是 A；执行时绑定已切到 B：放弃不改动 A，也不改动 B。
    func testDiscardAfterBridgeSwitchTouchesNothing() throws {
        let slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        let keyA = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        let keyB = IssuePendingSlotKey(bridgeScope: "bridge-b", deviceId: "dev-1")
        let bound = AcceptanceBox<IssuePendingSlotKey?>(keyB)
        let c = IssueTaskSubmitCoordinator()
        c.slots = slots
        c.slotKey = { bound.value }
        let recordA = try envelope("00000000-0000-4000-8000-0000000000dc")
        let recordB = try record(bridge: "bridge-b", device: "dev-1")
        XCTAssertTrue(try slots.reserve(recordA, for: keyA))
        XCTAssertTrue(try slots.reserve(recordB, for: keyB))
        XCTAssertFalse(c.discard(frozenKey: keyA, expecting: IssuePendingExpectation(recordA)), "绑定已是 B：零清除")
        XCTAssertEqual(slots.state(for: keyA), .pending(recordA))
        XCTAssertEqual(slots.state(for: keyB), .pending(recordB))
    }

    // F4a：两个协调器都从同一个会话取单飞（与 sheet 接线一致）：会话上一条在途时，另一条零请求。
    func testSessionFlightSharedAcrossSheets() async throws {
        let s = MacSession()
        let slots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
        let key = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        let keyBox = AcceptanceBox<IssuePendingSlotKey?>(key)
        let calls = AcceptanceBox<[IssueTaskRequest]>([])
        let recorded = AcceptanceBox(0)
        let first = coordinator(slots, key: keyBox, epoch: AcceptanceBox(1), calls: calls, recorded: recorded) { _, _ in throw URLError(.timedOut) }
        first.writeFlight = s.issuePendingWriteFlight
        let firstOutcome = await first.submit(request("00000000-0000-4000-8000-0000000000e7"), summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(firstOutcome, .unknown)
        let saved = try XCTUnwrap(first.pending)
        let reopened = coordinator(slots, key: keyBox, epoch: AcceptanceBox(1), calls: calls, recorded: recorded) { _, _ in try self.created() }
        reopened.writeFlight = s.issuePendingWriteFlight
        XCTAssertTrue(s.issuePendingWriteFlight.begin(key), "模拟第一条重投在途")
        let blocked = await reopened.replay(saved, startedEpoch: 1, alive: { true })
        XCTAssertEqual(blocked, .noRequest)
        XCTAssertEqual(calls.value.count, 1, "另一个 sheet 在途时不得再发")
        s.issuePendingWriteFlight.end(key)
        XCTAssertFalse(s.issuePendingWriteFlight.isBusy(key))
    }

    // F4b：lost 清除冻结的是 A 的键与指纹；确认框打开后绑定切到 B（也是 lost），B 不得被清除。
    func testClearLostBoundToShownSlot() throws {
        let backend = MemoryIssuePendingSlotBackend()
        let slots = IssuePendingSlots(backend: backend)
        let keyA = IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1")
        let keyB = IssuePendingSlotKey(bridgeScope: "bridge-b", deviceId: "dev-1")
        try backend.write(try record(bridge: "bridge-z", device: "dev-1").encoded(), for: keyA)
        try backend.write(try record(bridge: "bridge-z", device: "dev-1").encoded(), for: keyB)
        let bound = AcceptanceBox<IssuePendingSlotKey?>(keyA)
        let c = IssueTaskSubmitCoordinator()
        c.slots = slots
        c.slotKey = { bound.value }
        c.epoch = { 1 }
        c.refreshPending()
        let fingerprintA = try XCTUnwrap(slots.lostFingerprint(for: keyA))
        bound.value = keyB
        XCTAssertFalse(c.clearLost(fingerprint: fingerprintA, expecting: keyA, startedEpoch: 1), "绑定已是 B：零清除")
        XCTAssertEqual(slots.state(for: keyB), .lost)
    }

    // F4c：预留写入已落盘但目录同步失败：可见的是本次记录，说明给不可读，不给「已被占用」。
    func testReserveSyncFailureAfterVisibleWriteShowsUnreadable() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("w2-f4c-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // 祖先链同步成功，只有写入后的根目录同步失败：rename 已可见。
        let slots = IssuePendingSlots(backend: FileIssuePendingSlotBackend(root: root, syncDirectory: { path in path != root.path }))
        let key = AcceptanceBox<IssuePendingSlotKey?>(IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1"))
        let calls = AcceptanceBox<[IssueTaskRequest]>([])
        let c = coordinator(slots, key: key, epoch: AcceptanceBox(1), calls: calls, recorded: AcceptanceBox(0)) { _, _ in try self.created() }
        let outcome = await c.submit(request("00000000-0000-4000-8000-0000000000e8"), summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(outcome, .noRequest)
        XCTAssertEqual(calls.value.count, 0)
        if case .pending = c.slotState {} else { XCTFail("rename 已可见，槽应为 pending") }
        XCTAssertEqual(c.notice, IssuePendingCopy.unreadable)
    }

    // A1-203 3：父目录链同步失败后，同一根的下一次预留仍重新同步；两次失败都零 Create，恢复后可提交。
    func testParentSyncFailureRepeatsUntilChainDurable() async throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("w2-chain-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("bundle", isDirectory: true)
        let ok = AcceptanceBox(false)
        let slots = IssuePendingSlots(backend: FileIssuePendingSlotBackend(root: root, syncDirectory: { _ in ok.value }))
        let key = AcceptanceBox<IssuePendingSlotKey?>(IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1"))
        let calls = AcceptanceBox<[IssueTaskRequest]>([])
        let c = coordinator(slots, key: key, epoch: AcceptanceBox(1), calls: calls, recorded: AcceptanceBox(0)) { _, _ in try self.created() }
        let first = await c.submit(request("00000000-0000-4000-8000-0000000000f7"), summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(first, .noRequest)
        let second = await c.submit(request("00000000-0000-4000-8000-0000000000f8"), summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(second, .noRequest)
        XCTAssertEqual(calls.value.count, 0, "两次父目录同步失败：零 Create")
        ok.value = true
        let third = await c.submit(request("00000000-0000-4000-8000-0000000000f9"), summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(third, .accepted(eventKey: "api:d:u", epoch: 1))
        XCTAssertEqual(calls.value.count, 1)
    }

    // A1-020：槽根被删除后重建，父目录同步失败而根同步成功：零 Create；恢复后提交成功。
    func testRecreatedRootRechecksAncestorChain() async throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("w2-rebuild-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("bundle", isDirectory: true)
        let parentOK = AcceptanceBox(true)
        let slots = IssuePendingSlots(backend: FileIssuePendingSlotBackend(root: root, syncDirectory: { path in path == root.path || parentOK.value }))
        let key = AcceptanceBox<IssuePendingSlotKey?>(IssuePendingSlotKey(bridgeScope: "bridge-a", deviceId: "dev-1"))
        let calls = AcceptanceBox<[IssueTaskRequest]>([])
        let c = coordinator(slots, key: key, epoch: AcceptanceBox(1), calls: calls, recorded: AcceptanceBox(0)) { _, _ in try self.created() }
        let first = await c.submit(request("00000000-0000-4000-8000-0000000000fa"), summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(first, .accepted(eventKey: "api:d:u", epoch: 1))
        XCTAssertEqual(c.slotState, .empty)
        try FileManager.default.removeItem(at: root)
        parentOK.value = false
        let blocked = await c.submit(request("00000000-0000-4000-8000-0000000000fb"), summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(blocked, .noRequest)
        XCTAssertEqual(calls.value.count, 1, "重建后父目录同步失败：不得 Create")
        parentOK.value = true
        let recovered = await c.submit(request("00000000-0000-4000-8000-0000000000fc"), summary: "s", targetId: "t1", startedEpoch: 1, alive: { true }, stillCurrent: { true })
        XCTAssertEqual(recovered, .accepted(eventKey: "api:d:u", epoch: 1))
        XCTAssertEqual(calls.value.count, 2)
    }

    private func envelope(_ msg: String) throws -> IssuePendingEnvelope {
        let request = IssueTaskRequest(targetId: "t1", destinationVersion: "dv", source: .manual(title: "T", description: "D", referenceUrl: nil),
                                       instructions: "x", ackClosed: false, clientMsgId: msg, textDigest: "digest")
        let kit = try XCTUnwrap(IssueTaskPendingRecord.make(bridgeScope: "bridge-a", deviceId: "dev-1", draftId: nil, createdAt: 1, request: request))
        return IssuePendingEnvelope(record: kit, summary: "[任务] x", targetId: "t1")
    }
}

/// 写入可被切换为失败的后端（W2 的零 POST 用例）。
final class FailingWriteBackend: IssuePendingSlotBackend {
    private let inner = MemoryIssuePendingSlotBackend()
    var failWrites = false

    func read(_ key: IssuePendingSlotKey) -> IssuePendingSlotRead { inner.read(key) }

    func write(_ data: Data?, for key: IssuePendingSlotKey) throws {
        if failWrites { throw PrivateFile.Failure.io("forced") }
        try inner.write(data, for: key)
    }
}
