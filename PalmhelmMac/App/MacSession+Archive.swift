import Foundation
import PalmhelmKit

// 历史会话整理（#97）：Mac 侧只做接线——观察与判定、动作与历史分页都调用 Kit（ThreadArchiveStore / ArchiveRules / TargetHistoryPaging）。
// 整理记录只在本机；不在 Mac 复制任何规则。缺 Bridge ID 时不做任何持久整理。

/// 已归档的线程（离开目标栏后仍可在归档窗口找到）。
struct ArchivedThread: Identifiable, Equatable {
    let id: String // targetId
    let title: String
    let lastActivity: Int
    let reason: ArchiveReason
}

/// 远程整理接口（Kit 的 BridgeClient 实现；测试注入假传输）。
protocol ArchiveRemoteAPI: Sendable {
    func archive(ifNoneMatch: String?) async throws -> ArchiveFetch
    func archiveAct(targetId: String, action: ArchiveAction, baseRev: Int) async throws -> ArchiveActionOutcome
    func archiveImport(_ records: [ArchiveImportRecord]) async throws -> ArchiveImportResult
}
extension BridgeClient: ArchiveRemoteAPI {}

/// 目标栏的一次位置裁决：主列表、最近关闭、已归档。远程与本机模式只在记录来源上不同，位置都由 Kit 的 `ArchivePlacement.place` 决定。
struct RailPlacement {
    var main: [LensInput] = []
    var closed: [LensInput] = []
    /// 主列表里「离线但仍留着」的原因（Q4），按目标编号。
    var reasons: [String: String] = [:]
    var archived: [ArchivedThread] = []
}

extension MacSession {
    var archiveBridgeId: String? { state?.bridge?.id }

    private var archivePrefix: String { "\(archiveBridgeId ?? "")|" }

    func archiveKey(_ targetId: String) -> String {
        ThreadArchiveStore.key(bridgeId: archiveBridgeId, targetId: targetId)
    }

    /// 三态在线（R4）：登记表中的明确值；完整观察中不在表里为明确离线；其余为未知。
    func archiveOnline(_ targetId: String) -> Bool? {
        guard let s = state else { return nil }
        if let t = s.targets.first(where: { $0.id == targetId }) { return t.online }
        return s.observation?.complete == true ? false : nil
    }

    /// 保护工作的事实（R3）：与 Kit 同一口径，草稿取自 Session 的 composerDrafts。
    func archiveFacts(_ targetId: String) -> ArchiveWorkFacts {
        let cmds = commands.values.filter { $0.targetId == targetId }
        let listed = state?.targets.first { $0.id == targetId }
        return ArchiveWorkFacts(
            commandStates: cmds.map(\.state),
            pendingApprovals: listed.map { approvals(for: $0).count } ?? 0,
            unconfirmedSends: localSendsUnresolved(targetId),
            pendingSync: 0,
            hasDraft: !draft(targetId).isEmpty)
    }

    /// 本机发出、结果未定且还没有指令的消息数（F1）：读取本机发送记录，与 Kit 的同一判定。
    func localSendsUnresolved(_ targetId: String) -> Int {
        sent.filter { m in
            guard m.targetId == targetId else { return false }
            let hasCommand = m.eventKey.map { commands[$0] != nil } ?? false
            return ArchiveWorkFacts.localSendUnresolved(outgoingStatus(m).phase, hasCommand: hasCommand)
        }.count
    }

    /// 本机的整理证据：当前选中或当前路由的目标受保护。
    func archiveEvidence(_ targetId: String) -> ArchiveEvidence {
        ArchiveEvidence(online: archiveOnline(targetId), facts: archiveFacts(targetId), protected: isViewingProtected(targetId))
    }

    /// 「正在查看」保护的唯一口径（archiveEvidence 两处共用）。从最近关闭 / 已归档点开的目标不受保护（#304）。
    func isViewingProtected(_ id: String) -> Bool {
        id != openedFromArchive && (selectedTarget == id || selectedThread == id || state?.binding?.targetId == id)
    }

