import Foundation
import PalmhelmKit

// M2 的窄状态判断：从派发 sheet 与线程视图里抽出，便于不启动视图直接单测（指南 §6）。

/// 提交单飞闸：同一时刻只允许一个受理请求在途。调用方在主 actor 上同步占用后才发起网络；已占用时返回 false，不发请求。
@MainActor
@Observable
final class IssueTaskSubmitGate {
    private(set) var busy = false

    func reserve() -> Bool {
        guard !busy else { return false }
        busy = true
        return true
    }

    func release() { busy = false }
}

/// 派发 sheet 的阶段标题焦点（M1–M3 §5）。
enum StageFocus: Hashable { case source, target, review, accepted }

/// v2 预览回包校验（M4 P2）：只对发出的是 v2 请求的情况做检查；v1 没有这些字段，照旧接受。
enum IssueTaskPreviewValidity {
    static func v2Matches(request: IssueTaskRequest, preview: IssueTaskPreview) -> Bool {
        guard request.templateVersion != nil else { return true }
        return preview.templateVersion == request.templateVersion
            && preview.intent == request.intent?.rawValue
            && preview.previewVersion?.isEmpty == false
            && !preview.textDigest.isEmpty
    }
}

/// 首次确认的冻结证据（A1 #2）：点击时记录；协调器在 reserve 之前与 POST 之前，都要求与当前值完全一致。
struct IssueConfirmTicket: Equatable {
    let epoch: Int
    let draftRevision: Int
    let previewDigest: String
    let previewVersion: String?
    let sourcesRevision: Int
    let appliedSourcesRevision: Int?
    /// 候选代次：目标所在快照中，这个目标的 destinationVersion（定向 Options 重读并换代时会变化）。
    let targetVersion: String?
    let controlRevocations: Int
}
