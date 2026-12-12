import Foundation
import Observation
import PalmhelmKit

// 目标栏的展示投影（A1-010 §4.1，对应 iOS 的会话目录）：MacSession 拥有一份不可变快照（分组 + 按 ID 的行展示值 + 收件箱分区），
// 由同一次输入一次构建，只在展示值不等时发布。5 秒一次的 targets 帧只推进 observation.t 时输出相等、不发布；
// 行视图只消费自己那份值并按值复用，不再逐行重算待批 / 最近活动 / 归档判定。
// 快照只用于展示：钉住、归档、删除、审批、选择等动作仍走各自的权威入口，按提交那一刻的事实复核。

/// 已登记目标的一行展示值。副标题里随时间变化的工作时长只存开始时刻，由 30 秒叶子按 Date 格式化。
/// 不含整份 TargetSummary：徽章只取实际画出的文字与色源，能力提示等未展示的元数据变化不让行失效。
struct RailRow: Equatable, Identifiable {
    var id: String
    var title: String
    var badgeText: String
    var badgeRole: AgentRole?
    /// 没有角色时徽章色由项目名哈希决定。
    var badgeColorSource: String
    var identityLine: String
    var modelShort: String?
    var modelAccessibility: String?
    var place: String
    var branch: String?
    var selected: Bool
    var current: Bool
    var pending: Int
    var activity: ActivityKind
    var workingSince: Date?
    var pinned: Bool
    var canArchive: Bool
    /// 离线但仍留在主列表的原因（Q4）。
    var reason: String? = nil
    /// 空闲但后台还有命令在跑（#225）时的次级状态；字段缺失（未知或没有）为 nil，不显示任何“无后台命令”。
    var backgroundLabel: String? = nil
    /// 删除确认的说明随模式变化；放在展示值里，行视图不必读 session 状态（否则每个 targets 帧都会让行重建）。
    var deleteMessage = ""
    /// 来自落盘缓存的展示行：不提供钉住 / 标未读 / 归档 / 删除（等实时 state，#202）。
    var readOnly = false
    /// 落盘的线程标题（对话名）：恢复期头部在没有 TargetSummary 时优先用它。
    var conversationTitle: String? = nil
}

extension RailRow {
    /// 列表首屏骨架用的占位行：与真实行同一个视图，尺寸同源（#202）。
    static func placeholder(_ i: Int) -> RailRow {
        RailRow(id: "placeholder-\(i)", title: "placeholder-title", badgeText: "PH", badgeRole: nil, badgeColorSource: "placeholder", identityLine: "placeholder identity", modelShort: nil, modelAccessibility: nil,
                place: "workspace › tab", branch: nil, selected: false, current: false, pending: 0, activity: .idle, workingSince: nil, pinned: false, canArchive: false, readOnly: true)
    }
}

/// 已不在登记表中的历史目标：只能展示标题。
struct HistoricalRailRow: Equatable, Identifiable {
    var id: String
    var title: String
    var canArchive: Bool
    var reason: String? = nil
    /// 删除确认的说明随模式变化；放在展示值里，行视图不必读 session 状态（否则每个 targets 帧都会让行重建）。
    var deleteMessage = ""
    var selected = false
    var readOnly = false
}

struct RailSnapshot: Equatable {
    /// 构建时的归属范围（端点 + 连接代次）：换连接后旧输出不再被消费。
    var scope = ""
    var sections: [LensSection] = []
    var rows: [String: RailRow] = [:]
    var historical: [String: HistoricalRailRow] = [:]
    var inbox = InboxModel(requests: [], blockedWithoutCard: [], working: [])
    var archived: [ArchivedThread] = []
    var archivedCount: Int { archived.count }
}

/// 测试钩子：不可观察，只计数，不参与任何失效。
@MainActor
final class RailProbe {
    static var rowBodies = 0
    static var bellBodies = 0
    static var alertsBodies = 0
    /// 按行 id 的重建次数，只供测试失败消息定位是哪几行在重建。
    static var rowBodiesById: [String: Int] = [:]
    /// 诊断开关（环境变量 PALMHELM_RAIL_PRINT_CHANGES=1）：行 body 里调 _printChanges，区分“值变了”与“依赖变了”。
    static let printChanges = ProcessInfo.processInfo.environment["PALMHELM_RAIL_PRINT_CHANGES"] == "1"
    var builds = 0
    var publishes = 0
    /// pendingApprovals getter 被读取的次数：目录构建内不应随行数增长。
    var pendingReads = 0
    /// targetOnline（整表线性查找）被调用的次数：目录构建不应再逐行调用。
    var targetLookups = 0
}