    /// 界面据此决定是否显示归档/删除：与 Kit 的判定同一口径。
    func canArchiveOrDelete(_ targetId: String) -> Bool {
        archiveBridgeId != nil && ArchiveRules.archiveManually(ArchiveRecord(), archiveEvidence(targetId)) != nil
    }

    /// 位置裁决。本机保护（正在查看 / 当前路由）只影响展示：它让「最近关闭 / 已归档」留在当前视图，直到用户离开（N2，I4）。
    static func archivePlacement(record: ArchiveRecord?, online: Bool?, protected: Bool, work: ArchiveWorkFacts) -> ArchivePlacement {
        let p = ArchivePlacement.place(
            record: record, online: online,
            bridgePending: ArchiveBridgePending(approvals: work.pendingApprovals, otherWork: work.commandStates.contains(where: ArchiveWorkFacts.unfinished)),
            localProtection: ArchiveLocalProtection(unconfirmedSend: work.unconfirmedSends > 0, draft: work.hasDraft))
        switch p {
        case .recentlyClosed, .archived: return protected ? .main(nil) : p
        default: return p
        }
    }

    /// 整理记录（远程模式取 Bridge 的、本机模式取本机的），按目标编号。
    private func archiveRecords() -> [String: ArchiveRecord] {
        var records: [String: ArchiveRecord] = [:]
        if remoteArchiveReady {
            for (id, r) in archiveRemote.records { records[id] = r.placementRecord }
        } else if archiveBridgeId != nil {
            for (key, r) in archive.all where key.hasPrefix(archivePrefix) { records[String(key.dropFirst(archivePrefix.count))] = r }
        }
        return records
    }

    /// 该目标有未删除的整理记录：它不在登记表里也仍显示在「最近关闭」/已归档里，选中它时 `fixSelection` 不能当成失效目标弹回。
    func hasLiveArchiveRecord(_ id: String) -> Bool {
        archiveRecords()[id].map { !$0.deleted } ?? false
    }

    /// 一次投影：已登记目标 + 整理记录里已不在登记表的历史目标，各自按 `ArchivePlacement` 落到主列表 / 最近关闭 / 已归档。
    func placeRail(facts f: RailFacts) -> RailPlacement {
        var out = RailPlacement()
        let targets = state?.targets ?? []
        let records = archiveRecords()
        func put(_ id: String, _ target: TargetSummary?, title: String, last: Int) {
            let ev = archiveEvidence(id, facts: f)
            switch Self.archivePlacement(record: records[id], online: ev.online, protected: ev.protected, work: archiveWork(id, facts: f)) {
            case .main(let reason):
                if let reason { out.reasons[id] = reason.text }
                if let t = target {
                    let m = marks.marks(markKey(id))
                    out.main.append(LensInput(key: id, target: t, title: title, lastActivity: last, pendingApprovals: f.pendingCount[id] ?? 0, unread: m.isUnread(lastActivity: last), pinned: m.pinned))
                } else {
                    out.main.append(LensInput(key: id, target: nil, title: title, lastActivity: last))
                }
            case .recentlyClosed: out.closed.append(LensInput(key: id, target: target, title: title, lastActivity: last))
            case .archived: out.archived.append(ArchivedThread(id: id, title: title, lastActivity: last, reason: records[id]?.archived ?? .manual))
            case .hidden: break
            }
        }
        var known = Set<String>()
        for t in targets where known.insert(t.id).inserted { put(t.id, t, title: ThreadIdentity.title(t), last: f.lastSeq[t.id] ?? 0) }
        for id in records.keys.sorted() where !known.contains(id) { put(id, nil, title: records[id]?.title ?? id, last: records[id]?.lastActivity ?? 0) }
        out.archived.sort { $0.lastActivity != $1.lastActivity ? $0.lastActivity > $1.lastActivity : $0.id < $1.id }
        return out
    }

