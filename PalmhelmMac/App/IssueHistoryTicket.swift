import Foundation
import PalmhelmKit

// M6 §5：历史查询票据。回包只有在连接、认证身份、viewerKey、来源快照、查询与修订都仍与发起时一致时才采纳（迟到的结果丢弃）。

struct IssueHistoryTicket: Equatable {
    let epoch: Int
    let bridgeId: String
    let deviceId: String
    let viewerKey: String?
    /// 来源快照签名：sourceId 与代次按排序拼接。来源集合或代次变化即失效。
    let sourceSignature: String
    let sourceId: String?
    let limit: Int
    /// 单调修订：重建 pager 会重置游标，因此每次重建都递增（§5）。
    let revision: Int

    /// 历史查询的 limit 固定在 1–50，默认 20（§5）。
    static func clampedLimit(_ value: Int) -> Int { min(max(value, 1), 50) }

    /// 来源快照签名：与顺序无关，代次缺失也参与比较。
    static func signature(_ sources: [IssueTaskSource]) -> String {
        sources.map { "\($0.sourceId)@\($0.generation ?? "-")" }.sorted().joined(separator: ",")
    }
}