extension MacSession {
    /// 归属范围：Bridge 身份 + 端点 + 连接代次（sessionGen）。换代或换 Bridge 后重建之前旧输出不被消费；重建按当前事实读取，断线时仍可显示陈旧快照。
    /// Bridge 身份取低频字段 railBridgeId（权威入口判变才写），不在这里读整个 state：state 每 5 秒更新，读它会把原始状态依赖接回消费者。
    var railScope: String { "\(railBridgeId)|\(endpoint.map { "\($0.host):\($0.port)" } ?? "")#\(connectionEpoch)" }

    /// 权威 state 写入口（applyStateSnapshot / forget）调用：Bridge 身份变化时才写，访问器随即拒绝旧快照。
    func noteBridgeIdentity() {
        let id = state?.bridge?.id ?? "local"
        if railBridgeId != id { railBridgeId = id }
    }

    /// 视图消费的目标栏。范围不符时返回空目录，而不是旧连接的行。
    var railSnapshot: RailSnapshot {
        let stored = railStore
        // 冷启动（#202）：实时快照尚未发布前显示落盘列表；不伪造 scope（railBridgeId 首个 state 前只是 "local"）。
        if let restored = restoredRail, !(state != nil && stored.scope == railScope) { return restored }
        return stored.scope == railScope ? stored : RailSnapshot(scope: railScope)
    }

    /// 同一轮的事实索引：目标、每个目标的待答数、指令状态、未确认发送、最近回执序号。构建与观察整理共用，只读一次。
    struct RailFacts {
        var targets: [String: TargetSummary] = [:]
        var pendingCount: [String: Int] = [:]
        var commandStates: [String: [String]] = [:]
        var unconfirmed: [String: Int] = [:]
        var lastSeq: [String: Int] = [:]
    }

    func railFacts(pending: [ApprovalView]) -> RailFacts {
        var f = RailFacts()
        let list = state?.targets ?? []
        for t in list where f.targets[t.id] == nil { f.targets[t.id] = t }
        for a in pending { if let id = ApprovalText.target(of: a, in: list)?.id { f.pendingCount[id, default: 0] += 1 } }
        for c in commands.values { if let id = c.targetId { f.commandStates[id, default: []].append(c.state) } }
        for m in sent {
            guard let id = m.targetId else { continue }
            let hasCommand = m.eventKey.map { commands[$0] != nil } ?? false
            if ArchiveWorkFacts.localSendUnresolved(outgoingStatus(m).phase, hasCommand: hasCommand) { f.unconfirmed[id, default: 0] += 1 }
        }
        for item in history { if let id = item.target?.id { f.lastSeq[id] = item.seq } } // 与 lastActivity 同：按顺序最后一条
        return f
    }

    /// 与 archiveEvidence 同一口径，但复用同轮索引；最终仍调原 ArchiveRules。
    func archiveEvidence(_ id: String, facts f: RailFacts) -> ArchiveEvidence {
        let online: Bool? = {
            guard let s = state else { return nil }
            if let t = f.targets[id] { return t.online }
            return s.observation?.complete == true ? false : nil
        }()
        return ArchiveEvidence(online: online, facts: archiveWork(id, facts: f), protected: isViewingProtected(id))
    }

    func archiveWork(_ id: String, facts f: RailFacts) -> ArchiveWorkFacts {
        ArchiveWorkFacts(
            commandStates: f.commandStates[id] ?? [],
            pendingApprovals: f.targets[id] == nil ? 0 : (f.pendingCount[id] ?? 0),
            unconfirmedSends: f.unconfirmed[id] ?? 0,
            pendingSync: 0,
            hasDraft: !draft(id).isEmpty)
    }

    func canArchiveForDisplay(_ id: String, facts: RailFacts) -> Bool {
        archiveBridgeId != nil && ArchiveRules.archiveManually(ArchiveRecord(), archiveEvidence(id, facts: facts)) != nil
    }