    /// 用一次观察推进整理记录。调用方只在最终合并之后调用（pullState 尾部、目标帧）。
    /// R5：除登记表外，还从已授权的历史投影（目标与标题）与指令投影（目标编号）发现旧目标；标题只取历史投影的 projectName。
    func observeArchive(_ observation: BridgeObservation?) {
        guard archiveBridgeId != nil, !remoteArchiveMode else { return } // 远程模式下缺席计时只由 Bridge 写（I1）
        let facts = railFacts(pending: pendingApprovals)
        var ids = Set((state?.targets ?? []).map(\.id))
        ids.formUnion(history.compactMap { $0.target?.id })
        ids.formUnion(commands.values.compactMap(\.targetId))
        for key in archive.all.keys where key.hasPrefix(archivePrefix) {
            ids.insert(String(key.dropFirst(archivePrefix.count)))
        }
        // 同一份事实一次交给存储：整轮最多保存一次。证据（lastObserved / absentSince）照常推进并保存；
        // archiveVersion 只在展示、可见性或目录信息变化时推进，证据时刻单独变化不让目标栏重算。
        // 顺序保持原来的结果：观察 → 登记目标标题 → 历史条目标题 → 只有指令投影的目标（F2，没有标题时用目标 ID）。
        var steps: [ThreadArchiveStore.Step] = ids.map { .observe(key: archiveKey($0), observation: observation, evidence: archiveEvidence($0, facts: facts)) }
        for t in state?.targets ?? [] {
            steps.append(.touch(key: archiveKey(t.id), title: ThreadIdentity.title(t), lastActivity: facts.lastSeq[t.id] ?? 0))
        }
        for item in history {
            guard let ref = item.target else { continue }
            steps.append(.touch(key: archiveKey(ref.id), title: ref.projectName ?? ref.id, lastActivity: facts.lastSeq[ref.id] ?? 0))
        }
        for id in Set(commands.values.compactMap(\.targetId)) {
            steps.append(.touch(key: archiveKey(id), title: id, lastActivity: facts.lastSeq[id] ?? 0, onlyIfUntitled: true))
        }
        if archive.apply(steps).displayChanged { archiveVersion += 1 }
    }

    /// 新的工作证据（单条指令或待答）立即恢复可见：只走正证据路径，观察为 nil 时不推进缺席计时。
    func restoreArchivedForWork(_ targetId: String?) {
        guard let targetId, archiveBridgeId != nil, !remoteArchiveMode else { return }
        let ev = archiveEvidence(targetId)
        guard ev.pendingWork || ev.online == true else { return }
        archive.observe(archiveKey(targetId), nil, ev)
        archiveVersion += 1
    }

    /// 手动归档（只对明确离线、无待处理工作、未受保护的目标）。返回是否已保存。
    @discardableResult
    func archiveThread(_ targetId: String) -> Bool {
        guard archiveBridgeId != nil else { return false }
        let ev = archiveEvidence(targetId)
        let ok = archive.transform(archiveKey(targetId)) { ArchiveRules.archiveManually($0, ev) }
        archiveVersion += 1
        return ok
    }

    /// 恢复：取消归档，并从现在起重新计 7 天候选。
    @discardableResult
    func restoreThread(_ targetId: String) -> Bool {
        guard archiveBridgeId != nil else { return false }
        let ok = archive.transform(archiveKey(targetId)) { ArchiveRules.restore($0) }
        archiveVersion += 1
        return ok
    }

    /// 删除：只清本机展示与缓存（墓碑 + 内存中的该目标历史），不删 Bridge 账本。保存失败时不隐藏、返回 false。
    @discardableResult
    func deleteThread(_ targetId: String) -> Bool {
        guard archiveBridgeId != nil else { return false }
        let ev = archiveEvidence(targetId)
        let key = archiveKey(targetId)
        guard archive.transform(key, { ArchiveRules.delete($0, ev) }) else { return false }
        clearLocalCopy(targetId)
        archiveVersion += 1
        return true
    }

    /// 本机用户亲手删除成功之后清本机缓存（只清展示与缓存，不删 Bridge 账本）。远程到达的删除不走这里（I8）。
    private func clearLocalCopy(_ targetId: String) {
        let key = archiveKey(targetId)
        history.removeAll { $0.target?.id == targetId }
        archivedPaging[key] = nil
        archiveDeleteEpoch[key, default: 0] += 1
    }

