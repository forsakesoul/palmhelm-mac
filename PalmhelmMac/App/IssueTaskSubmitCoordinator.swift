import Foundation
import PalmhelmKit

// M1–M3 §4：派发确认与原样重投的唯一状态机（sheet 只做展示与按钮）。
// 门禁先于请求；结果未知时保存完整请求（同 UUID、同请求体）；明确拒绝的重投保留待核对记录；有效受理才清除并落账。
@MainActor
@Observable
final class IssueTaskSubmitCoordinator {
    enum Outcome: Equatable {
        /// 门禁拦截：零请求，待核对记录保留。
        case blocked(String)
        /// 有效受理（202 且带 eventKey）：已落账。
        case accepted(eventKey: String, epoch: Int)
        /// 410 receipt_expired：已受理但没有 eventKey，不落账（M4 R3）。
        case receiptExpired(epoch: Int)
        /// 结果未知：待核对记录已保存（或沿用同一对象）。
        case unknown
        /// 明确拒绝：首次派发清除待核对记录；原样重投保留。
        case refused(IssueTaskFailure)
        /// 身份不符、连接已变或页面已关闭（在点击与 Task 之间）：零请求。
        case noRequest
    }

    /// 待核对记录的投影（S4）：只在绑定变化、写入之后刷新；真实来源是 IssuePendingSlots。
    private(set) var pending: IssuePendingEnvelope?
    /// 槽的完整状态（O1-106）：lost 与 unreadable 不投影成 nil，界面据此给说明与 clearLost 入口。
    private(set) var slotState: IssuePendingSlotState = .empty
    /// 最近一次固定说明（门禁、未知、拒绝），界面原样显示。
    private(set) var notice: String?

