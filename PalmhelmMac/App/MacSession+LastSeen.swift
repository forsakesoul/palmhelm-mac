import Foundation
import PalmhelmKit

// 冷启动先显示上次内容（#202）：侧栏列表与会话正文的落盘、恢复与清理。
// 恢复的数据只作展示：行不携带可操作信息（readOnly），审批 / 待答 / 动作位一律为空；首个 state 到达后由实时快照替换。

extension MacSession {
    /// 单一谓词：已有实时 state，且不再显示恢复的快照。发送、审批、归档、删除、钉住等入口都以它为准。
    var hasLiveState: Bool { state != nil && restoredRail == nil }

    /// 到 Bridge 的链路三态（Kit 的显示规则只认它）。
    var transcriptLink: TranscriptLink {
        switch link {
        case .connected: .connected
        case .connecting: .connecting
        case .notPaired: restoredRail != nil && state == nil ? .connecting : .disconnected // 冷启动首帧：link 还是初值，但已有落盘缓存说明配对过，连接马上开始
        case .offline: .disconnected
        }
    }

    /// 底栏恢复期：目标与权限都未知，只显示同高的禁用输入区。
    var footerRestoring: Bool { restoredRail != nil || state == nil }
    /// 「这台 Mac 为只读」的说明与菜单提示：只读是身份，要等实时 state 才判断（冷启动连接中 canControl 为 false，不能当成只读）。
    var showsReadOnlyNote: Bool { !footerRestoring && !canControl }

    // MARK: 启用与恢复

    /// App 启动时调用一次：接上落盘目录，并在首个 state 之前同步读出上次的列表。
    func enableLastSeen(_ store: LastSeenStore) {
        lastSeen = store
        restoreLastSeenList()
    }

    func restoreLastSeenList() {
        guard let store = lastSeen, state == nil, restoredRail == nil, let key = LastSeenStore.endpointKey(endpoint), let list = store.readList(endpoint: key), !list.rows.isEmpty else { return }
        restoredRail = Self.restoredRailSnapshot(list, scope: railScope)
        restoredBridgeId = list.bridgeId
        restoredEndpointKey = key
    }

    /// loadCredentials 之后端点可能换了（远程模式取钥匙串里的固定端点）：与恢复时用的端点不同就丢掉恢复的显示（不动盘），按新端点再读一次。
    func revalidateLastSeenEndpoint() {
        guard restoredEndpointKey != LastSeenStore.endpointKey(endpoint) else { return }
        for id in restoredTranscriptIds { transcripts[id] = nil }
        restoredRail = nil; restoredBridgeId = nil; restoredTranscriptIds = []; restoredEndpointKey = nil
        restoreLastSeenList()
    }

    /// 首个 state 到达时核对 bridge.id：不符就丢弃显示并清掉这个端点的缓存；相符继续显示到实时快照发布。
    func reconcileRestoredWithLiveState() {
        guard restoredRail != nil, restoredBridgeId != state?.bridge?.id else { return } // 只管列表；nil 与 nil 相等（旧 Bridge 没有 id）；正文读取时已按 bridgeId 匹配
        let key = LastSeenStore.endpointKey(endpoint)
        for id in restoredTranscriptIds { transcripts[id] = nil }
        wipeLastSeen(endpoint: key) // 身份不符：丢弃显示 + 清这个端点 + 抬代次（在途写入也作废）
    }

    /// 这个端点当前的写入代次。
    func lastSeenGeneration(for key: String) -> Int { max(lastSeenGenerationAll, lastSeenGenerations[key] ?? 0) }

    /// 取消配对 / 删除远程 Bridge：代次先加一，再清盘；在途写入落盘前被丢弃。nil 端点清全部。
    func wipeLastSeen(endpoint key: String?) {
        let gen: Int
        if let key { gen = lastSeenGeneration(for: key) + 1; lastSeenGenerations[key] = gen } else { gen = max(lastSeenGenerationAll, lastSeenGenerations.values.max() ?? 0) + 1; lastSeenGenerationAll = gen }
        lastSeenListTask?.cancel(); lastSeenListTask = nil
        lastSeen?.wipe(endpoint: key, minGeneration: gen)
        restoredRail = nil; restoredBridgeId = nil; restoredTranscriptIds = []; restoredEndpointKey = nil
    }

    // MARK: 列表快照 ↔ 落盘 DTO

    /// 分组只存 key（DTO 没有标题字段，Kit 加 title 是跟进单）：显示时用该组第一行的工作区名，查不到用通用名。收件箱「工作中」用固定 key。
    private static let inboxWorkingKey = "inbox.working"

    static func restoredRailSnapshot(_ list: LastSeenList, scope: String) -> RailSnapshot {
        var snap = RailSnapshot(scope: scope)
        for r in list.rows {
            snap.rows[r.id] = RailRow(
                id: r.id, title: r.title, badgeText: r.badgeText ?? "", badgeRole: r.badgeRole.flatMap(AgentRole.init(rawValue:)), badgeColorSource: r.badgeColorSource ?? "",
                identityLine: r.identityLine ?? "", modelShort: r.modelShort, modelAccessibility: r.modelAccessibility, place: r.location ?? "", branch: r.branch,
                selected: false, current: false, pending: 0, activity: .idle, workingSince: nil, pinned: r.pinned, canArchive: false, readOnly: true)
        }
        for h in list.historical { snap.historical[h.id] = HistoricalRailRow(id: h.id, title: h.title, canArchive: false, readOnly: true) }
        var working: [String] = []
        for s in list.sections {
            if s.key == inboxWorkingKey { working = s.rowIds.filter { snap.rows[$0] != nil }; continue }
            let known = s.rowIds.lazy.compactMap { snap.rows[$0]?.place.components(separatedBy: " › ").first }.first { !$0.isEmpty }
            snap.sections.append(LensSection(id: s.key, title: known ?? String(localized: "已保存的会话"), urgency: .idle, keys: s.rowIds))
        }
        snap.inbox = InboxModel(requests: [], blockedWithoutCard: [], working: working)
        return snap
    }

