import Foundation
import PalmhelmKit

// M6 G4：重新打开的提示只在有本设备证据时出现：Issue 开放、领取卡为未领取、已加载的历史里有同一授权来源与编号、且该次派发仍在途或结果未明。
// 只用已加载的历史行，不发新查询，不从匿名或其他设备的历史推断。

enum IssueReopenNoteRule {
    static func matching(_ items: [IssueTaskHistoryItem], sourceId: String, number: Int) -> IssueTaskHistoryItem? {
        items.first { item in
            guard item.kind == .github, item.source?.sourceId == sourceId, item.source?.number == number else { return false }
            return inFlightOrUnknown(item.phase)
        }
    }

    static func shouldShow(issueOpen: Bool, card: IssueTaskClaimCard, items: [IssueTaskHistoryItem],
                           sourceId: String, number: Int) -> Bool {
        guard issueOpen, case .unclaimed = card else { return false }
        return matching(items, sourceId: sourceId, number: number) != nil
    }

    /// 在途或结果未明：非终态的出站阶段，以及 unknown。终态（完成、合并、撤回、拒绝、失败、过期）不算。
    static func inFlightOrUnknown(_ phase: IssueTaskHistoryPhase) -> Bool {
        switch phase {
        case let .outgoing(p):
            switch p {
            case .done, .merged, .withdrawn, .rejected, .failed, .expired: return false
            default: return true
            }
        case .unavailable:
            return false
        }
    }
}