    /// 归档线程的历史分页（只读，R1/R2）：首载不带游标；续页只在首载完成且仍有更多时带不透明游标。
    /// 每次 await 后核对连接代次、Bridge 身份与删除版本，不符即丢弃。
    /// 消息账本页的 scope（只读读取活目标的历史）：没有 Bridge 身份时为 nil。Mac 没有账户切换，accountId 恒为 nil。
    func ledgerScope(_ targetId: String) -> LedgerScope? {
        archiveBridgeId.map { LedgerScope(targetId: targetId, epoch: connectionEpoch, bridgeId: $0, accountId: nil) }
    }

    /// 一次历史请求入队前冻结的归属：Bridge、连接代次、删除版本与请求槽身份。取得槽之后、发网之前必须仍然成立，
    /// 否则零请求零写入退出——不能在等待之后按“新的”代次与删除版本重新授权（否则删除期间排队的旧请求会复活已删缓存）。
    private struct HistoryClaim {
        let key: String
        let bridge: String
        let gen: Int
        let epoch: Int
        let slot: HistoryRequestSlot
    }

    /// 冻结归属并确保分页条目（及其请求槽）存在；没有 Bridge 身份返回 nil。
    private func claimHistory(_ targetId: String) -> HistoryClaim? {
        guard let bridge = archiveBridgeId else { return nil }
        let key = archiveKey(targetId)
        if archivedPaging[key] == nil { archivedPaging[key] = TargetHistoryPaging() }
        return HistoryClaim(key: key, bridge: bridge, gen: archiveSessionGen, epoch: archiveDeleteEpoch[key, default: 0], slot: archivedPaging[key]!.slot)
    }

    /// 冻结的归属是否仍然成立：同一连接代次、同一 Bridge、同一删除版本，且当前分页状态仍持有同一个请求槽（删除 / 断连后重建的新分页持有新槽）。
    private func historyClaimHolds(_ c: HistoryClaim) -> Bool {
        c.gen == archiveSessionGen && archiveBridgeId == c.bridge && archiveDeleteEpoch[c.key, default: 0] == c.epoch && archivedPaging[c.key]?.slot === c.slot
    }

    /// `scope` 非 nil（账本页）：请求发出前复核页面捕获的 scope，失效零请求；后面的迟到守卫沿原规则。
    /// 与刷新共用一个请求槽：旧调用退出之前本调用等待；等到之后先复核入队前冻结的归属、取消与范围，再读。
    func loadArchivedHistory(_ targetId: String, older: Bool = true, scope: LedgerScope? = nil) async {
        if let scope, scope != ledgerScope(targetId) { return }
        guard let claim = claimHistory(targetId) else { return }
        await claim.slot.acquire()
        defer { claim.slot.release() }
        guard historyClaimHolds(claim) else { return }
        await loadPagesLocked(targetId, claim: claim, older: older, scope: scope)
    }

    /// 已持有请求槽时的首载 / 续页（含空 partial 的自动继续）。每个 await 之后核对取消、冻结的归属（代次 / Bridge / 删除版本 / 槽身份）与页面 scope；
    /// 只释放本人的在途标志，失效 / 取消的返回零写、不继续续页。
    private func loadPagesLocked(_ targetId: String, claim: HistoryClaim, older: Bool, scope: LedgerScope?) async {
        var older = older
        let key = claim.key
        while true {
            guard !Task.isCancelled, historyClaimHolds(claim) else { return }
            if let scope, scope != ledgerScope(targetId) { return }
            var p = archivedPaging[key] ?? TargetHistoryPaging()
            let initial = p.canLoadInitial
            guard !p.loading, initial || (older && p.canLoadMore), let client = archiveClient() else { return }
            let before = initial ? nil : p.nextBefore
            p.beginLoad()
            archivedPaging[key] = p
            archiveVersion += 1
            func current() -> Bool { historyClaimHolds(claim) && !Task.isCancelled && (scope == nil || scope == ledgerScope(targetId)) }
            func abandon() {
                guard historyClaimHolds(claim), var q = archivedPaging[key] else { return }
                q.abandonLoad()
                archivedPaging[key] = q
                archiveVersion += 1
            }
            do {
                let page = try await client.targetHistory(targetId: targetId, before: before, limit: BridgeAPI.transcriptPageLimit)
                guard current() else { abandon(); return }
                var q = archivedPaging[key] ?? TargetHistoryPaging()
                q.apply(page, older: before != nil)
                archivedPaging[key] = q
                archiveVersion += 1
                guard q.shouldContinue else { return }
                older = true
            } catch {
                guard current() else { abandon(); return }
                var q = archivedPaging[key] ?? TargetHistoryPaging()
                q.failLoad()
                archivedPaging[key] = q
                archiveVersion += 1
                return
            }
        }
    }

