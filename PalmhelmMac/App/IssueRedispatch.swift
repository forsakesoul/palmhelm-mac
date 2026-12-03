import Foundation
import PalmhelmKit

// M6 §5 再派：只对当前可见的 GitHub 历史行开放。条件：Kit 的可再派条件、当前连通、M5 待核对槽为空、来源仍允许、并能给出新表单的起点。

enum IssueRedispatchRule {
    static func allowed(_ item: IssueTaskHistoryItem, control: Bool, paused: Bool, dispatchEnabled: Bool,
                        connected: Bool, slotState: IssuePendingSlotState, sourceAllowed: Bool, seedReady: Bool) -> Bool {
        guard item.kind == .github, let sourceId = item.source?.sourceId, !sourceId.isEmpty, item.source?.number != nil else { return false }
        guard sourceAllowed, connected, seedReady else { return false }
        guard IssueTaskHistoryActions.canRedispatch(item, control: control, paused: paused, dispatchEnabled: dispatchEnabled) else { return false }
        return slotState == .empty
    }
}
