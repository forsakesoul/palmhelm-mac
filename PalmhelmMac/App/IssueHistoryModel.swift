import Foundation
import PalmhelmKit

// M6 §5：历史分页模型。使用 Kit 的 IssueTaskPager；每次回包都与发起时的票据比对，不一致即丢弃（迟到结果不落地）。
// 游标只原样传递；nextCursor 为 nil 即末页；不按条数推测，不限制页数。

@MainActor
@Observable
final class IssueHistoryModel {
    private(set) var pager = IssueTaskPager<IssueTaskHistoryItem>(maxPages: Int.max)
    private(set) var ticket: IssueHistoryTicket?
    @ObservationIgnored private var revision = 0
    /// 在途回包的代数：作废在途回包时递增，行与票据保留（H2）。
    @ObservationIgnored private var generation = 0
    @ObservationIgnored var fetch: (IssueTaskHistoryQuery, String?) async throws -> IssueTaskHistoryPage = { _, _ in
        throw IssueTaskBlocked(reason: "unbound")
    }

    /// 首屏（或重建）：递增修订，清空旧行与游标，再取第一页。用户发起的首屏只允许一次自动恢复。
    func start(_ base: IssueHistoryTicket) async {
        await begin(base, recovered: false)
    }

    /// 关闭或换连接时复位（M6 R4）：清空行与票据，并作废在途回包。换连接与 sheet 关闭才用它。
    func reset() {
        revision += 1
        generation += 1
        ticket = nil
        pager = IssueTaskPager<IssueTaskHistoryItem>(maxPages: Int.max)
    }

    /// 关闭历史页（H2）：只作废在途回包，保留已加载的行与票据，供 G4 等只读证据使用。
    func invalidateInFlight() {
        generation += 1
    }

    /// 滚动到尾部时取下一页；同一筛选只允许一个在途请求（由 Kit 的 pager 保证）。
    func loadMore(for current: IssueHistoryTicket) async {
        guard ticket == current, let request = pager.next() else { return }
        await load(request, current, recovered: false)
    }

    /// 失败后的重试（H1）：重试原游标，只在票据仍是当前票据时发出一次请求。
    func retry(for current: IssueHistoryTicket) async {
        guard ticket == current, let request = pager.retry() else { return }
        await load(request, current, recovered: false)
    }

    private func begin(_ base: IssueHistoryTicket, recovered: Bool) async {
        revision += 1
        let t = IssueHistoryTicket(epoch: base.epoch, bridgeId: base.bridgeId, deviceId: base.deviceId, viewerKey: base.viewerKey,
                                   sourceSignature: base.sourceSignature, sourceId: base.sourceId, limit: base.limit, revision: revision)
        ticket = t
        let request = pager.start(key: IssueHistoryModel.key(t))
        await load(request, t, recovered: recovered)
    }

    private func load(_ request: IssueTaskPager<IssueTaskHistoryItem>.Request, _ t: IssueHistoryTicket, recovered: Bool) async {
        let started = generation
        do {
            let page = try await fetch(IssueHistoryModel.query(t), request.cursor)
            guard ticket == t, generation == started else { return }   // 迟到的回包：票据已变或已作废，丢弃
            // 游标不能与 manualOnly 页拼接：续页得到 manualOnly 时丢弃并重开一次首屏（§5）。
            if page.manualOnly == true, request.cursor != nil, !recovered {
                pager = IssueTaskPager<IssueTaskHistoryItem>(maxPages: Int.max)
                await begin(t, recovered: true)
                return
            }
            _ = pager.accept(page.items, hasMore: page.nextCursor != nil, nextCursor: page.nextCursor, for: request)
        } catch {
            guard ticket == t, generation == started else { return }
            switch IssueTaskHistoryRecovery.forError(error) {
            case .restartFirstPage where !recovered:
                // source_changed：清旧行与旧游标，从刷新后的同一筛选首屏只自动重开一次（§5）。
                pager = IssueTaskPager<IssueTaskHistoryItem>(maxPages: Int.max)
                await begin(t, recovered: true)
            case .clearSourceFilter where !recovered && t.sourceId != nil:
                // not_found：筛选确实在用时清掉筛选，回到无筛选首屏（同样只重开一次）。
                pager = IssueTaskPager<IssueTaskHistoryItem>(maxPages: Int.max)
                await begin(IssueHistoryTicket(epoch: t.epoch, bridgeId: t.bridgeId, deviceId: t.deviceId, viewerKey: t.viewerKey,
                                               sourceSignature: t.sourceSignature, sourceId: nil, limit: t.limit, revision: t.revision),
                            recovered: true)
            default:
                _ = pager.fail(IssueTaskReadFault.classify(error), for: request)
            }
        }
    }

    static func query(_ t: IssueHistoryTicket) -> IssueTaskHistoryQuery {
        IssueTaskHistoryQuery(limit: t.limit, sourceId: t.sourceId)
    }

    /// pager 的键：票据里能区分筛选与来源快照的部分（不是给用户看的文字）。
    static func key(_ t: IssueHistoryTicket) -> String {
        "\(t.sourceId ?? "")|\(t.limit)|\(t.sourceSignature)|\(t.revision)"
    }
}