    /// 账本刷新（#110 A）：把已加载范围里同 id 行的状态与指令更新到最新，并补上头部新增的行；离散触发（账本出现 / 回到前台），不轮询。
    /// 未首载沿首载路径（同一请求槽，不双发）。从最新页起按服务端 nextBefore 逐页向旧读到原最旧行所在页（页内为时间正序：保留锚及其后）或服务端耗尽；
    /// 失败、游标循环、空 partial 超限都保留已刷新内容与原游标并标记未完成。
    /// 物理串行：旧调用退出前等待；排队期间的多次激活至多一次尾随，被取消的排队者不运行、由后一个顶上（见 HistoryRequestSlot）。
    /// 入队前冻结归属：等待期间删除 / 断连 / 换 Bridge 的排队请求，醒来后零请求零写入退出。
    func refreshArchivedHistory(_ targetId: String, scope: LedgerScope? = nil) async {
        if let scope, scope != ledgerScope(targetId) { return }
        guard let claim = claimHistory(targetId) else { return }
        let key = claim.key, slot = claim.slot
        let seq = slot.registerRefresh()
        await slot.acquire()
        defer { slot.release() }
        guard !Task.isCancelled, historyClaimHolds(claim), !slot.refreshSatisfied(seq) else { return }
        if let scope, scope != ledgerScope(targetId) { return }
        guard var p = archivedPaging[key], p.loaded else {
            await loadPagesLocked(targetId, claim: claim, older: false, scope: scope) // 未首载：沿首载路径
            return
        }
        guard let client = archiveClient() else { return }
        let anchor = p.items.first?.id
        let startedAt = slot.refreshStarted()
        p.beginRefresh()
        archivedPaging[key] = p
        archiveVersion += 1
        func current() -> Bool { historyClaimHolds(claim) && !Task.isCancelled && (scope == nil || scope == ledgerScope(targetId)) }
        /// 只结束本人的刷新标志（断连 / 删除后分页已被清除或换槽则不碰）。
        func finish(complete: Bool, succeeded: Bool = false) {
            guard historyClaimHolds(claim), var q = archivedPaging[key] else { return }
            q.endRefresh(complete: complete)
            archivedPaging[key] = q
            archiveVersion += 1
            if succeeded { slot.refreshSucceeded(startedAt: startedAt) } // 只有成功读完才让排队的同类请求视为已满足
        }
        guard let anchor else {
            // 已加载但没有任何条目：重取首页一次，其后按既有 partial 继续规则。
            do {
                let page = try await client.targetHistory(targetId: targetId, before: nil, limit: BridgeAPI.transcriptPageLimit)
                guard current() else { finish(complete: Task.isCancelled); return }
                var q = archivedPaging[key] ?? TargetHistoryPaging()
                q.apply(page, older: false)
                q.endRefresh(complete: true)
                archivedPaging[key] = q
                archiveVersion += 1
                slot.refreshSucceeded(startedAt: startedAt)
                if q.shouldContinue { await loadPagesLocked(targetId, claim: claim, older: true, scope: scope) }
            } catch {
                finish(complete: Task.isCancelled)
            }
            return
        }
        var run = TargetHistoryRefresh(anchorID: anchor)
        var before: String? = nil
        while true {
            let page: TargetHistoryPage
            do { page = try await client.targetHistory(targetId: targetId, before: before, limit: BridgeAPI.transcriptPageLimit) } catch {
                finish(complete: Task.isCancelled) // 离页取消不算失败；网络错误保留失败标记，可再次激活重试
                return
            }
            guard current() else { finish(complete: true); return }
            var q = archivedPaging[key] ?? TargetHistoryPaging()
            let out = run.accept(page, requestedBefore: before, into: &q)
            archivedPaging[key] = q
            archiveVersion += 1
            if case .more(let next) = out { before = next; continue }
            finish(complete: out == .complete, succeeded: out == .complete)
            return
        }
    }