    /// 一次构建：读到的所有可观察输入都由 trackRail 的 tracking 收集，不手抄签名。
    func buildRail() -> RailSnapshot {
        railProbe.builds += 1
        _ = marksVersion
        _ = archiveVersion
        let pending = pendingApprovals
        let facts = railFacts(pending: pending)
        let placed = placeRail(facts: facts)
        var snap = RailSnapshot(scope: railScope)
        snap.sections = lens == .spaces ? spaceSections(items: placed.main, closed: placed.closed) : LensGrouping.sections(lens, placed.main, spaces: state?.spaces, closed: placed.closed)
        // held（送达待确认等）只并入收件箱列表；上面的计数仍只数 pending
        snap.inbox = InboxModel.build(approvals: withHeld(pending), targets: state?.targets ?? [], pinned: { [self] in marks.marks(markKey($0)).pinned }, lastActivity: { facts.lastSeq[$0] ?? 0 })
        let currentTarget = state?.binding?.targetId
        for t in state?.targets ?? [] {
            let id = t.id
            let role = ThreadIdentity.role(t)
            let count = facts.pendingCount[id] ?? 0
            snap.rows[id] = RailRow(
                id: id, title: ThreadIdentity.title(t),
                badgeText: role?.label ?? MacSession.badgeInitials(t.projectName), badgeRole: role, badgeColorSource: role == nil ? t.projectName : "",
                identityLine: ThreadIdentity.line(t),
                modelShort: ModelText.short(t, offline: link != .connected),
                modelAccessibility: ModelText.accessibility(t, offline: link != .connected),
                place: [t.location?.workspace, t.location?.tab].compactMap { $0 }.joined(separator: " › "),
                branch: t.repo?.branch,
                selected: railSelected(id), current: currentTarget == id, pending: count,
                activity: ThreadActivity.activity(online: link == .connected ? facts.targets[id]?.online : nil, status: ThreadIdentity.status(t), pending: count),
                workingSince: workingSince[id], pinned: marks.marks(markKey(id)).pinned,
                canArchive: canArchiveForDisplay(id, facts: facts), reason: placed.reasons[id], backgroundLabel: ThreadIdentity.backgroundStatusLabel(t), deleteMessage: deleteConfirmMessage)
        }
        for input in placed.main + placed.closed where input.target == nil {
            snap.historical[input.key] = HistoricalRailRow(id: input.key, title: input.title, canArchive: canArchiveForDisplay(input.key, facts: facts), reason: placed.reasons[input.key], deleteMessage: deleteConfirmMessage, selected: railSelected(input.key))
        }
        snap.archived = placed.archived
        return snap
    }

    static func badgeInitials(_ name: String) -> String {
        let parts = name.split(whereSeparator: { "-_ ".contains($0) })
        let s = parts.count >= 2 ? String(parts[0].prefix(1) + parts[1].prefix(1)) : String(name.prefix(2))
        return s.uppercased()
    }

    /// 观察构建本身读到的输入；任何变化后在主 Actor 上合并为一次重建并重新订阅。
    /// 构建结果与已发布值的比较发生在 tracking 之外：不观察自己的输出。
    func trackRail() {
        let next = withObservationTracking {
            buildRail()
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackRail() }
        }
        publishRail(next)
    }

    /// 侧栏行是否高亮（请求详情打开时线程列不选中任何行）。
    func railSelected(_ id: String) -> Bool { selectedRequest == nil && selectedTarget == id }

    /// 选中位变化时同帧改快照里的 selected（#202）：整份重建要等 trackRail 的 onChange 经 Task 回主 Actor，高亮会晚一帧，而线程列已切。
    /// 不整份 buildRail：selectTarget(_, fromArchive:) 写 selectedTarget 时 openedFromArchive 尚未置位，整份构建会把它判成受保护而拉进主列表（#304）。
    /// 这里只动 selected，不重排、不读 placement；视图更新中不得写 selectedTarget / selectedRequest（读取会记到该视图名下）。
    func publishRailSelection() {
        var next = railStore
        for (id, var row) in next.rows { row.selected = railSelected(id); next.rows[id] = row }
        for (id, var row) in next.historical { row.selected = railSelected(id); next.historical[id] = row }
        if var r = restoredRail { // 恢复期间点行：高亮跟着走（恢复的行是只读展示，但选中位照常）
            for (id, var row) in r.rows { row.selected = railSelected(id); r.rows[id] = row }
            for (id, var row) in r.historical { row.selected = railSelected(id); r.historical[id] = row }
            restoredRail = r
        }
        publishRail(next)
    }

    /// 只有展示值不等才写可观察输出：无关的 observation.t 帧在这里被吸收。
    func publishRail(_ next: RailSnapshot) {
        // 恢复的显示在实时快照到达的这一帧就要退场，即使快照与现有 railStore 相等（0 个 target 的 Bridge）：放在相等判断之前。
        if restoredRail != nil, state != nil, next.scope == railScope { restoredRail = nil; restoredLens = nil }
        guard next != railStore else { return }
        railProbe.publishes += 1
        railStore = next
        scheduleLastSeenListSave()
    }
}