    @ObservationIgnored var create: (IssueTaskRequest) async throws -> IssueTaskCreated = { _ in throw IssueTaskBlocked(reason: "unbound") }
    @ObservationIgnored var preview: (IssueTaskRequest) async throws -> IssueTaskPreview = { _ in throw IssueTaskBlocked(reason: "unbound") }
    @ObservationIgnored var blocker: () -> String? = { nil }
    @ObservationIgnored var epoch: () -> Int = { 0 }
    @ObservationIgnored var record: (String, String, String, String, Int) -> Bool = { _, _, _, _, _ in false }
    /// 槽存储与当前绑定（M5 R1/R5）：绑定缺失时不读不写，派发零请求。
    @ObservationIgnored var slots: IssuePendingSlots = IssuePendingSlots(backend: MemoryIssuePendingSlotBackend())
    @ObservationIgnored var slotKey: () -> IssuePendingSlotKey? = { nil }
    /// 同槽写入单飞（会话级，跨 sheet 共用）；测试可注入。
    @ObservationIgnored var writeFlight = IssuePendingWriteFlight()
    @ObservationIgnored var now: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }

    /// 从槽重读投影：绑定变化、sheet 出现、回到前台、写入之后调用（S4）。
    func refreshPending() {
        slotState = slots.state(for: slotKey())
        if case let .pending(envelope) = slotState { pending = envelope } else { pending = nil }
    }

    /// 用户确认「已检查」后清除 lost 槽（N1，A1 #4）：票据是打开确认框时冻结的指纹与代次；槽、绑定、代次任一变化都不清。
    @discardableResult
    func clearLost(fingerprint: String, expecting shown: IssuePendingSlotKey, startedEpoch: Int) -> Bool {
        guard shown == slotKey(), epoch() == startedEpoch, !writeFlight.isBusy(shown) else { return false }
        let cleared = (try? slots.clearLost(fingerprint: fingerprint, for: shown)) ?? false
        refreshPending()
        return cleared
    }

    /// 放弃（A1 #4）：键与身份取自打开确认框时的冻结值；执行时复核当前绑定、没有在途写入，以及权威记录当前的 canDiscard。
    @discardableResult
    func discard(frozenKey: IssuePendingSlotKey, expecting: IssuePendingExpectation) -> Bool {
        guard slotKey() == frozenKey, !writeFlight.isBusy(frozenKey),
              case let .pending(current) = slots.state(for: frozenKey),
              IssuePendingExpectation(current) == expecting, current.record.canDiscard else { refreshPending(); return false }
        let cleared = (try? slots.clear(expecting: expecting, for: frozenKey)) ?? false
        refreshPending()
        return cleared
    }

    /// 预览请求（P1 接缝）：调用方先做同步门禁；这里只负责发出一次并让迟到的回包经票据丢弃。
    func requestPreview(_ req: IssueTaskRequest, ticket: IssueTaskPreviewTicket, canControl: () -> Bool) async -> Result<IssueTaskPreview, Error>? {
        await ticket.perform(canControl: canControl) { try await preview(req) }
    }

    /// 首次确认：门禁通过后，先在槽里预留记录（发出之前持久化），再发请求（M5 R1 不变量 1）。
    func submit(_ req: IssueTaskRequest, summary: String, targetId: String, startedEpoch: Int, alive: () -> Bool,
                stillCurrent: () -> Bool) async -> Outcome {
        notice = nil
        // 调用方在点击时捕获的连接代次与页面存活、草稿证据：不一致则零请求（R1，A1 #2）。
        guard alive(), epoch() == startedEpoch, stillCurrent() else { return .noRequest }
        if let reason = blocker() {
            notice = reason
            return .blocked(reason)
        }
        // 请求格式门禁在预留之前（O1-106）：v2 在开关关闭时不写入记录、不发请求。
        guard MacSession.allowsCreateFormat(req) else {
            notice = IssueTaskDispatchCopy.v2CreateDisabled
            return .blocked(IssueTaskDispatchCopy.v2CreateDisabled)
        }
        guard let key = slotKey() else {
            notice = String(localized: "还没有配对")
            return .blocked(String(localized: "还没有配对"))
        }
        // 同槽已有在途写入（另一个 sheet 或同一个 sheet）：零请求。
        guard writeFlight.begin(key) else { return .noRequest }
        defer { writeFlight.end(key) }
        guard let kit = IssueTaskPendingRecord.make(bridgeScope: key.bridgeScope, deviceId: key.deviceId, draftId: nil, createdAt: now(), request: req) else {
            return .noRequest
        }
        let envelope = IssuePendingEnvelope(record: kit, summary: summary, targetId: targetId)
        // 预留前复核（A1 #2）：门禁与槽键之后、预留之前，草稿证据须仍与点击时一致。
        guard stillCurrent() else { return .noRequest }
        // 预留失败：零请求。按投影给出对应说明（占用、损坏、不可读）。
        guard (try? slots.reserve(envelope, for: key)) == true else {
            refreshPending()
            switch slotState {
            case let .pending(current) where IssuePendingExpectation(current) == IssuePendingExpectation(envelope):
                // 本次预留已落盘但目录同步失败：记录可见却是自己的，说明为不可读，不是「已被占用」（A1 F4c）。
                notice = IssuePendingCopy.unreadable
            case .pending: notice = IssuePendingCopy.occupied
            case .lost: notice = IssuePendingCopy.lost
            default: notice = IssuePendingCopy.unreadable
            }
            return .noRequest
        }
        refreshPending()
        return await perform(req, envelope: envelope, key: key, replay: false, startedEpoch: startedEpoch, beforeSend: stillCurrent)
    }

    /// 原样重投：只使用槽里保存的完整请求；槽与调用方的记录不符（CAS）或门禁拦截都零请求。
    func replay(_ expected: IssuePendingEnvelope, startedEpoch: Int, alive: () -> Bool) async -> Outcome {
        notice = nil
        guard alive(), epoch() == startedEpoch, let key = slotKey() else { return .noRequest }
        guard writeFlight.begin(key) else { return .noRequest }
        defer { writeFlight.end(key) }
        // CAS 按身份比对（clientMsgId + createdAt），不比较整条记录：重投结果会更新记录的 lastOutcome。
        guard case let .pending(current) = slots.state(for: key), IssuePendingExpectation(current) == IssuePendingExpectation(expected) else {
            refreshPending()
            return .noRequest
        }
        // 本机拦截在标记之前：记录不改动，「放弃」的可见性不受影响（O1-106 W2）。
        if let reason = blocker() {
            notice = reason
            return .blocked(reason)
        }
        // 请求格式门禁也在标记之前（O1-186 第 5 项）：v2 关闭时槽内容不变、零 Create。
        guard MacSession.allowsCreateFormat(expected.record.request) else {
            notice = IssueTaskDispatchCopy.v2CreateDisabled
            return .blocked(IssueTaskDispatchCopy.v2CreateDisabled)
        }
        // 先把最近一次结果记为 unknown 并落盘；写失败即零 POST。
        var kit = expected.record
        kit.record(.unknown)
        let marked = IssuePendingEnvelope(record: kit, summary: expected.summary, targetId: expected.targetId)
        guard (try? slots.update(marked, expecting: IssuePendingExpectation(expected), for: key)) == true else {
            refreshPending()
            notice = IssuePendingCopy.unreadable
            return .noRequest
        }
        refreshPending()
        // 发送前显式复核（A1-203 1）：自身 alive、epoch、原槽绑定与权威门禁；请求仍是原请求，不取当前草稿证据。
        let request = marked.record.request
        return await perform(request, envelope: marked, key: key, replay: true, startedEpoch: startedEpoch, beforeSend: {
            alive() && epoch() == startedEpoch && slotKey() == key && blocker() == nil && MacSession.allowsCreateFormat(request)
        })
    }

    /// 清除槽中与信封一致的记录（CAS）。写入失败时记录仍在，界面会显示待核对。
    private func clearSlot(_ envelope: IssuePendingEnvelope, key: IssuePendingSlotKey) {
        _ = try? slots.clear(expecting: IssuePendingExpectation(envelope), for: key)
        refreshPending()
    }

    /// 把最近一次重投的结果记入记录（决定「放弃」是否可见）；blocked 不记录。
    private func recordOutcome(_ envelope: IssuePendingEnvelope, _ outcome: IssueTaskSubmitOutcome, key: IssuePendingSlotKey) {
        var kit = envelope.record
        kit.record(outcome)
        let next = IssuePendingEnvelope(record: kit, summary: envelope.summary, targetId: envelope.targetId)
        _ = try? slots.update(next, expecting: IssuePendingExpectation(envelope), for: key)
        refreshPending()
    }

    private func perform(_ req: IssueTaskRequest, envelope: IssuePendingEnvelope, key: IssuePendingSlotKey, replay: Bool, startedEpoch: Int,
                         beforeSend: () -> Bool) async -> Outcome {
        let clientMsgId = req.clientMsgId ?? ""
        // 发出之前复核（A1 #2）：证据已变则零 POST；首次预留的记录清除（确定零发送）。
        guard beforeSend() else {
            if !replay { clearSlot(envelope, key: key) }
            notice = nil
            return .noRequest
        }
        let result: Result<IssueTaskCreated, Error>
        do { result = .success(try await create(req)) } catch { result = .failure(error) }
        // Kit：submitOutcome 直接给出 .blocked（确定零发送）与异常 202 的 .unknown。
        var outcome = IssueTaskFlow.submitOutcome(result)
        // D1：请求已发出、连接已变。结果属于原连接，按未知保存同一记录，只能原样重投。
        if epoch() != startedEpoch { outcome = .unknown }
        switch outcome {
        case let .accepted(eventKey):
            clearSlot(envelope, key: key)
            notice = nil
            _ = record(clientMsgId, envelope.summary, envelope.targetId, eventKey, startedEpoch)
            return .accepted(eventKey: eventKey, epoch: startedEpoch)
        case .acceptedReceiptExpired:
            // 410：已受理但没有 eventKey，不落账；记录清除（受理已确定）。
            clearSlot(envelope, key: key)
            notice = IssueTaskRules.errorCopy(.refused(code: "receipt_expired", recovery: .none))
            return .receiptExpired(epoch: startedEpoch)
        case .staleRejected:
            // 409 stale_request：确定陈旧，终态，回到重新预览。
            clearSlot(envelope, key: key)
            notice = IssueTaskRules.errorCopy(.refused(code: "stale_request", recovery: .repreview))
            return .refused(.refused(code: "stale_request", recovery: .repreview))
        case .unknown:
            // 未知或已发出但连接已变：记录已在发出前保存，原样保留（同 UUID、同请求体）。
            notice = String(localized: "网络结果未知，消息可能已发出。可以原样重投核对，不会产生第二条。")
            refreshPending()
            return .unknown
        case let .refused(code, recovery, holderLabel):
            if replay { recordOutcome(envelope, outcome, key: key) } else { clearSlot(envelope, key: key) }
            notice = code == "issue_claimed"
                ? IssueTaskRules.issueClaimedCopy(holderLabel: holderLabel)
                : IssueTaskRules.errorCopy(.refused(code: code, recovery: recovery))
            return .refused(.refused(code: code, recovery: recovery))
        case let .blocked(reason):
            // 本机门禁在发出之前拦下：确定零发送。首次预留的记录清除；重投则保留且不记录结果。
            if !replay { clearSlot(envelope, key: key) }
            notice = reason
            return .blocked(reason)
        case .legacyBridge:
            if replay { recordOutcome(envelope, outcome, key: key) } else { clearSlot(envelope, key: key) }
            notice = IssueTaskRules.errorCopy(.legacyBridge)
            return .refused(.legacyBridge)
        }
    }
}