    /// 账本行的状态（#110 B）：scope 失效返回 nil；当前会话有同 key（且同目标）的指令时复用 `messageStatus(for:)`（同 inflight、同 tracker、同规则），
    /// 否则只对账本缓存的指令做独立求值。不把历史旧值写进 commands，也不借别条消息或全局 working 推断。
    func ledgerMessageStatus(_ item: TargetHistoryRow, scope: LedgerScope?) -> MessageStatus? {
        guard let scope, scope == ledgerScope(scope.targetId) else { return nil }
        return MessageStatusRules.ledger(row: item, scopeTarget: scope.targetId, current: item.command.flatMap { commands[$0.key] }, live: { messageStatus(for: $0) })
    }

    func archivedPage(_ targetId: String) -> TargetHistoryPaging {
        _ = archiveVersion
        return archivedPaging[archiveKey(targetId)] ?? TargetHistoryPaging()
    }
}

// MARK: - 远程整理（#150）

extension MacSession {
    private static let archiveImportedKey = "palmhelm.archiveImported.v1"

    /// 导入已完成，或只读设备跳过了导入（本次连接内）：都可以进入远程显示。
    private func archiveImportSettled(_ bridge: String) -> Bool { archiveImportSkipped == bridge || archiveImported(bridge) }

    private func archiveImported(_ bridge: String) -> Bool {
        (archiveDefaults.dictionary(forKey: Self.archiveImportedKey) as? [String: Bool])?[bridge] == true
    }

    private func markArchiveImported(_ bridge: String) {
        var d = (archiveDefaults.dictionary(forKey: Self.archiveImportedKey) as? [String: Bool]) ?? [:]
        d[bridge] = true
        archiveDefaults.set(d, forKey: Self.archiveImportedKey)
    }

    /// 远程模式：Bridge 带 archiveRev（能力位）且这台 Mac 的旧记录已导入过。导入之前或 Bridge 回退到旧版时保持本机模式。
    var remoteArchiveMode: Bool {
        guard state?.archiveRev != nil, let bridge = archiveBridgeId else { return false }
        return archiveImportSettled(bridge)
    }

    /// 删除确认的说明：远程模式下删除同步到所有设备，本机模式只影响这台 Mac。
    var deleteConfirmMessage: String {
        remoteArchiveMode ? String(localized: "从所有设备的列表中移除，聊天记录不受影响") : String(localized: "仅从这台 Mac 的列表移除并清理本地缓存，Bridge 上的历史记录不受影响。")
    }

    /// 远程记录已拉到：展示位置才改读 Bridge 的记录。
    var remoteArchiveReady: Bool {
        remoteArchiveMode && archiveRemote.rev != nil && archiveRemoteBridge == archiveBridgeId
    }

    func archiveRemoteClient() -> (any ArchiveRemoteAPI)? {
        if let f = archiveRemoteClientOverride { return f() }
        return issueTaskClient()
    }

    /// 断开 / 换连接：远程状态属于当前连接，在途拉取由代次核对丢弃。
    func resetArchiveRemote() {
        archiveRemote = ArchiveRemoteState()
        archiveRemoteBridge = nil
        archiveImportSkipped = nil
        archiveETag = nil
        archiveWantedRev = 0
        archiveFetching = false
        archiveVersion += 1
    }

    /// 导入（每台设备、每个 Bridge 一次）并拉取整理状态。`eventRev` 是已知的最新版本（state.archiveRev 或 archive_changed）；
    /// 拉取期间到达的更大版本记在 archiveWantedRev，拉完仍落后就再拉（N1）。
    func syncArchiveRemote(eventRev: Int?) {
        guard let eventRev, let bridge = archiveBridgeId else { return }
        if let known = archiveRemoteBridge, known != bridge { resetArchiveRemote() }
        archiveWantedRev = max(archiveWantedRev, eventRev)
        guard !archiveFetching else { return }
        if archiveRemoteBridge == bridge, !archiveRemote.needsRefresh(eventRev: archiveWantedRev), archiveImportSettled(bridge) { return } // 已是最新：重复帧与旧事件不再拉
        archiveFetching = true
        let gen = archiveSessionGen
        Task { [weak self] in await self?.runArchiveSync(bridge: bridge, gen: gen) }
    }

