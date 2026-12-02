import Foundation
import PalmhelmKit

// #21 S2（Mac）：派发的会话侧落点。门禁与普通发送同一函数（sendBlocker）；结果只在发起时的连接上落账（A1-187 R1/R2/R5）。
extension MacSession {
    /// 派发门禁：与普通发送相同（sendBlocker）。只在预览与确认发出之前复核；已受理的结果照常落账，之后不因门禁变化而撤回。
    func issueTaskBlocker() -> String? { sendBlocker() }

    /// 派发的传输：测试替身优先，否则是真实客户端。
    func issueTaskTransport() -> IssueTaskTransport? {
        if let override = issueTaskTransportOverride { return override() }
        return issueTaskClient()
    }

    /// 预览（经门禁）：门禁不过即抛出，不发出请求。
    func issueTaskPreviewChecked(_ request: IssueTaskRequest) async throws -> IssueTaskPreview {
        if let reason = issueTaskBlocker() { throw IssueTaskBlocked(reason: reason) }
        guard let transport = issueTaskTransport() else { throw IssueTaskBlocked(reason: String(localized: "还没有配对")) }
        return try await transport.issueTaskPreview(request)
    }

    /// 确认（经门禁）：在发出请求之前再复核一次，门禁变化即拒绝且零请求。
    func issueTaskCreateChecked(_ request: IssueTaskRequest) async throws -> IssueTaskCreated {
        // M4 §4 / M5：真实 v2 Create 受发布开关控制（默认关闭）。在门禁与传输之前按请求格式拒绝，覆盖 transport override 也不绕过（混合 v2 字段一律拒绝，不转换）。
        guard Self.allowsCreateFormat(request) else {
            throw IssueTaskBlocked(reason: IssueTaskDispatchCopy.v2CreateDisabled)
        }
        if let reason = issueTaskBlocker() { throw IssueTaskBlocked(reason: reason) }
        guard let transport = issueTaskTransport() else { throw IssueTaskBlocked(reason: String(localized: "还没有配对")) }
        return try await transport.issueTaskCreate(request)
    }

    /// 受理成功：沿用既有回显（Sent）与对账（eventKey），之后刷新状态。连接已变化则不落账，返回 false。
    @discardableResult
    func recordIssueAccepted(clientMsgId: String, summary: String, targetId: String, eventKey: String, epoch: Int) -> Bool {
        guard epoch == connectionEpoch, let id = UUID(uuidString: clientMsgId) else { return false }
        // 同一受理重复落账（同 UUID 或同 eventKey）只认完全一致的记录，不重复追加（M2 §4）。
        if let existing = sent.first(where: { $0.id == id || $0.eventKey == eventKey }) {
            return existing.id == id && existing.eventKey == eventKey && existing.targetId == targetId
        }
        sent.append(Sent(id: id, text: summary, at: Date(), afterSeq: history.last?.seq ?? 0, targetId: targetId,
                         anchorT: history.last?.t ?? Int(Date().timeIntervalSince1970 * 1000), eventKey: eventKey))
        Task { await refresh() }
        return true
    }
}

// M5 R1/R5：槽键只取已认证连接的 Bridge 标识与设备标识，两者都非空才有槽（不用 connectionId，它可能回落为 "local"）。
extension MacSession {
    /// 槽后端（O1-105/W1）：没有 bundle ID 或目录不可用时 fail closed，绝不回落到正式 bundle ID 或内存。
    static func makeIssuePendingBackend(bundleId: String?) -> IssuePendingSlotBackend {
        guard let bundleId, !bundleId.isEmpty,
              let root = try? FileIssuePendingSlotBackend.standardRoot(bundleId: bundleId) else {
            return UnavailableIssuePendingSlotBackend()
        }
        return FileIssuePendingSlotBackend(root: root)
    }

    /// v2 派发的发布开关（M5 裁决 4）：M5 与 I5 都合入并由 Owner 打开之前保持 false。
    static let v2CreateEnabled = false

    /// 请求格式门禁：v1 始终允许；带任一 v2 字段的请求只在开关打开时允许。
    static func allowsCreateFormat(_ request: IssueTaskRequest) -> Bool {
        let isV2 = request.templateVersion != nil || request.intent != nil || !request.comments.isEmpty || request.previewVersion != nil
        return !isV2 || v2CreateEnabled
    }

    var issuePendingSlotKey: IssuePendingSlotKey? {
        guard let bridge = state?.bridge?.id, !bridge.isEmpty, let device = device?.id, !device.isEmpty else { return nil }
        return IssuePendingSlotKey(bridgeScope: bridge, deviceId: device)
    }
}