    /// 只含展示字段；不含审批、请求、动作位、选中位与 scope（A1-017 必改 1）。
    static func lastSeenList(from snap: RailSnapshot, bridgeId: String?, now: Date = Date()) -> LastSeenList {
        // 只存分组和「工作中」引用到的行（其余行恢复后也不会出现）。
        let sectionsKept = snap.sections.filter { !$0.collapsedByDefault }
        let referenced = Set(sectionsKept.flatMap(\.keys)).union(snap.inbox.working)
        let rows = snap.rows.values.filter { referenced.contains($0.id) }.sorted { $0.id < $1.id }.map { r in
            LastSeenListRow(id: r.id, title: r.title, lastT: nil, pinned: r.pinned,
                            badgeRole: r.badgeRole?.rawValue, badgeText: r.badgeText, badgeColorSource: r.badgeColorSource,
                            identityLine: r.identityLine, location: r.place.isEmpty ? nil : r.place, branch: r.branch,
                            modelShort: r.modelShort, modelAccessibility: r.modelAccessibility)
        }
        var sections = sectionsKept.map { LastSeenSection(key: $0.id, rowIds: $0.keys) }
        if !snap.inbox.working.isEmpty { sections.append(LastSeenSection(key: inboxWorkingKey, rowIds: snap.inbox.working)) }
        let historical = snap.historical.values.sorted { $0.id < $1.id }.map { LastSeenTitle(id: $0.id, title: $0.title) }
        return LastSeenList(bridgeId: bridgeId, savedAt: now, sections: sections, rows: rows, historical: historical)
    }

    // MARK: 写盘（主线程复制值，队列编码与落盘）

    /// 实时快照变化后调用：5 秒节流（前沿不写，等一个窗口取最新值）。
    func scheduleLastSeenListSave() {
        guard lastSeen != nil, hasLiveState, lastSeenListTask == nil else { return }
        lastSeenListTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self else { return }
            lastSeenListTask = nil
            saveLastSeenListNow()
        }
    }

    /// 立即写一次（节流到期、失去活跃、退出前）。
    func saveLastSeenListNow() {
        guard let store = lastSeen, hasLiveState, let key = LastSeenStore.endpointKey(endpoint), railStore.scope == railScope, !railStore.rows.isEmpty else { return }
        store.writeList(Self.lastSeenList(from: railStore, bridgeId: state?.bridge?.id), endpoint: key, generation: lastSeenGeneration(for: key))
    }

    /// 失去活跃 / 退出前补写。只有退出前（wait）才等队列排空，失去活跃只提交，不让主线程等 fsync。
    func flushLastSeen(wait: Bool = false) {
        lastSeenListTask?.cancel(); lastSeenListTask = nil
        saveLastSeenListNow()
        if let id = transcriptActivation.current?.targetId { saveLastSeenTranscript(id) }
        if wait { lastSeen?.flush() }
    }

    /// 只存最新一页：条目是值类型，主线程复制后交队列编码；超 1MB 的页不落盘。
    func saveLastSeenTranscript(_ id: String) {
        // 只写正在跟随最新的那一页（定位到中段或还有更新的页就不写），并去掉回执关联与续读令牌：它们只对当时的会话代次有效。
        guard let store = lastSeen, hasLiveState, let key = LastSeenStore.endpointKey(endpoint), let t = transcripts[id], t.status == .ok, t.pinnedHit == nil, !t.hasNewer, !t.items.isEmpty else { return }
        let page = t.items.suffix(BridgeAPI.transcriptPageLimit).map { item -> TranscriptItem in var x = item; x.receipt = nil; x.continuation = nil; return x }
        store.writeTranscript(Array(page), targetId: id, endpoint: key, bridgeId: state?.bridge?.id, generation: lastSeenGeneration(for: key))
    }

    // MARK: 打开线程时恢复正文

    /// 内存里没有这个线程时读盘：作为 .ok 内容显示（hasMore=false：首个应答前不上翻加载；首个 .page 到达后整页替换），照常后台读取。
    func restoreLastSeenTranscriptIfNeeded(_ id: String) {
        // 身份：已有 state → 等于 state.bridge.id；没有 state → 等于恢复列表记录的 bridge.id；没有列表 → 不恢复（不显示可能属于别的 Bridge 的正文）。nil 与 nil 相等。
        let expected: String?
        if let state { expected = state.bridge?.id } else if restoredRail != nil { expected = restoredBridgeId } else { return }
        guard let store = lastSeen, transcripts[id] == nil, let key = LastSeenStore.endpointKey(endpoint),
              let items = store.readTranscript(endpoint: key, targetId: id, bridgeId: expected), !items.isEmpty else { return }
        var t = TranscriptThread()
        t.status = .ok
        t.items = items
        transcripts[id] = t
        restoredTranscriptIds.insert(id)
    }
}