    private func runArchiveSync(bridge: String, gen: Int) async {
        guard let client = archiveRemoteClient() else { if gen == archiveSessionGen { archiveFetching = false }; return }
        if !archiveImportSettled(bridge) {
            let records = ArchiveImportRecord.records(fromLocal: archive.all, bridgeId: bridge)
            var forbidden = false
            do { if !records.isEmpty { _ = try await client.archiveImport(records) } } catch {
                if case BridgeError.http(let status) = error, status == 403 { forbidden = true } else {
                    if gen == archiveSessionGen { archiveFetching = false } // 失败：留在本机模式，下次连接再试
                    return
                }
            }
            guard gen == archiveSessionGen, archiveBridgeId == bridge else { return }
            // 只读设备（403）：不打标记（以后升级到控制权限还能补导入），本次连接内只读地显示远程状态。
            if forbidden { archiveImportSkipped = bridge } else { markArchiveImported(bridge) }
            archiveVersion += 1
        }
        for _ in 0..<8 { // 有界：服务端迟迟不推进时不空转
            let fetch: ArchiveFetch
            do { fetch = try await client.archive(ifNoneMatch: archiveETag) } catch { break }
            guard gen == archiveSessionGen, archiveBridgeId == bridge else { return }
            guard case .snapshot(let snapshot, let etag) = fetch else { break }
            archiveRemoteBridge = bridge
            archiveETag = etag
            guard archiveRemote.accept(snapshot) else { break } // 只在版本变化时写可观察状态
            archiveVersion += 1
            guard archiveRemote.needsRefresh(eventRev: archiveWantedRev) else { break }
        }
        if gen == archiveSessionGen { archiveFetching = false }
    }

    /// 界面的归档 / 恢复 / 删除入口：远程模式走 Bridge，否则走本机记录。
    func performArchiveAction(_ action: ArchiveAction, _ targetId: String) {
        guard restoredRail == nil else { return }
        guard remoteArchiveMode else {
            switch action {
            case .archive: archiveThread(targetId)
            case .restore: restoreThread(targetId)
            case .delete: deleteThread(targetId)
            }
            return
        }
        Task { await remoteArchiveAct(action, targetId) }
    }

    /// 远程动作：带这条记录自己的 baseRev。只有 Bridge 回 200 才清本机缓存（I8）；失败说明原因并按当前记录刷新位置。
    @discardableResult
    func remoteArchiveAct(_ action: ArchiveAction, _ targetId: String) async -> ArchiveActionOutcome? {
        guard let bridge = archiveBridgeId, let client = archiveRemoteClient() else { return nil }
        if action != .restore, !canArchiveOrDelete(targetId) { return nil }
        let gen = archiveSessionGen
        let outcome: ArchiveActionOutcome
        do { outcome = try await client.archiveAct(targetId: targetId, action: action, baseRev: archiveRemote.baseRev(targetId)) } catch {
            if gen == archiveSessionGen { navNotice = LText(String(localized: "整理没有保存，请稍后再试")) }
            return nil
        }
        guard gen == archiveSessionGen, archiveBridgeId == bridge else { return nil }
        if let r = outcome.currentRecord, archiveRemote.accept(r) { archiveVersion += 1 }
        if case .ok = outcome {
            if action == .delete {
                clearLocalCopy(targetId)
                // 本机记录也落成墓碑：断线或 Bridge 回退到本机模式后，已删除的会话不会重新出现。
                archive.transform(archiveKey(targetId)) { var r = $0; r.deleted = true; r.archived = nil; return r }
                archiveVersion += 1
            }
        } else {
            navNotice = outcome.failureText.map { LText($0) }
            if let r = outcome.currentRecord { syncArchiveRemote(eventRev: r.rev) } // 别的设备刚改过：补拉全量
        }
        return outcome
    }
}
