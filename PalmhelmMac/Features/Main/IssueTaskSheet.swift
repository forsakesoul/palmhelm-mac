import AppKit
import PalmhelmKit
import SwiftUI

/// 领取回执归属到一次详情读取的连接、Issue 与来源代次；同一 Issue 刷新详情后仍保留。
struct ClaimReceiptNote: Equatable {
    let epoch: Int
    let key: IssueTaskBrowseController.IssueKey
    let sourcesRevision: Int
    let text: String
}

/// 再派沿用原目标的一次性首选；离开再派打开的详情即失效。
struct RedispatchPreference: Equatable {
    let key: IssueTaskBrowseController.IssueKey
    let targetId: String
}

// #21 S2（Mac）：派发 Issue / 需求。规则与文案来自 Kit（IssueTaskRules / IssueTaskDraft / IssueTaskFlow）；
// 正文只由服务端生成，这里展示预览返回的 text。结果只在发起时的连接上生效；受理后回显并定位到实际受理的线程。
struct IssueTaskSheet: View {
    @Environment(MacSession.self) private var session
    @Environment(BridgeEngine.self) private var engine
    @Environment(EngineSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss

    /// 入口（M2 §1）：顶栏不锁定会话；线程菜单锁定该线程的会话。
    enum Entry: Equatable {
        case toolbar
        case thread(targetId: String)
    }

    /// 步骤机（M2 §1）：来源 → 目标 → 确认 → 已受理。
    enum Step: Equatable { case source, target, review }

    var preselectedTargetId: String?
    /// 「查看任务」时回调：受理记录（同一连接、同一 eventKey）交给呈现方定位（M2 §5）。
    var onViewTask: (AcceptedReceipt) -> Void
    /// 放弃未知结果的请求时回调（关闭、连接变化）：由呈现方显示固定说明。

    /// 固定说明：旧请求可能已受理，以会话里的回显为准。

    @State private var options: IssueTaskOptions?
    @State private var unsupported = false
    /// 首次读取失败：整页错误（可重试）。
    @State private var loadError: LText?
    /// 已有选项时的读取失败（如重新检查）：不覆盖已加载内容，在来源段上方给出可执行的恢复（O1-014 2）。
    @State private var optionsFault: IssueTaskReadFault?
    @State private var draft: IssueTaskDraft
    /// 浏览态与网络动作在控制器里（便于单测）；视图只持有它、展开态、票据与返回后要滚回的行。
    @State private var browser = IssueTaskBrowseController()
    @State private var commentsShown = false
    /// 评论选择的提示（M4 §2）：只属于当前详情，切换详情时清除。
    @State private var commentNotice: String?
    /// 放弃的二次确认（M5 W3）。
    /// 放弃确认框打开时冻结的键与身份（A1 #4）：执行时只按它清除，且复核权威记录。
    @State private var discardFrozen: (key: IssuePendingSlotKey, expect: IssuePendingExpectation)?
    /// 历史页是否显示（M6 R4：用标志而不是新增步骤，避免改动阶段切换）。
    @State private var historyShown = false
    @State private var historyModel = IssueHistoryModel()
    /// 领取动作（M6 §3）：单飞、待确认的释放、在途标记与结果文字。
    /// 忙状态由会话的单飞派生（D2）：两个窗口共用同一把锁。
    private var claimFlight: IssueClaimFlight { session.claimFlight }
    private var claimBusy: Bool { session.claimFlight.inFlight != nil }
    /// 本机 Hook 是否已验证（E6）：在 .task 与连接变化时刷新，视图求值只读它。
    @State private var localClaimReady = false
    /// 释放的票据在打开确认框时冻结（D1）。
    @State private var releaseFrozen: IssueClaimTicket?
    @State private var claimNotice: ClaimReceiptNote?
    @State private var redispatchPreference: RedispatchPreference?
    /// 清除 lost 记录的二次确认（M5 R1）。
    @State private var clearLostFrozen: (key: IssuePendingSlotKey, fingerprint: String, epoch: Int)?
    @State private var restoreAnchor: IssueTaskBrowseController.IssueKey?
    @State private var optionsTicket = 0
    @State private var isChecking = false
    @State private var openTicket = 0
    @State private var sourceGate = IssueTaskSourceGate()
    @State private var tailVisible = false
    @State private var keyboardRow: IssueTaskBrowseController.IssueKey?
    /// 只读设备的来源浏览选择：只改浏览，不写派发草稿（指南 §4.2）。
    @State private var readOnlySource: IssueTaskDraft.Source = .github
    private enum KeyboardFocus: Hashable { case repository, search, list, recovery }
    @FocusState private var keyboardFocus: KeyboardFocus?
    /// 阶段标题的读屏焦点（§5）：只在阶段真的变化时移动一次。
    @AccessibilityFocusState private var stageFocus: StageFocus?
    @AccessibilityFocusState private var recoveryFocused: Bool
    @AccessibilityFocusState private var noticeFocused: Bool
    /// 故障呈现的可比较身份：同一 scope 只渲染一个恢复按钮（指南 §5.3）。
    private struct FaultToken: Equatable {
        let scope: String
        let fault: IssueTaskReadFault
        let action: IssueTaskNoticeAction?
    }
    /// 在途的网络动作（预览、受理与重投）：由 submitGate 同步占用，界面全部禁用。
    private var busy: Bool { submitGate.busy || session.issuePendingSlotKey.map { session.issuePendingWriteFlight.isBusy($0) } == true }
    @State private var notice: LText?
    /// sheet 是否仍在界面上：取消后迟到的成功只落账，不导航。
    @State private var alive = true
    /// 结果未知的请求：只在本 sheet 内保存，原样重投核对，不跨 sheet、不进 session（A1-192 R2）。
    /// 待核对的派发：由提交协调器持有（门禁、未知结果与原样重投的唯一状态机，M1–M3 §4）。
    @State private var submitCoordinator = IssueTaskSubmitCoordinator()
    /// Options 读取的广播排空（M1–M3 §2）。
    @State private var optionsLoader = IssueTaskOptionsLoader()
    private var pending: IssuePendingEnvelope? { submitCoordinator.pending }
    /// 最新一次点选的序号：只采纳最新选择的结果（A1-192 R1）。
    @State private var selection = IssueTaskSelectionGate()
    /// 已确认来源的候选快照与其票据（M2 §2.1）；过期票据的结果不采纳。
    @State private var targetOptions: IssueTaskOptions?
    /// 受理后的回执卡：停留到用户点「查看任务」或「完成」，不自动关闭（M2 §4）。
    @State private var receipt: AcceptedReceipt?
    /// 当前步骤与线程锁定（M2 §1、§2.2）。锁定只来自线程入口，且只在用户点击改选时解除。
    @State private var step: Step = .source
    @State private var lockedTargetId: String?
    /// 候选目标的票据：只采纳最新一次来源查询的结果（M2 §2.1）。
    /// 候选查询的在途与故障（M3）：不用基础 options 冒充候选。
    @State private var targetLoading = false
    @State private var targetFault: IssueTaskReadFault?
    /// 锁定只自动进入一次（M4）：版本变化、不可用或已进入确认之后，锁定只作为提示。
    @State private var lockAutoUsed = false
    @State private var submitGate = IssueTaskSubmitGate()
    /// 「允许读取」（M3 §7）：与设置页共用的来源控制器与确认。
    @State private var sourcesController: IssueSourcesController?
    @State private var allowRepo: AllowIntent?
    /// 搜索 Return 提交的未允许链接（仅此定位才给出允许读取动作）。
    @State private var committedUnallowed: AllowLocation?
    @State private var reopenAfterAllow: ReopenIntent?
    /// 用户导航序号：搜索重提、手点详情、键盘打开、返回时推进；程序重读不推进。
    @State private var userNavigationRevision = 0
    /// 已安装的 Options 对应的来源广播代次（M1–M3 §2）：与会话当前代次不同即不可用于 GitHub 草稿。
    /// 未允许链接的定位：确认时与当前连接、输入解析结果比对（§3）。
    struct AllowLocation: Equatable { let epoch: Int; let repo: String; let number: Int }
    struct AllowIntent: Equatable { let location: AllowLocation; let scope: IssueSourcesController.WriteScope }
    /// 允许成功后待重开的原 Issue：只在新 Options 含该仓库后消费一次。
    struct ReopenIntent: Equatable { let location: AllowLocation; let navigationRevision: Int; let revision: Int }

    struct AcceptedReceipt: Equatable {
        let epoch: Int
        let targetId: String
        let eventKey: String
    }

    /// 初值（默认空）：截图与预览用于直接给出已读取的选项或草稿，生产路径不传。
    init(entry: Entry = .toolbar, preselectedTargetId: String? = nil, initialOptions: IssueTaskOptions? = nil, initialDraft: IssueTaskDraft = IssueTaskDraft(),
         onViewTask: @escaping (AcceptedReceipt) -> Void) {
        self.preselectedTargetId = preselectedTargetId
        self.onViewTask = onViewTask
        _lockedTargetId = State(initialValue: Self.initialLock(for: entry) ?? preselectedTargetId)
        _options = State(initialValue: initialOptions)
        _draft = State(initialValue: initialDraft)
    }

    /// 线程入口锁定该线程的会话；顶栏不锁定（M2 §1）。
    static func initialLock(for entry: Entry) -> String? {
        if case let .thread(targetId) = entry { return targetId }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("新任务…").font(.headline)
                Spacer()
                Button("取消") { dismiss() }
                // Esc 入口：cancelAction 是窗口级按键等价，不会被 sheet 默认关闭抢走；隐藏视图的快捷键不生效，故不用 .hidden()。
                Button("", action: handleEscape).buttonStyle(.automatic)
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 0, height: 0).opacity(0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 8)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let receipt, !historyShown {
                            acceptedCard(receipt)
                        } else if historyShown, let options {
                            historyView(options)
                        } else {
                        if !session.canControl {
                            Text("此设备只有查看权限，不能派发任务；仍可查看来源与已受理的任务。").foregroundStyle(PalmhelmTheme.secondaryText)
                        }
                        if session.canControl && (pending != nil || submitCoordinator.slotState == .unreadable || submitCoordinator.slotState == .lost) {
                            slotRecoverySection
                        }
                        if unsupported {
                            Text("这台 Bridge 还不支持从 Palmhelm 派发任务，请先升级 Bridge。")
                        } else if let options {
                            if let optionsFault { faultNotice(optionsFault, scope: "options", options) }
                            // 只读设备停在来源步骤：不渲染②③（目标、补充、预览都是写操作）。
                            if session.canControl && step != .source {
                                sourceSummary(options)
                            } else {
                                if historyShown {
                                    historyView(options)
                                } else {
                                    sourceSection(options).disabled(pending != nil)
                                    // 派发历史入口（M6 R4）：仅在历史受支持时给出。
                                    if IssueTaskRules.historySupported(options) {
                                        Button(IssueTaskHistoryCopy.historyTitle) { openHistory(options) }.buttonStyle(.link)
                                    }
                                }
                            }
                            if session.canControl {
                                if step == .target { targetSection(options).disabled(pending != nil) }
                                if step == .review { reviewSection(options) }
                            }
                        } else if let loadError {
                            Text(loadError.text).foregroundStyle(PalmhelmTheme.secondaryText)
                            Button(String(localized: "重试")) { Task { await requestOptions(recheck: false) } }
                                .disabled(isChecking)
                        } else {
                            ProgressView(String(localized: "正在读取…"))
                        }
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(busy)
                .onChange(of: browser.detail == nil) { _, isList in
                    // 详情返回列表：原行仍可见则回到原行（滚动与焦点），否则焦点回搜索框（指南 §5.2）。
                    guard isList else { return }
                    let anchor = restoreAnchor
                    restoreAnchor = nil
                    if let anchor, anchor.sourceId == browser.browseSourceId,
                       browser.visibleItems.contains(where: { $0.number == anchor.number }) {
                        keyboardRow = anchor
                        keyboardFocus = .list
                        DispatchQueue.main.async { proxy.scrollTo(anchorID(anchor), anchor: .center) }
                    } else {
                        keyboardFocus = .search
                    }
                }
            }
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 560, idealHeight: 640)
        .task {
            browser.bind(transport: { session.issueTaskTransport() }, epoch: { session.connectionEpoch })
            browser.onEvidenceLost = { fault, origin in handleEvidenceLost(fault, origin) }
            submitCoordinator.create = { req in try await session.issueTaskCreateChecked(req) }
            submitCoordinator.preview = { req in try await session.issueTaskPreviewChecked(req) }
            sourceGate.revision = { session.issueSourcesRevision }
            submitCoordinator.blocker = { session.issueTaskBlocker() }
            submitCoordinator.epoch = { session.connectionEpoch }
            submitCoordinator.writeFlight = session.issuePendingWriteFlight
            // 待核对槽（M5 R1）：会话的存储与当前绑定；sheet 出现时从槽读取投影（S4）。
            submitCoordinator.slots = session.issuePendingSlots
            submitCoordinator.slotKey = { session.issuePendingSlotKey }
            submitCoordinator.refreshPending()
            refreshLocalClaimReady()
            submitCoordinator.record = { id, summary, target, key, epoch in
                session.recordIssueAccepted(clientMsgId: id, summary: summary, targetId: target, eventKey: key, epoch: epoch)
            }
            optionsLoader.revision = { session.issueSourcesRevision }
            optionsLoader.read = { query in
                guard let transport = session.issueTaskTransport() else { throw IssueTaskBlocked(reason: String(localized: "还没有配对")) }
                return try await transport.issueTaskOptions(query)
            }
            syncLanguage()
            if options == nil {
                await requestOptions(recheck: false)
            } else if sourceGate.appliedRevision == nil {
                sourceGate.didApply(revision: session.issueSourcesRevision)   // 截图种子：视为当前代次，不触网
            }
        }
        .onChange(of: visibleStage) { _, next in requestStageFocus(next) }
        .onChange(of: session.canControl) { _, canControl in
            // 降权：只读来源从当前草稿来源接续，立即作废未完成的预览与其显示（已发出的受理仍按原连接落账）。
            if !canControl {
                readOnlySource = draft.source
                invalidatePreview()
                invalidateTargetQuery()
            } else {
                refreshTargetQueryIfNeeded()
            }
        }
        .onChange(of: resourceLanguage) { _, _ in syncLanguage() } // 界面语言变化：作废预览（有未知提交时保持原请求原语言）
        // 已确认来源变化：重新读取该仓库的候选（旧快照与旧票据立即失效）。
        .onChange(of: draft.sourceId) { _, _ in Task { await loadTargetOptions() } }
        .onChange(of: draft.source) { _, source in
            // 再派会把来源从手工改为 GitHub 并设首选；只有切到手工才作废首选。
            if source != .github { redispatchPreference = nil }
            Task { await loadTargetOptions() }
        }
        // 来源清单在别处变化（设置页添加或移除）：重读选项，并按原定位重新解析（M3 §4）。
        .onChange(of: session.issueSourcesRevision) { _, _ in sourceListDidChange() }
        // M4 §3：连接换了即硬清理预览与候选；旧连接的迟到回包由票据与 epoch 丢弃。
        .onChange(of: session.connectionEpoch) { _, _ in invalidateTargetQuery(); rebuildDraft(); submitCoordinator.refreshPending(); refreshLocalClaimReady(); resetHistory() }
        // 回到前台重读待核对投影（S4）。
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in submitCoordinator.refreshPending() }
        .sheet(isPresented: Binding(get: { allowRepo != nil }, set: { if !$0 { allowRepo = nil } })) {
            if let intent = allowRepo, let c = sourcesController {
                // 确认后才写入；写入范围在打开时取得，确认时必须仍然有效（M1 §1）。成功后由来源广播触发重读（M3 §7）。
                IssueSourceAddConfirm(repo: intent.location.repo, busy: c.busy || c.writeScope != intent.scope) {
                    let nav = userNavigationRevision
                    let location = intent.location
                    _ = await c.add(location.repo, confirmedIn: intent.scope) { rev in
                        reopenAfterAllow = ReopenIntent(location: location, navigationRevision: nav, revision: rev)
                    }
                    allowRepo = nil
                } onCancel: { allowRepo = nil }
            }
        }
        .onDisappear {
            alive = false
            resetHistory()
            openTicket += 1
            optionsTicket += 1
            browser.endBrowsing() // 作废在途浏览结果并解除注入闭包（Kit 控制器）
        }
        .palmhelmPageBackground().palmhelmDefaultButtons()
    }

    // MARK: 模板语言

    /// 读取处登记 DisplayLanguage 依赖；只看资源语言，不看地区。
    private var resourceLanguage: String { DisplayLanguage.shared.context.resourceLanguage }

    /// 未知提交悬而未决时不改草稿语言（规则在 Kit 的 syncTemplateLanguage）。
    private func syncLanguage() {
        draft.syncTemplateLanguage(options: options, resource: resourceLanguage, pending: pending != nil)
    }

    // MARK: 执行会话

    /// 目标分组（M2 §2.2）：用按已确认来源查询得到的候选快照；不可用项默认折叠。
    private func targetSection(_ o: IssueTaskOptions) -> some View {
        let pending = draft.source == .github && targetOptions == nil
        let snapshot = targetOptions ?? o
        let unverifiable = claimUnverifiable(snapshot)
        let groups = IssueTaskTargets.group(snapshot, requestedSourceId: draft.source == .github ? draft.sourceId : nil,
                                            claim: currentClaim(snapshot))
        return group(String(localized: "执行会话"), footer: String(localized: "任务交给选中的现有会话执行，不会新建会话。"), stage: .target) {
            if unverifiable { Text(IssueTaskClaimCopy.holderUnverifiable).font(.caption).foregroundStyle(PalmhelmTheme.warn) }
            if let notice, self.pending == nil { Text(notice.text).foregroundStyle(.red) }
            if !pending, !snapshot.github.available, let fault = IssueTaskReadFault(githubReason: snapshot.github.reason) {
                let n = IssueTaskCopy.notice(fault, surface: .mac, canManageSources: snapshot.github.canManageSources == true)
                Text(n.title).font(.caption.weight(.semibold)).foregroundStyle(PalmhelmTheme.warn)
            }
            if pending {
                // 候选在途或失败：不用基础 options 冒充候选（M3）。
                targetPending
            } else {
                if let lockedTargetId {
                    // 线程入口锁定：只提示身份，不替换选择；原会话不可用时说明并允许改选（M2 §2.2）。
                    let name = snapshot.targets.first(where: { $0.targetId == lockedTargetId })?.displayTitle ?? ""
                    if IssueTaskTargetReconcile.lockIsUnavailable(lockedId: lockedTargetId, snapshot: snapshot) {
                        Text("原会话已不可用，请改选其它会话。").font(.caption).foregroundStyle(PalmhelmTheme.warn)
                    } else {
                        Text("从线程进入：任务将派发到「\(name)」。").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                    }
                    Button("改选会话") { chooseDifferentTarget() }.buttonStyle(.link)
                }
                if snapshot.targets.isEmpty { Text("没有登记的原生会话。").foregroundStyle(PalmhelmTheme.secondaryText) }
                if !groups.recommended.isEmpty {
                    Text(IssueTaskCopy.recommendedTitle).font(.caption.weight(.semibold)).foregroundStyle(PalmhelmTheme.secondaryText)
                    ForEach(groups.recommended) { row in targetRow(row) }
                    if !groups.others.isEmpty {
                        Text(IssueTaskCopy.otherSessionsTitle).font(.caption.weight(.semibold)).foregroundStyle(PalmhelmTheme.secondaryText)
                    }
                }
                ForEach(groups.others) { row in targetRow(row) }
                if !groups.unavailable.isEmpty {
                    DisclosureGroup(IssueTaskCopy.unavailableCount(groups.unavailable.count)) {
                        ForEach(groups.unavailable) { row in targetRow(row) }
                    }
                }
            }
        }
    }

    /// 候选查询在途显示加载；失败给出 Kit 的故障文案与重试（同参数重新查询）。
    @ViewBuilder private var targetPending: some View {
        if let fault = targetFault {
            let n = IssueTaskCopy.notice(fault, surface: .mac, canManageSources: options?.github.canManageSources == true)
            Text(n.title).font(.caption.weight(.semibold)).foregroundStyle(PalmhelmTheme.warn)
            if !n.detail.isEmpty { Text(n.detail).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText) }
            Button(String(localized: "重试")) { Task { await loadTargetOptions() } }
                .disabled(busy || targetLoading)
        } else if targetLoading {
            ProgressView(String(localized: "正在读取可选会话…"))
        } else {
            // 兜底出口：没有在途读取也没有故障时，仍可重新查询（N1）。
            Button(String(localized: "重试")) { Task { await loadTargetOptions() } }
                .disabled(busy)
        }
    }

    /// 当前已选来源（issue）的领取卡里的领取；只读来自 detail，不用列表条目。
    private func currentClaim(_ o: IssueTaskOptions) -> IssueTaskClaim? {
        if case let .claimed(c) = IssueTaskClaimCard.make(options: o, detail: draft.issue) { return c }
        return nil
    }

    private func targetRow(_ row: IssueTaskTargetRow) -> some View {
        let t = row.target
        return Button { chooseTarget(row) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.title)
                    if let detail = row.detail { Text(detail).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText) }
                    if !row.reasons.isEmpty {
                        Text(row.reasons.map(Self.reasonText).joined(separator: " · "))
                            .font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                    }
                    if !t.usable, let reason = t.reason {
                        Text(IssueTaskRules.targetReasonCopy(reason)).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                    }
                    if let blocked = row.blockedReason { Text(blocked).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText) }
                }
                Spacer()
                if draft.targetId == t.targetId { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!t.usable || row.blockedReason != nil)
        .accessibilityLabel(t.usable ? String(localized: "执行会话 \(row.title)") : String(localized: "执行会话 \(row.title)，不可用：\(IssueTaskRules.targetReasonCopy(t.reason))"))
        .accessibilityAddTraits(draft.targetId == t.targetId ? .isSelected : [])
    }

    /// 已确认 GitHub 来源的候选快照（M2 §2.1）。成功后走 M1 同一对账：来源已不允许就收敛到来源步骤，不采纳候选。
    private func loadTargetOptions() async {
        targetOptions = nil
        targetFault = nil
        guard alive, session.canControl, draft.source == .github, let source = draft.sourceId,
              let transport = session.issueTaskTransport() else { targetLoading = false; return }
        let epoch = session.connectionEpoch
        let revision0 = session.issueSourcesRevision
        // 票据：只采纳最新一次来源查询；来源已变、连接已换、来源广播已推进或被取代的结果不落地（M2 §6 候选竞态）。
        let stillCurrent: () -> Bool = { alive && session.canControl && epoch == session.connectionEpoch
            && draft.source == .github && draft.sourceId == source && session.issueSourcesRevision == revision0 }
        targetLoading = true
        guard let result = await sourceGate.targetGate.perform(canControl: stillCurrent, {
            try await transport.issueTaskOptions(IssueTaskOptionsQuery(sourceId: source))
        }) else { return }   // 被取代：加载态由新查询或作废负责
        targetLoading = false
        guard stillCurrent() else { return }
        switch result {
        case let .success(o):
            // 只有清单里没有该来源才算撤源；gh 暂态（github.available == false）照常采纳候选（N2）。
            let allowed = IssueTaskCandidateRule.sourceStillAllowed(source,
                                                                    optionsSources: (options?.sources ?? []).map(\.sourceId),
                                                                    queriedSources: o.sources.map(\.sourceId))
            guard allowed else {
                invalidatePreview()
                redispatchPreference = nil
                draft.targetId = nil
                draft.destinationVersion = nil
                step = .source
                notice = LText(IssueTaskHistoryCopy.repoNoLongerAllowed)
                return
            }
            targetOptions = o
            reconcileTargetChoice(o)
            applyRedispatchPreference(o)
        case let .failure(error):
            targetFault = IssueTaskReadFault.classify(error)
        }
    }

    /// 候选作废后若来源仍有效则立即重查（N1）：否则目标步骤会一直等待、确认永远不可用。
    private func refreshTargetQueryIfNeeded() {
        invalidateTargetQuery()
        guard IssueTaskCandidateRule.shouldQuery(isGitHub: draft.source == .github, sourceId: draft.sourceId,
                                                 pastSourceStep: step != .source, canControl: session.canControl) else { return }
        Task { await loadTargetOptions() }
    }

    /// 候选查询的作废（recheck、降权、Options 变化、证据失效）：旧票据不再采纳，候选与故障一并清空。
    private func invalidateTargetQuery() {
        sourceGate.targetGate.invalidate()
        targetOptions = nil
        targetFault = nil
        targetLoading = false
    }

    /// 候选快照到达后对账已选项与锁定（M2 §2.2、M4）：不把新版本悄悄填回草稿。
    private func reconcileTargetChoice(_ o: IssueTaskOptions) {
        let decision = IssueTaskTargetReconcile.decide(selectedId: draft.targetId, selectedVersion: draft.destinationVersion,
                                                      lockedId: lockedTargetId, snapshot: o, autoLockUsed: lockAutoUsed)
        switch decision {
        case .keep:
            // L3：锁定入口的目标保持选中时，直接进入确认（满足 D4：无②步）。
            guard step == .target, let lock = lockedTargetId, lock == draft.targetId, !lockAutoUsed,
                  let version = draft.destinationVersion else { return }
            enterReviewFromLock(o, id: lock, version: version)
        case .none:
            break
        case .unavailable:
            clearTargetChoice(note: String(localized: "所选会话已不可用，请重新选择。"))
        case .versionChanged:
            clearTargetChoice(note: String(localized: "会话已更新，请重新确认。"))
        case let .autoLock(version):
            guard step == .target, let id = lockedTargetId else { return }
            enterReviewFromLock(o, id: id, version: version)
        }
    }

    /// 首选只服务这次再派的草稿：不可用时提示并交给用户改选，不替换为别的会话。
    private func applyRedispatchPreference(_ o: IssueTaskOptions) {
        guard let p = redispatchPreference, draft.sourceId == p.key.sourceId, draft.issue?.number == p.key.number,
              draft.targetId == nil else { return }
        redispatchPreference = nil
        guard !claimUnverifiable(o) else { return }
        let groups = IssueTaskTargets.group(o, requestedSourceId: draft.sourceId, claim: currentClaim(o))
        guard let row = (groups.recommended + groups.others).first(where: { $0.id == p.targetId }),
              row.blockedReason == nil, row.target.usable, row.target.destinationVersion != nil else {
            notice = LText(String(localized: "所选会话已不可用，请重新选择。"))
            return
        }
        chooseTarget(row)
    }

    /// 锁定入口一次性进入确认：先查领取，被其他会话领取则只提示、停在目标步骤。
    /// 领取证据不可核验（M6 R2）：所有目标都禁用，提示先到详情核对；不静默解锁或替换目标。
    private func claimUnverifiable(_ o: IssueTaskOptions) -> Bool {
        guard let c = currentClaim(o) else { return false }
        return c.state == .targetInvalid || c.state == .unknown
    }

    private func enterReviewFromLock(_ o: IssueTaskOptions, id: String, version: String) {
        lockAutoUsed = true
        if claimUnverifiable(o) {
            notice = LText(IssueTaskClaimCopy.holderUnverifiable)
            return
        }
        if let blocked = IssueTaskTargets.lockedTargetBlocked(id, claim: currentClaim(o), options: o) {
            notice = LText(blocked)
            return
        }
        draft.targetId = id
        draft.destinationVersion = version
        step = .review
    }

    private func clearTargetChoice(note: String) {
        invalidatePreview()
        draft.targetId = nil
        draft.destinationVersion = nil
        lockAutoUsed = true   // 版本已变或不可用之后，锁定只作为提示（M4）
        if step == .review { step = .target }
        notice = LText(note)
    }

    /// 进入目标步骤：GitHub 只用候选快照对账（候选在途时等它到达）；手工来源用 options。
    private func enterTargetStep() {
        step = .target
        let snapshot = draft.source == .github ? targetOptions : options
        if let snapshot { reconcileTargetChoice(snapshot) }
    }

    /// 选择目标：只接收可用且未被领取置灰的行；锁定时只能选锁定的会话（改选需先点「改选会话」）。
    private func chooseTarget(_ row: IssueTaskTargetRow) {
        let t = row.target
        guard alive, session.canControl, !busy, pending == nil, row.blockedReason == nil, t.usable,
              let version = t.destinationVersion, lockedTargetId == nil || lockedTargetId == t.targetId else { return }
        invalidatePreview()
        draft.targetId = t.targetId
        draft.destinationVersion = version
        step = .review
    }

    /// 改选会话：解除线程锁定并清目标与版本，回到目标选择。
    private func chooseDifferentTarget() {
        guard alive, session.canControl, !busy, pending == nil else { return }
        lockedTargetId = nil
        redispatchPreference = nil
        invalidatePreview()
        draft.targetId = nil
        draft.destinationVersion = nil
        step = .target
    }

    /// 已确认来源的摘要（目标与确认步骤）；「改选来源」回到来源步骤。
    /// 历史页（M6 §5/R4）：只读，经设备口 GET；票据由当前连接、身份、账号、来源快照与修订决定。
    @ViewBuilder private func historyView(_ o: IssueTaskOptions) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(IssueTaskHistoryCopy.historyTitle).font(.subheadline.weight(.semibold))
            Text(IssueTaskHistoryCopy.deviceWindowNote).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
            ForEach(historyModel.pager.items) { item in historyRow(item, o) }
            switch historyModel.pager.phase {
            case .loading:
                Text(IssueTaskHistoryCopy.loadingMoreRecords).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
            case .failed:
                Button(String(localized: "重试")) { Task { if let t = historyModel.ticket { await historyModel.retry(for: t) } } }
            case .idle:
                EmptyView()
            case .end, .capped:
                if historyModel.pager.items.isEmpty {
                    Text(IssueTaskHistoryCopy.noDispatchesInLast30Days).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                }
            }
            if historyModel.pager.phase == .idle, let t = historyModel.ticket, !historyModel.pager.items.isEmpty {
                Button(String(localized: "加载更多")) { Task { await historyModel.loadMore(for: t) } }.buttonStyle(.link)
            }
            Button(String(localized: "返回")) { closeHistory() }.buttonStyle(.link)
        }
    }

    /// 一行历史（M6 §5）：先按 kind 分支；hidden 不显示来源、目标、事件或领取细节；手工行不给再派。
    @ViewBuilder private func historyRow(_ item: IssueTaskHistoryItem, _ o: IssueTaskOptions) -> some View {
        let when = Date(timeIntervalSince1970: Double(item.acceptedAt) / 1000).formatted(date: .abbreviated, time: .shortened)
        VStack(alignment: .leading, spacing: 2) {
            switch item.kind {
            case .hidden:
                Text(IssueTaskHistoryCopy.sourceHidden).font(.caption.weight(.semibold))
            case .manual:
                Text(IssueTaskHistoryCopy.manualTask).font(.caption.weight(.semibold))
            case .github:
                Text(IssueTaskHistoryCopy.title(item, sources: o.sources)).font(.caption.weight(.semibold))
                if let target = IssueTaskHistoryCopy.target(item, options: o) { Text(target).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText) }
                if let note = IssueTaskHistoryCopy.releasedNote(item) { Text(note).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText) }
                if redispatchAllowed(item, o) {
                    Button(IssueTaskHistoryCopy.dispatchAgain) { redispatch(item, o) }.buttonStyle(.link)
                }
            case .unknown:
                EmptyView()
            }
            Text("\(when) · \(IssueTaskHistoryCopy.stateLabel(item))").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
        }
    }

    /// 再派可见性（M6 §5）：Kit 条件、M5 槽为空、来源仍允许（同一 sourceId 在当前清单中）。
    private func redispatchAllowed(_ item: IssueTaskHistoryItem, _ o: IssueTaskOptions) -> Bool {
        let sourceAllowed = item.source?.sourceId.map { sid in o.sources.contains { $0.sourceId == sid } } ?? false
        return IssueRedispatchRule.allowed(item, control: session.canControl, paused: session.device?.paused == true,
                                           dispatchEnabled: o.dispatchEnabled == true,
                                           connected: session.issueTaskBlocker() == nil,
                                           slotState: submitCoordinator.slotState, sourceAllowed: sourceAllowed,
                                           seedReady: redispatchSeed(item, o) != nil)
    }

    /// 再派的新表单起点（F2）：全新草稿，来源为 GitHub；能力与语言同步；意图只在当前可用时采用。
    private func redispatchSeed(_ item: IssueTaskHistoryItem, _ o: IssueTaskOptions) -> IssueTaskDraft? {
        guard item.source?.sourceId != nil else { return nil }
        var fresh = IssueTaskDraft()
        fresh.source = .github
        if session.canControl { fresh.syncDispatchCapability(o) }
        if let raw = item.intent, let intent = IssueTaskIntent(rawValue: raw), fresh.dispatchIntents.contains(raw) {
            fresh.intent = intent
        }
        return fresh
    }

    /// 再派（M6 §5）：回到来源步骤并打开该 Issue 的详情；不调用 rebuildDraft，也不自动采用（需用户点「使用这条 Issue」）。
    private func redispatch(_ item: IssueTaskHistoryItem, _ o: IssueTaskOptions) {
        // F3：点击时复核，不沿用显示时的结果。
        guard redispatchAllowed(item, o), let sid = item.source?.sourceId, let number = item.source?.number,
              let seed = redispatchSeed(item, o) else { return }
        closeHistory()
        receipt = nil          // F1：已受理卡不得在关闭历史后再次显示。
        invalidatePreview()    // L1：换草稿前作废预览。
        draft = seed           // F2：以新草稿为起点，不沿用旧的补充、确认、目标或评论。
        lockedTargetId = nil   // 旧线程锁不得覆盖再派的首选。
        lockAutoUsed = false
        // 再派沿用原目标：候选可用时才选中，不借用线程锁。
        redispatchPreference = IssueTaskHistoryActions.redispatchDraft(item, options: o)?.targetId
            .map { RedispatchPreference(key: IssueTaskBrowseController.IssueKey(sourceId: sid, number: number), targetId: $0) }
        syncLanguage()
        step = .source
        openIssue(IssueTaskBrowseController.IssueKey(sourceId: sid, number: number))
    }

    /// 打开历史：按当前证据取票据并取首屏（M6 R4）。
    /// 关闭历史并复位（M6 R4）：回到打开前的位置（来源步骤或已受理卡），并作废在途结果。
    private func closeHistory() {
        historyShown = false
        historyModel.invalidateInFlight()   // 只作废在途回包，保留行（H2）
    }

    /// 换连接或 sheet 关闭时才完整复位（清行与票据）。
    private func resetHistory() {
        historyShown = false
        historyModel.reset()
    }

    /// 历史票据的基准（H3）：由当前 Options 与会话证据组成；打开与证据变化时都用它。
    private func historyBase(_ o: IssueTaskOptions) -> IssueHistoryTicket {
        IssueHistoryTicket(epoch: session.connectionEpoch, bridgeId: session.state?.bridge?.id ?? "",
                           deviceId: session.device?.id ?? "", viewerKey: o.github.viewerKey,
                           sourceSignature: IssueHistoryTicket.signature(o.sources), sourceId: nil,
                           limit: 20, revision: 0)
    }

    /// G4 只用与当前证据一致的历史票据对应的行（H2）。
    private func historyRowsForEvidence(_ o: IssueTaskOptions) -> [IssueTaskHistoryItem] {
        guard let t = historyModel.ticket, t.epoch == session.connectionEpoch,
              t.bridgeId == (session.state?.bridge?.id ?? ""), t.deviceId == (session.device?.id ?? ""),
              t.viewerKey == o.github.viewerKey, t.sourceSignature == IssueHistoryTicket.signature(o.sources) else { return [] }
        return historyModel.pager.items
    }

    private func openHistory(_ o: IssueTaskOptions) {
        historyShown = true
        let base = historyBase(o)
        historyModel.fetch = { query, cursor in
            guard let transport = session.issueTaskTransport() else { throw IssueTaskBlocked(reason: String(localized: "还没有配对")) }
            return try await transport.issueTaskHistory(query, cursor: cursor)
        }
        Task { await historyModel.start(base) }
    }

    private func sourceSummary(_ o: IssueTaskOptions) -> some View {
        group(String(localized: "需求来源"), footer: nil, stage: .source) {
            if draft.source == .github, let issue = draft.issue {
                Text("#\(issue.number) \(issue.displayTitle)").font(.callout)
            } else {
                Text(draft.title).font(.callout)
            }
            Button("改选来源") { backToSource() }.buttonStyle(.link).disabled(busy || pending != nil)
            // 返回同一已选 Issue 的评论页（M4 §2）：不新建从确认页直达详情的路由，也不计为过期。
            if draft.dispatchV2, draft.source == .github, session.canControl, let issue = draft.issue, let sid = draft.sourceId {
                Button(String(localized: "编辑评论")) {
                    backToSource()
                    openIssue(IssueTaskBrowseController.IssueKey(sourceId: sid, number: issue.number))
                    commentsShown = true
                }
                .buttonStyle(.link).disabled(busy || pending != nil)
            }
        }
    }

    /// 确认步骤（M2 §3）：实际来源、目标与关闭确认，补充与预览只在这里。
    private func reviewSection(_ o: IssueTaskOptions) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            group(String(localized: "执行会话"), footer: nil) {
                Text((targetOptions ?? o).targets.first(where: { $0.targetId == draft.targetId })?.displayTitle ?? String(localized: "未选择"))
                    .font(.callout)
                Button("返回") { backFromReview() }.buttonStyle(.link).disabled(busy || pending != nil)
            }
            if draft.source == .github, let issue = draft.issue, issue.isClosed {
                Text("这个 Issue 已关闭。").foregroundStyle(PalmhelmTheme.warn)
                Toggle("仍要处理这个已关闭的 Issue（不会重新打开 GitHub 上的 Issue）", isOn: $draft.ackClosed)
            }
            if draft.dispatchV2 && !MacSession.v2CreateEnabled {
                Text(IssueTaskDispatchCopy.v2CreateDisabled).font(.caption).foregroundStyle(PalmhelmTheme.warn)
            }
            if draftNeedsLegacyRestart {
                Text(IssueTaskDispatchCopy.draftNeedsLegacyRestart).font(.caption).foregroundStyle(PalmhelmTheme.warn)
                Button(IssueTaskDispatchCopy.restartDraft) { rebuildDraft() }.disabled(busy || pending != nil)
            }
            // 定向 Options 的 gh 暂态：保留来源、目标与草稿，只重查当前来源的候选（§6）。
            if draft.source == .github, !targetedGitHubReady {
                Button(String(localized: "重试")) { Task { await loadTargetOptions() } }
                    .disabled(busy || targetLoading || pending != nil)
            }
            if draft.dispatchV2 { intentSection.disabled(pending != nil) }
            instructionsSection.disabled(pending != nil)
            previewSection
        }
    }

    /// 确认步骤的返回（M2 §1）：有效锁定回来源，否则回目标选择。
    private func backFromReview() {
        guard alive, !busy, pending == nil else { return }
        sourceGate.previewGate.invalidate()
        draft.setPreview(nil)
        step = lockedTargetId != nil ? .source : .target
    }

    /// 回到来源步骤：保留已选目标版本以便核对，但清预览（不计为过期）。
    private func backToSource() {
        guard alive, !busy, pending == nil else { return }
        redispatchPreference = nil
        sourceGate.previewGate.invalidate()
        draft.setPreview(nil)
        step = .source
    }

    // MARK: 来源

    private func sourceSection(_ o: IssueTaskOptions) -> some View {
        group(String(localized: "需求来源"), footer: String(localized: "来源仓库与执行会话分别选择，不会自动匹配。来源只读取，不会写回 GitHub。")) {
            IssueSourceSegment(source: sourceSelection, githubEnabled: IssueTaskRules.githubAvailable(o))
            if sourceSelection.wrappedValue == .github {
                githubSource(o)
            } else if session.canControl {
                // 无可读来源：同一链接输入与提交入口；手工入口保持可用（§3）。
                if o.sources.isEmpty, IssueTaskRules.githubAvailable(o) { emptySourceLinkEntry(o) }
                manualSource
            } else {
                Text("手工需求只能由可控设备填写；此设备只读。").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
            }
        }
    }

    /// 无可读来源时的链接入口：与列表搜索框同一绑定；定位到的详情只在来源步骤临时呈现，「使用这条 Issue」才写草稿。
    @ViewBuilder private func emptySourceLinkEntry(_ o: IssueTaskOptions) -> some View {
        TextField(IssueTaskCopy.filterPlaceholder, text: SwiftUI.Binding(get: { browser.searchText }, set: { browser.searchText = $0 }))
            .onSubmit { Task { await submitSearch(o) } }
        linkNoteView(o)
        faultNotice(.noSources, scope: "list", o)
        if let detail = browser.detail, let identity = browser.detailIdentity { browseDetailView(detail, identity, o) }
    }

    /// 只有可控设备写派发草稿的来源；只读设备只切换浏览来源（指南 §4.2）。
    private var sourceSelection: SwiftUI.Binding<IssueTaskDraft.Source> {
        session.canControl ? $draft.source : $readOnlySource
    }

    // MARK: 来源（浏览与派发来源分开）

    @ViewBuilder private func githubSource(_ o: IssueTaskOptions) -> some View {
        if !IssueTaskRules.githubAvailable(o) {
            // 与其它读取故障同一套呈现：标题、说明、复制命令、重新检查与读屏焦点（O1-014 1）。
            faultNotice(IssueTaskReadFault(githubReason: o.github.reason) ?? .ghUnknown, scope: "github", o)
        } else {
            browseSourcePicker(o)
            if let detail = browser.detail, let identity = browser.detailIdentity {
                browseDetailView(detail, identity, o)
            } else {
                browseListView(o)
            }
            linkNoteView(o)
            if session.canControl, let picked = draft.issue { dispatchSelection(picked) }
        }
    }

    private func filterFlag(_ path: WritableKeyPath<IssueTaskFilter, Bool>) -> SwiftUI.Binding<Bool> {
        SwiftUI.Binding(get: { browser.browseFilter[keyPath: path] }, set: { browser.browseFilter[keyPath: path] = $0 })
    }

    /// 列表行与滚动锚点的稳定 ID：仓库加编号。
    private func anchorID(_ key: IssueTaskBrowseController.IssueKey) -> String { "\(key.sourceId)#\(key.number)" }

    private func rowKey(_ number: Int) -> IssueTaskBrowseController.IssueKey {
        IssueTaskBrowseController.IssueKey(sourceId: browser.browseSourceId ?? "", number: number)
    }

    private func browseSourcePicker(_ o: IssueTaskOptions) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(String(localized: "仓库"), selection: SwiftUI.Binding(
                get: { browser.browseSourceId ?? "" },
                set: { id in
                    let next: String? = id.isEmpty ? nil : id
                    redispatchPreference = nil
                    Task { await browser.setSource(next) }
                })) {
                Text("选择仓库").tag("")
                ForEach(o.sources, id: \.sourceId) { s in Text(s.repo).tag(s.sourceId) }
            }
            .focused($keyboardFocus, equals: .repository)
            if o.github.readV2 {
                PalmhelmSegmentedPicker(title: String(localized: "状态"), options: [
                    (IssueTaskIssueState.open, IssueTaskCopy.openState),
                    (IssueTaskIssueState.closed, IssueTaskCopy.closedState),
                ], selection: SwiftUI.Binding(
                    get: { browser.browseState },
                    set: { state in
                        redispatchPreference = nil
                        Task { await browser.setState(state) }
                    }), segmentWidth: nil)
            }
        }
    }

    /// 列表：搜索与筛选在外层；行与尾部续页哨兵同在一个懒加载栈里（指南 §5.1）。
    private func browseListView(_ o: IssueTaskOptions) -> some View {
        let items = browser.visibleItems
        let counts = browser.labelCounts
        return VStack(alignment: .leading, spacing: 8) {
            TextField(IssueTaskCopy.filterPlaceholder, text: SwiftUI.Binding(get: { browser.searchText }, set: { browser.searchText = $0 }))
                .onSubmit { Task { await submitSearch(o) } }
                .focused($keyboardFocus, equals: .search)
                .onAppear { if keyboardFocus == nil { keyboardFocus = .search } } // 首次进入列表聚焦搜索；分页完成不抢焦点
            // ⌘L 回到搜索框（隐藏按钮只承载快捷键）。
            Button("") { keyboardFocus = .search }.buttonStyle(.automatic)
                .keyboardShortcut("l", modifiers: .command)
                .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            HStack(spacing: 12) {
                Toggle(IssueTaskCopy.assignedToMe, isOn: filterFlag(\IssueTaskFilter.assignedToMe)).disabled(!browser.canUseMeFilters)
                Toggle(IssueTaskCopy.createdByMe, isOn: filterFlag(\IssueTaskFilter.createdByMe)).disabled(!browser.canUseMeFilters)
                Toggle(IssueTaskCopy.recentlyUpdated, isOn: filterFlag(\IssueTaskFilter.recentlyUpdated))
            }
            if !browser.canUseMeFilters && !browser.browse.pager.items.isEmpty {
                Text(IssueTaskCopy.viewerUnknownNotice).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
            }
            if !counts.isEmpty {
                HStack(spacing: 6) {
                    ForEach(counts, id: \.label.name) { c in
                        let key = c.label.name.lowercased()
                        Button("\(c.label.name) \(c.count)") { browser.toggleLabel(key) }
                            .palmhelmButtonStyle(.secondary)
                            .tint(browser.browseFilter.labels.contains(key) ? .accentColor : .secondary)
                    }
                }
            }
            if browser.browse.pager.key != nil {
                Text(IssueTaskCopy.loadedCount(loaded: browser.browse.pager.items.count, matched: items.count))
                    .font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
            }
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(items) { item in
                    let key = rowKey(item.number)
                    Button { userOpenIssue(key) } label: { issueRow(item, selected: keyboardRow == key) }
                        .buttonStyle(.plain)
                        .id(anchorID(key))
                        .accessibilityLabel("Issue \(item.number)，\(item.displayTitle)，\(item.isClosed ? String(localized: "已关闭") : String(localized: "开放"))")
                }
                if browser.browse.pager.key != nil {
                    pagerFooter(o)
                        .onScrollVisibilityChange(threshold: 0.15) { visible in
                            tailVisible = visible
                            requestVisibleTail(browser.tailTicket)
                        }
                }
                if let shown = shownFault() { faultNotice(shown.fault, scope: shown.scope, o) }
            }
            .focusable()
            .focused($keyboardFocus, equals: .list)
            .onKeyPress(.downArrow) { moveRow(by: 1, in: items) }
            .onKeyPress(.upArrow) { moveRow(by: -1, in: items) }
            .onKeyPress(.return) {
                guard let keyboardRow, items.contains(where: { rowKey($0.number) == keyboardRow }) else { return .ignored }
                userOpenIssue(keyboardRow)
                return .handled
            }
            .onChange(of: browser.tailTicket) { _, next in requestVisibleTail(next) }
        }
    }

    private func moveRow(by delta: Int, in items: [IssueTaskListItem]) -> KeyPress.Result {
        guard !items.isEmpty else { return .ignored }
        let keys = items.map { rowKey($0.number) }
        if let current = keyboardRow, let index = keys.firstIndex(of: current) {
            keyboardRow = keys[min(keys.count - 1, max(0, index + delta))]
        } else {
            keyboardRow = delta > 0 ? keys.first : keys.last
        }
        keyboardFocus = .list
        return .handled
    }

    /// 尾部续页：可见且票据仍有效时续一页（同一票据只发一次）；手工「加载更多」保留。
    private func requestVisibleTail(_ ticket: IssueTaskBrowseController.TailTicket?) {
        guard tailVisible, let ticket else { return }
        Task { await browser.loadMore(for: ticket) }
    }

    private func issueRow(_ item: IssueTaskListItem, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("#\(item.number) \(item.displayTitle)").lineLimit(2)
            Text(item.isClosed ? String(localized: "已关闭 · 更新于 \(item.updatedAt.prefix(10))") : String(localized: "开放 · 更新于 \(item.updatedAt.prefix(10))"))
                .font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(4)
        .background(selected ? Color.accentColor.opacity(0.15) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }

    /// 列表底部：加载、续页、页失败（保留已加载条目）、上限提示与结束提示。
    @ViewBuilder private func pagerFooter(_ o: IssueTaskOptions) -> some View {
        switch browser.browse.pager.phase {
        case .loading:
            Text(IssueTaskCopy.loadingMore).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
        case .idle:
            Button(String(localized: "加载更多（第 \(browser.browse.pager.pagesLoaded + 1) 页，最多 5 页）")) { Task { await browser.loadMore() } }
        case .failed:
            // 恢复按钮只在列表底部的故障槽里出现一次（见 shownFault），这里只说明已加载内容仍在。
            Text(IssueTaskCopy.pageFailed(page: browser.browse.pager.pagesLoaded + 1, loaded: browser.browse.pager.items.count))
                .font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
        case .capped:
            Text(IssueTaskCopy.capped(browser.browse.pager.items.count)).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
        case .end:
            Text(browser.browseState == .open ? IssueTaskCopy.allOpenLoaded(browser.browse.pager.items.count) : IssueTaskCopy.allClosedLoaded(browser.browse.pager.items.count))
                .font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
        }
    }

    /// 列表底部唯一的故障槽：列表失败优先，否则为续页失败（同一时刻只显示一个恢复按钮，指南 §5.3）。
    private func shownFault() -> (fault: IssueTaskReadFault, scope: String)? {
        if let fault = browser.notice { return (fault, "list") }
        if case let .failed(fault) = browser.browse.pager.phase { return (fault, "page") }
        return nil
    }

    private func faultToken(_ fault: IssueTaskReadFault, scope: String, _ o: IssueTaskOptions) -> FaultToken {
        let n = IssueTaskCopy.notice(fault, surface: .mac, canManageSources: o.github.canManageSources == true)
        var action = n.action.flatMap { IssueTaskCopy.actionTitle($0) == nil ? nil : $0 }
        // 无来源时「允许读取」只在搜索里提交了未允许链接后出现（§3）。
        if fault == .noSources { action = nil }
        return FaultToken(scope: scope, fault: fault, action: action)
    }

    /// 故障出现时把读屏焦点移到恢复按钮（无按钮则到标题）。等控件挂上后再确认仍是同一故障。
    /// 各作用域当前仍有效的故障（用于焦点移动前核对，指南 §5.3）。
    private func liveFault(_ scope: String, _ o: IssueTaskOptions) -> IssueTaskReadFault? {
        switch scope {
        case "list": return browser.notice
        case "page":
            if case let .failed(fault) = browser.browse.pager.phase { return fault }
            return nil
        case "options": return optionsFault
        case "github": return IssueTaskRules.githubAvailable(o) ? nil : (IssueTaskReadFault(githubReason: o.github.reason) ?? .ghUnknown)
        default: return nil
        }
    }

    private func focusFault(_ token: FaultToken, _ o: IssueTaskOptions) {
        Task { @MainActor in
            await Task.yield()
            guard let live = liveFault(token.scope, o), faultToken(live, scope: token.scope, o) == token else { return }
            if token.action != nil { recoveryFocused = true } else { noticeFocused = true }
        }
    }

    /// 故障呈现：固定标题与说明；动作只调用这一分支真实能执行的恢复（指南 §5.3）。
    @ViewBuilder private func faultNotice(_ fault: IssueTaskReadFault, scope: String, _ o: IssueTaskOptions) -> some View {
        let n = IssueTaskCopy.notice(fault, surface: .mac, canManageSources: o.github.canManageSources == true)
        let token = faultToken(fault, scope: scope, o)
        VStack(alignment: .leading, spacing: 4) {
            Text(n.title).font(.caption.weight(.semibold))
                .accessibilityFocused($noticeFocused)
            if !n.detail.isEmpty { Text(n.detail).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText) }
            if let command = n.command {
                Text(command).font(.caption.monospaced()).textSelection(.enabled)
                Button(IssueTaskCopy.copyCommandTitle) {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(command, forType: .string)
                }
            }
            if let action = token.action, let label = IssueTaskCopy.actionTitle(action) {
                Button(label) { Task { await performAction(action) } }
                    .disabled(isChecking)
                    .focused($keyboardFocus, equals: .recovery)
                    .accessibilityFocused($recoveryFocused)
            }
        }
        .onAppear { focusFault(token, o) }
        .onChange(of: token) { _, _ in focusFault(token, o) }
    }

    /// 详情：正文与评论页签；返回列表（Esc 与按钮）保留列表、筛选、状态与已加载页。
    /// 核对与释放（M6 §3）：当前只走设备路径；按 Kit 的动作投影决定显示哪些按钮。
    @ViewBuilder private func claimActions(card: IssueTaskClaimCard, _ d: IssueTaskDetail, _ o: IssueTaskOptions,
                                           _ identity: IssueTaskBrowseController.DetailIdentity, claim: IssueTaskClaim) -> some View {
        let paused = session.device?.paused == true
        let actions = IssueTaskClaimActions.make(card: card, issueClosed: d.isClosed, macLocal: claimRoute(paused: paused) == .localHook,
                                                 control: session.canControl, paused: paused,
                                                 canManageSources: o.github.canManageSources == true)
        if claimRoute(paused: paused) != nil {
            HStack {
                if actions.canCheck {
                    Button(String(localized: "核对领取")) { if let live = liveClaim(.check, identity) { performClaimAction(.check, identity, frozen: live.0) } }
                        .disabled(claimBusy)
                }
                if actions.canRelease {
                    // 打开确认框时冻结票据；无法冻结（当前证据不满足）则不打开确认框。
                    Button(String(localized: "释放领取"), role: .destructive) {
                        if let live = liveClaim(.release, identity) { releaseFrozen = live.0 }
                    }
                    .disabled(claimBusy)
                }
            }
            .palmhelmButtonStyle(.secondary)
            .confirmationDialog(IssueTaskClaimCopy.releaseConfirmTitle, isPresented: Binding(get: { releaseFrozen != nil }, set: { if !$0 { releaseFrozen = nil } })) {
                Button(String(localized: "释放领取"), role: .destructive) {
                    let frozen = releaseFrozen
                    releaseFrozen = nil
                    if let frozen { performClaimAction(.release, identity, frozen: frozen) }
                }
            } message: { Text(IssueTaskClaimCopy.releaseConfirmBody) }
        }
    }

    /// 路径判定（D5）：按钮可见性与动作共用此一处；localHookVerified 来自来源控制器的同一判定（本机 Hook 已接入）。
    private func claimRoute(paused: Bool) -> IssueClaimRoute? {
        IssueClaimRouteRule.choose(localHookVerified: localClaimReady, remoteControl: session.canControl, paused: paused)
    }

    /// 本机 Hook（M6 §3.1）：由来源控制器的同一判定给出。视图求值只读 localClaimReady，不建控制器（E6）；动作与 .task 中才取真实对象。
    private func localClaimHook() -> (any HookAdmin)? {
        if sourcesController == nil {
            sourcesController = IssueSourcesController(session: session, engine: engine, settings: settings)
        }
        return sourcesController?.localHookAdmin()
    }

    /// 在 .task 与连接变化时刷新本机可用性（E6）。
    private func refreshLocalClaimReady() {
        localClaimReady = localClaimHook() != nil
    }

    /// 执行入口的唯一复核（M6 终审 1）：只读当前会话、Options 与详情；不使用渲染闭包或确认框保存的快照。
    /// 返回 nil：详情不是这个身份、来源代次未应用、卡片不是已领取、或按钮投影不允许这个动作。
    private func liveClaim(_ kind: IssueClaimKind, _ identity: IssueTaskBrowseController.DetailIdentity) -> (IssueClaimTicket, IssueTaskClaim)? {
        guard alive, !isChecking, browser.detailIdentity == identity, let d = browser.detail, let o = options,
              sourceGate.appliedRevision == session.issueSourcesRevision,
              o.sources.contains(where: { $0.sourceId == identity.key.sourceId }) else { return nil }
        let card = IssueTaskClaimCard.make(options: o, detail: d)
        guard case let .claimed(claim) = card else { return nil }
        let paused = session.device?.paused == true
        let localReady = localClaimHook() != nil   // 事件发生时重新判定，不用缓存
        guard let route = IssueClaimRouteRule.choose(localHookVerified: localReady, remoteControl: session.canControl, paused: paused) else { return nil }
        let actions = IssueTaskClaimActions.make(card: card, issueClosed: d.isClosed, macLocal: route == .localHook,
                                                 control: session.canControl, paused: paused,
                                                 canManageSources: o.github.canManageSources == true)
        guard kind == .check ? actions.canCheck : actions.canRelease else { return nil }
        let ep = session.endpoint.map { "\($0.host):\($0.port):\($0.spkiSha256 ?? "")" } ?? ""
        let ticket = IssueClaimTicket(kind: kind, claimId: claim.claimId, generation: claim.generation,
                                      sourceId: identity.key.sourceId, number: identity.key.number,
                                      sourceGeneration: o.sources.first { $0.sourceId == identity.key.sourceId }?.generation,
                                      route: route, epoch: session.connectionEpoch,
                                      bridgeId: session.state?.bridge?.id ?? "", deviceId: session.device?.id ?? "",
                                      canManage: o.github.canManageSources == true, canControl: session.canControl, paused: paused,
                                      viewerKey: o.github.viewerKey,
                                      sourcesRevision: session.issueSourcesRevision,
                                      appliedSourcesRevision: sourceGate.appliedRevision,
                                      controlRevocations: session.controlRevocations, endpoint: ep)
        return (ticket, claim)
    }

    /// 发出一次核对或释放：调度在 Task 中进行，复核在执行入口（IssueClaimExecution）内完成，POST 之前零调用（M6 终审 1）。
    private func performClaimAction(_ kind: IssueClaimKind, _ identity: IssueTaskBrowseController.DetailIdentity, frozen: IssueClaimTicket) {
        Task {
            // D3：同一 Issue 的草稿预览待重新核验；仅在复核通过时作废。
            if draft.issue?.number == identity.key.number, draft.sourceId == identity.key.sourceId, liveClaim(kind, identity) != nil {
                invalidatePreview()
            }
            let startEpoch = session.connectionEpoch
            let revision0 = session.issueSourcesRevision
            let navigation0 = userNavigationRevision
            let ticket0 = openTicket
            guard let result = await IssueClaimExecution.run(kind, frozen: frozen, flight: claimFlight,
                                                             live: { liveClaim(kind, identity) },
                                                             hook: { localClaimHook() },
                                                             transport: { session.issueTaskTransport() }) else { return }
            // 用户已切到别的详情（导航序号变化）时，晚到结果不呈现也不打开，避免抢掉新详情。
            guard alive, session.connectionEpoch == startEpoch, browser.detailIdentity == identity,
                  userNavigationRevision == navigation0, session.issueSourcesRevision == revision0,
                  openTicket == ticket0 else { return }
            let outcome = IssueTaskFlow.claimOutcome(result)
            claimNotice = ClaimReceiptNote(epoch: startEpoch, key: identity.key, sourcesRevision: revision0,
                                           text: IssueTaskClaimCopy.outcome(outcome))
            // D4：是否刷新详情由 Kit 决定；刷新只是 GET。
            if IssueTaskFlow.claimRefreshesDetail(outcome) { openIssue(identity.key) }
        }
    }

    /// 领取卡（M6 R1）：只渲染当前详情身份已校验的数据；未完成读取不渲染「未领取」；持有者名字只在可核验时给出。
    @ViewBuilder private func claimCard(_ d: IssueTaskDetail, _ o: IssueTaskOptions, _ identity: IssueTaskBrowseController.DetailIdentity) -> some View {
        let card = IssueTaskClaimCard.make(options: o, detail: d)
        switch card {
        case .unsupported:
            EmptyView()
        case .historyUnknown:
            Text(IssueTaskClaimCopy.historyUnknown).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
        case .unclaimed:
            Text(IssueTaskClaimCopy.unclaimed).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
            // G4：只用已加载的本设备历史行判断在途或结果未明（不发新查询）。
            if IssueReopenNoteRule.shouldShow(issueOpen: !d.isClosed, card: card, items: historyRowsForEvidence(o),
                                              sourceId: identity.key.sourceId, number: identity.key.number) {
                Text(IssueTaskClaimCopy.reopenNote).font(.caption).foregroundStyle(PalmhelmTheme.warn)
            }
        case let .claimed(claim):
            // 持有者名字只在 holding / needsCheck 时按 targetId 补全；失效或未知时退到 Bridge 给的安全标签（M6 §2）。
            let nameOptions: IssueTaskOptions? = (claim.state == .holding || claim.state == .needsCheck) ? o : nil
            VStack(alignment: .leading, spacing: 2) {
                Text(IssueTaskClaimCopy.stateLabel(claim.state)).font(.caption.weight(.semibold))
                Text(IssueTaskClaimCopy.claimedLine(claim, options: nameOptions)).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                if let checked = IssueTaskClaimCopy.checkedLine(claim.lastCheckedAt) {
                    Text(checked).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                }
                // 已关闭时只说明事实：不从 isClosed 推断已释放（G3），释放以核对结果为准。
                // E5：已关闭时可控优先「核对领取」（closedOnGitHub），只读只说明事实（closedReadOnly）。
                if d.isClosed {
                    Text(session.canControl ? IssueTaskClaimCopy.closedOnGitHub : IssueTaskClaimCopy.closedReadOnly)
                        .font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                }
                claimActions(card: card, d, o, identity, claim: claim)
            }
        }
    }

    private func browseDetailView(_ d: IssueTaskDetail, _ identity: IssueTaskBrowseController.DetailIdentity, _ o: IssueTaskOptions) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { backToList() } label: { Image(systemName: "chevron.left") }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "返回列表"))
            Text("#\(d.number) \(d.displayTitle)").font(.headline)
            HStack(spacing: 8) {
                Text(d.isClosed ? IssueTaskCopy.closedState : IssueTaskCopy.openState)
                if let date = try? Date(d.updatedAt, strategy: .iso8601) {
                    Text("更新于 \(date.formatted(date: .abbreviated, time: .shortened))")
                } else if !d.updatedAt.isEmpty {
                    Text("更新于 \(d.updatedAt)")
                }
            }
            .font(.caption)
            .foregroundStyle(PalmhelmTheme.secondaryText)
            .accessibilityElement(children: .combine)
            if let labels = d.labels, !labels.isEmpty {
                Text(labels.map(\.name).joined(separator: " · ")).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
            }
            claimCard(d, o, identity)
            if let n = claimNotice, n.epoch == session.connectionEpoch, n.key == identity.key, n.sourcesRevision == session.issueSourcesRevision {
                Text(n.text).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
            }
            if o.github.readV2 {
                PalmhelmSegmentedPicker(title: String(localized: "内容"), options: [
                    (false, String(localized: "正文")),
                    (true, String(localized: "评论")),
                ], selection: $commentsShown, segmentWidth: nil)
            }
            if commentsShown && o.github.readV2 {
                commentsView(identity, o)
            } else {
                Text(d.displayBody).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            if session.canControl {
                Button(String(localized: "使用这条 Issue")) { useIssue(d, from: identity) }
                    .palmhelmButtonStyle(.primary)
            }
        }
        .onChange(of: browser.comments.items) { _, _ in reconcileCurrentDetail() }
        .onChange(of: browser.comments.phase) { _, _ in reconcileCurrentDetail() }
    }

    /// 评论：正文与附件链接（点击时才打开并再次核验；不内嵌、不预取）。
    /// 评论可否勾选（M4 §2）：只给可控、v2、当前已选的 GitHub Issue；事件时再核对，不依赖渲染时的快照。
    private func canEditComments(_ identity: IssueTaskBrowseController.DetailIdentity) -> Bool {
        alive && session.canControl && draft.dispatchV2 && pending == nil && !busy && !isChecking
            && draft.source == .github && browser.detailIdentity == identity
            && draft.sourceId == identity.key.sourceId && draft.issue?.number == identity.key.number
            && options?.github.available == true
            && options?.sources.contains(where: { $0.sourceId == identity.key.sourceId }) == true
    }

    /// 对账（M4 §2）：只在已采纳的详情页变化时调用；loading、failed、capped 不是 end，不删缺席项。
    private func reconcileDisplayedComments(_ identity: IssueTaskBrowseController.DetailIdentity) {
        guard alive, session.canControl, draft.dispatchV2, pending == nil, !isChecking,
              browser.detailIdentity == identity, draft.source == .github,
              draft.sourceId == identity.key.sourceId, draft.issue?.number == identity.key.number,
              options?.github.available == true,
              options?.sources.contains(where: { $0.sourceId == identity.key.sourceId }) == true
        else { return }
        let pager = browser.comments
        let removed = draft.reconcileComments(pager.items, complete: pager.phase == .end)
        if removed > 0 { commentNotice = IssueTaskDispatchCopy.commentsRemoved(removed) }
    }

    /// 勾选一条评论（M4 §2）：事件时核对身份与草稿，拒绝旧行回调；新增前要求已选引用都能在当前页对上版本。
    private func toggleDisplayedComment(_ row: IssueTaskComment, from identity: IssueTaskBrowseController.DetailIdentity) {
        guard canEditComments(identity) else { return }
        let loaded = browser.comments.items
        guard let current = loaded.first(where: { $0.id == row.id && $0.version == row.version }) else { return }
        let selected = draft.comments.contains(where: { $0.id == current.id })
        if !selected {
            guard current.canAddToTask, let v = current.version, !v.isEmpty else {
                commentNotice = IssueTaskDispatchCopy.notSelectableCopy
                return
            }
            guard draft.comments.allSatisfy({ ref in
                loaded.contains { $0.id == ref.id && $0.version == ref.version && $0.canAddToTask }
            }) else {
                commentNotice = IssueTaskDispatchCopy.reloadSelectedComments
                return
            }
        }
        switch draft.toggleComment(current, in: loaded) {
        case .added, .removed: commentNotice = nil
        case .limit: commentNotice = IssueTaskDispatchCopy.maxCommentsCopy
        case .notSelectable: commentNotice = IssueTaskDispatchCopy.notSelectableCopy
        }
    }

    private func reconcileCurrentDetail() {
        if let identity = browser.detailIdentity { reconcileDisplayedComments(identity) }
    }

    private func commentsView(_ identity: IssueTaskBrowseController.DetailIdentity, _ o: IssueTaskOptions) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let commentNotice { Text(commentNotice).font(.caption).foregroundStyle(PalmhelmTheme.warn) }
            ForEach(browser.comments.items) { c in
                if canEditComments(identity) {
                    let selected = draft.comments.contains { $0.id == c.id }
                    Toggle(isOn: SwiftUI.Binding(get: { selected }, set: { _ in toggleDisplayedComment(c, from: identity) })) {
                        Text("\(c.author) · \(c.createdAt.prefix(10))").font(.caption)
                    }
                    .disabled(!selected && !c.canAddToTask)
                    .accessibilityHint(c.canAddToTask ? "" : (c.placeholder ?? IssueTaskDispatchCopy.notSelectableCopy))
                }
                VStack(alignment: .leading, spacing: 2) {
                    // 可勾选时作者与日期已在开关标签里读出一次，这里不再重复（读屏去重）。
                    if !canEditComments(identity) {
                        Text("\(c.author) · \(c.createdAt.prefix(10))").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                    }
                    Text(c.displayBody).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    ForEach(c.attachments, id: \.url) { a in
                        if IssueTaskAttachmentRules.openableURL(a.url) != nil {
                            Button(String(localized: "附件（GitHub 上传）")) {
                                if let url = IssueTaskAttachmentRules.openableURL(a.url) { NSWorkspace.shared.open(url) }
                            }
                            .buttonStyle(.link)
                        } else {
                            Text(String(localized: "附件链接不可用")).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                        }
                    }
                }
            }
            if browser.commentsChanged {
                Text(IssueTaskCopy.commentsChanged).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                Button(String(localized: "重新加载")) { Task { await browser.loadComments(.first, for: identity) } }
            } else {
                switch browser.comments.phase {
                case .idle:
                    let hasKey = browser.comments.key != nil
                    Button(Self.idleCommentTitle(hasKey: hasKey)) {
                        Task {
                            if hasKey { await browser.loadComments(.next, for: identity) } else { await loadFirstComments(for: identity) }
                        }
                    }
                case .loading:
                    Text(IssueTaskCopy.loadingMore).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                case let .failed(fault):
                    // 评论临时失败：保留已加载条目，Retry 只重放原 cursor（指南 §2）。
                    let n = IssueTaskCopy.notice(fault, surface: .mac, canManageSources: o.github.canManageSources == true)
                    Text(n.title).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                    Button(IssueTaskCopy.actionTitle(.retry) ?? "") { Task { await browser.loadComments(.retry, for: identity) } }
                case .end:
                    Text(browser.comments.items.isEmpty ? IssueTaskCopy.commentsEmpty : IssueTaskCopy.commentsAllShown(browser.comments.items.count))
                        .font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                case .capped:
                    Text(IssueTaskCopy.commentsPartial(browser.comments.items.count)).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                }
            }
        }
        // 评论首屏：评论视图出现（含从「编辑评论」直接进入）即读第一页；已有 key 或已标记changed 时不重读。
        .onChange(of: identity, initial: true) { _, current in
            Task { await loadFirstComments(for: current) }
        }
    }

    /// 首屏评论的唯一入口：在任务真正执行时复核，已被另一路读过或已离开评论页就不再读（避免清掉已显示的页）。
    private func loadFirstComments(for id: IssueTaskBrowseController.DetailIdentity) async {
        guard alive, commentsShown, browser.detailIdentity == id,
              browser.comments.key == nil, !browser.commentsChanged else { return }
        await browser.loadComments(.first, for: id)
    }

    /// 评论空闲按钮：首屏未加载（无 key）时读第一页；已有首页时续页。
    static func idleCommentRead(hasKey: Bool) -> IssueTaskBrowseController.CommentRead { hasKey ? .next : .first }

    static func idleCommentTitle(hasKey: Bool) -> String {
        hasKey ? String(localized: "加载更多") : String(localized: "加载评论")
    }

    /// 派发已选的 Issue：只在「使用这条 Issue」之后出现（浏览与派发来源分开）。
    private func dispatchSelection(_ issue: IssueTaskDetail) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("#\(issue.number) \(issue.displayTitle)").font(.headline)
            DisclosureGroup(String(localized: "查看来源正文（只读）")) {
                Text(issue.displayBody).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
            // 关闭确认放在确认步骤（M2 §3）；这里只给下一步入口。
            if session.canControl {
                Button("选择会话") { enterTargetStep() }
                    .disabled(busy || pending != nil)
            }
        }
    }

    private var manualSource: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("任务标题（必填，200 字以内）", text: $draft.title)
            TextField("需求描述与验收（必填）", text: $draft.description, axis: .vertical).lineLimit(3...8)
            TextField("参考链接（可选，GitHub Issue 链接）", text: $draft.referenceUrl)
            if !draft.referenceUrl.isEmpty, !IssueTaskRules.validReferenceURL(draft.referenceUrl) {
                Text("参考链接需要是 https://github.com/owner/repo/issues/编号 的形式。").font(.caption).foregroundStyle(.red)
            }
            Text("标为用户提供，不会被当成已读取的 Issue。").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
            if session.canControl {
                Button("选择会话") { enterTargetStep() }
                    .disabled(!IssueTaskRules.manualValid(title: draft.title, description: draft.description) || busy || pending != nil)
            }
        }
    }

    /// 旧格式降级（M4 第 2 轮）：能力位已不支持，而草稿带了 v2 的意图或评论，只能显式重新开始。
    private var draftNeedsLegacyRestart: Bool {
        !draft.dispatchV2 && (draft.intent != .implement || !draft.comments.isEmpty)
    }

    /// 重建草稿：丢弃 Kit 正文、过期正文、Issue、评论、关闭确认与预览；仅保留手工输入与仍合法的目标。
    /// 待核对提交（pending）期间不替换草稿，只作废预览（M4 第 2 轮 rebuildDraft）。
    private func rebuildDraft() {
        invalidatePreview()
        guard pending == nil else { return }
        redispatchPreference = nil
        var fresh = IssueTaskDraft()
        fresh.source = draft.source
        fresh.title = draft.title
        fresh.description = draft.description
        fresh.referenceUrl = draft.referenceUrl
        fresh.instructions = draft.instructions
        if let id = draft.targetId, let version = draft.destinationVersion,
           (targetOptions ?? options)?.targets.contains(where: { $0.targetId == id && $0.destinationVersion == version && $0.usable }) == true {
            fresh.targetId = id
            fresh.destinationVersion = version
        }
        draft = fresh
        commentNotice = nil
        if session.canControl, let options { draft.syncDispatchCapability(options) }
        step = .source
        notice = nil   // R0 L3：重新开始后不残留被拒时的旧提示
    }

    /// 预算提示（M4 §2）：只统计已加载且 id/version 与草稿一致的评论；只提示，不截断、不作为硬拒绝线。
    private var budgetNotice: String? {
        guard draft.dispatchV2, draft.source == .github else { return nil }
        let selected = browser.comments.items.filter { c in draft.comments.contains { $0.id == c.id && $0.version == c.version } }
        let units = IssueTaskBudget.estimate(instructions: draft.instructions, selected: selected)
        guard IssueTaskBudget.nearLimit(units, max: 8000) else { return nil }
        return IssueTaskDispatchCopy.budget(units)
    }

    /// 服务端声明且可解码的意图（M4 §1）：集合外或无法解码的项不出现。
    private var availableIntents: [IssueTaskIntent] {
        IssueTaskIntent.allCases.filter { draft.dispatchIntents.contains($0.rawValue) }
    }

    /// 意图选择：当前选择不可用时明确提示并要求显式重选，不静默改成 implement。
    private var intentSection: some View {
        let available = availableIntents
        return group(String(localized: "意图"), footer: IssueTaskDispatchCopy.intentNote) {
            if available.isEmpty {
                Text(String(localized: "这台 Bridge 没有可用的派发意图，暂不能预览。"))
                    .font(.caption).foregroundStyle(PalmhelmTheme.warn)
            } else {
                if !available.contains(draft.intent) {
                    Text(IssueTaskDispatchCopy.intentUnavailable)
                        .font(.caption).foregroundStyle(PalmhelmTheme.warn)
                }
                PalmhelmSegmentedPicker(title: String(localized: "意图"), options: available.map { ($0, IssueTaskDispatchCopy.intentName($0)) }, selection: $draft.intent, segmentWidth: nil)
                Text(IssueTaskDispatchCopy.intentSummary(draft.intent)).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                Button(IssueTaskDispatchCopy.applySuggestion) { applyIntentSuggestion() }
                    .disabled(!session.canControl || pending != nil || busy || isChecking)
            }
        }
    }

    /// 「应用建议」：只写补充文字；补充为空则填入，已有文字则以段落追加，重复同段不变（M4 §1）。
    private func applyIntentSuggestion() {
        guard alive, session.canControl, draft.dispatchV2, pending == nil, !busy,
              !isChecking, availableIntents.contains(draft.intent) else { return }
        let suggestion = IssueTaskDispatchCopy.intentSuggestion(draft.intent)
        let old = draft.instructions
        if old.split(separator: "\n").contains(where: { String($0) == suggestion }) { return }
        draft.instructions = old.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? suggestion : old + "\n\n" + suggestion
    }

    private var instructionsSection: some View {
        group(String(localized: "本次补充与验收（可选）"), footer: nil) {
            TextField("例如：只处理小屏布局；验收：375pt 下不截字", text: $draft.instructions, axis: .vertical).lineLimit(2...6)
            if let budgetNotice { Text(budgetNotice).font(.caption).foregroundStyle(PalmhelmTheme.warn) }
        }
    }

    // MARK: 预览与确认

    /// 待核对槽的恢复动作（不可读、绑定不符、待核对）：挂在根页，不随步骤移动；门禁与动作不变。
    private var slotRecoverySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if submitCoordinator.slotState == .unreadable {
                // 不可读：不能新建，也不能清除；只给固定说明（O1-106）。
                Text(IssuePendingCopy.unreadable).font(.caption).foregroundStyle(PalmhelmTheme.warn)
            } else if submitCoordinator.slotState == .lost {
                // 绑定不符：只能确认已检查后清除，不能重投（O1-106）。
                Text(IssuePendingCopy.lost).font(.caption).foregroundStyle(PalmhelmTheme.warn)
                Button(String(localized: "已检查，清除这条记录")) {
                    if let k = session.issuePendingSlotKey, let fp = submitCoordinator.slots.lostFingerprint(for: k) {
                        clearLostFrozen = (k, fp, session.connectionEpoch)
                    }
                }
                    .palmhelmButtonStyle(.secondary)
                    .disabled(busy)
                    .confirmationDialog(IssuePendingCopy.clearLostWarning, isPresented: Binding(get: { clearLostFrozen != nil }, set: { if !$0 { clearLostFrozen = nil } })) {
                        Button(String(localized: "清除这条记录"), role: .destructive) {
                            if let f = clearLostFrozen { submitCoordinator.clearLost(fingerprint: f.fingerprint, expecting: f.key, startedEpoch: f.epoch) }
                            clearLostFrozen = nil
                        }
                        .palmhelmPaperPrimary()
                    }
            } else if let pending {
                // 结果未知：只能原样重投核对；只有最近一次确定答复后才显示「放弃」（M5 R1/W3）。
                // 不显示 summary（M5 R1）：只给 Kit 的固定说明。
                Text(IssueTaskDispatchCopy.pendingTitle).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                Text(IssueTaskDispatchCopy.resubmitNote).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                HStack {
                    if pending.record.canDiscard {
                        Button("放弃", role: .destructive) {
                            if let k = session.issuePendingSlotKey { discardFrozen = (k, IssuePendingExpectation(pending)) }
                        }
                        .palmhelmPaperPrimary()
                        .disabled(busy)
                        .confirmationDialog(IssueTaskDispatchCopy.discardWarning, isPresented: Binding(get: { discardFrozen != nil }, set: { if !$0 { discardFrozen = nil } })) {
                            Button("放弃", role: .destructive) { if let f = discardFrozen { discardFrozenRecord(f) } }
                        }
                    }
                    Spacer()
                    // 显式点击才重投（不绑定 Return）；忙时禁用。
                    Button("重新核对") { startReplay(pending) }
                        .palmhelmButtonStyle(.primary)
                        .disabled(session.issueTaskBlocker() != nil)
                }
            }
            if step != .review, let notice { Text(notice.text).foregroundStyle(.red) }
        }
    }

    private var previewSection: some View {
        group(String(localized: "预览确认"), footer: nil, stage: .review) {
            if let blocker = session.issueTaskBlocker() {
                Text(blocker).foregroundStyle(PalmhelmTheme.secondaryText).accessibilityLabel("暂不能派发：\(blocker)")
            }
            if submitCoordinator.slotState == .noIdentity {
                // 没有已认证的 Bridge 或设备：不读不写任何槽（O1-117 L4）。
                Text(IssuePendingCopy.noIdentity).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
            } else if submitCoordinator.slotState == .unreadable || submitCoordinator.slotState == .lost || pending != nil {
                // 待核对、不可读、绑定不符的恢复动作已在根页（slotRecoverySection）；这里不重复渲染。
            } else if let preview = draft.preview {
                Text(preview.text).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("待发送内容：\(preview.text)")
                Text("服务端按固定模板生成；确认后会话忙时排队，空闲后发送。").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                HStack {
                    Button("重新预览") { Task { await makePreview() } }
                        .disabled(session.issueTaskBlocker() != nil)
                    Spacer()
                    // 确认只在 ⌘↩ 或点击时发起；Return 不再等同于发送。
                    Button("确认并发送") { startConfirm() }
                        .keyboardShortcut(.return, modifiers: [.command])
                        .palmhelmButtonStyle(.primary)
                        .disabled(!canActOnDraft)
                }
            } else {
                // 过期由 Kit 的草稿给出（任一字段改动即作废；旧正文只作对照，不能确认）。
                if let field = draft.expiredBy {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(IssueTaskDispatchCopy.expiredTitle).font(.caption.weight(.semibold)).foregroundStyle(PalmhelmTheme.warn)
                        Text(IssueTaskDispatchCopy.expiredText(field)).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                    }
                }
                if draft.templateNeedsNewerBridge { Text(IssueTaskRules.templateUpgradeCopy).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText) }
                Button("预览待发内容") { Task { await makePreview() } }
                    .disabled(!draft.readyForPreview || session.issueTaskBlocker() != nil || busy)
            }
            if let notice { Text(notice.text).foregroundStyle(.red) }
        }
    }

    /// 已受理卡：只说明已受理，不把受理当作送达或执行成功；「查看任务」才定位到该会话（M2 §5 的降级：打开线程）。
    private func acceptedCard(_ r: AcceptedReceipt) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("已受理").font(.headline)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($stageFocus, equals: .accepted)
            // 410（M4 R4）：已受理但没有 eventKey，无法定位任务，不给「查看任务」；原会话仍可用时给「打开会话」。
            if r.eventKey.isEmpty {
                Text(IssueTaskRules.errorCopy(.refused(code: "receipt_expired", recovery: .none)))
                    .font(.callout).foregroundStyle(PalmhelmTheme.secondaryText)
            } else {
                Text("任务已进入会话队列。Palmhelm 只读 GitHub，这次不会修改 Issue。")
                    .font(.callout).foregroundStyle(PalmhelmTheme.secondaryText)
            }
            let threadUsable = (targetOptions ?? options)?.targets.contains { $0.targetId == r.targetId && $0.usable } == true
            HStack {
                Button("完成") { dismiss() }
                // 已受理页也能打开派发历史（M6 R4 / O1-154）。
                if let options, IssueTaskRules.historySupported(options) {
                    Button(IssueTaskHistoryCopy.historyTitle) { openHistory(options) }.buttonStyle(.link)
                }
                Spacer()
                if !r.eventKey.isEmpty {
                    Button("查看任务") { onViewTask(r); dismiss() }
                        .palmhelmButtonStyle(.primary)
                } else if threadUsable {
                    Button("打开会话") { session.openThread(r.targetId); dismiss() }
                        .palmhelmButtonStyle(.primary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func stageTitle(_ title: String, _ stage: StageFocus?) -> some View {
        let text = Text(title).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
        if let stage { text.accessibilityFocused($stageFocus, equals: stage) } else { text }
    }

    /// 当前实际渲染的阶段（只读设备停在来源步骤；受理后只显示受理卡）。
    private var visibleStage: StageFocus {
        if receipt != nil { return .accepted }
        guard session.canControl else { return .source }
        switch step {
        case .source: return .source
        case .target: return .target
        case .review: return .review
        }
    }

    /// 阶段变化后下一轮再移动焦点：视图已挂载，且迟到的旧阶段或换连接不抢焦点（§5）。
    private func requestStageFocus(_ next: StageFocus) {
        let epoch = session.connectionEpoch
        Task { @MainActor in
            guard IssueTaskStageFocusRule.shouldMove(requested: next, current: visibleStage,
                                                     requestedEpoch: epoch, currentEpoch: session.connectionEpoch,
                                                     alive: alive) else { return }
            stageFocus = next
        }
    }

    private func group<Content: View>(_ title: String, footer: String?, stage: StageFocus? = nil, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            stageTitle(title, stage)
            content()
            if let footer { Text(footer).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 网络与动作（每个异步结果都先核对票据与连接代次）

    /// 把异步操作的结果收成 Result（Result 的同步初始化器不接受异步闭包）。
    private func attempt<T>(_ operation: () async throws -> T) async -> Result<T, Error> {
        do { return .success(try await operation()) } catch { return .failure(error) }
    }

    /// 首次读取选项：成功后预选目标与来源，并交给控制器应用（同一入口也服务于重新检查）。
    /// 应用新选项：先按撤源或账号变化清理草稿与浏览，再设置选项，最后按需要重读列表。
    /// 来源广播（本端或别处的增删）：同步作废列表、详情、候选与预览，再统一读取最新选项（M1–M3 §2）。
    private func sourceListDidChange() {
        guard alive else { return }
        sourceGate.sourceListDidChange()
        openTicket += 1
        browser.invalidateForRecheck()
        restoreAnchor = nil
        commentsShown = false
        invalidateTargetQuery()
        if draft.source == .github { invalidatePreview() }
        Task { await requestOptions(recheck: false) }
    }

    private func installOptions(_ next: IssueTaskOptions, strict: Bool = false) async {
        invalidateTargetQuery()
        let isFirst = options == nil
        // 已选来源的行消失，或（严格时）代次变化：清空所选 Issue 与目标，回来源步骤（同 ID 不等于同一代）。
        if let previousOptions = options, draft.source == .github, let sid = draft.sourceId,
           !IssueTaskSourceRevisionRule.selectedSourceStillSame(
               sourceId: sid, previous: previousOptions.sources.first { $0.sourceId == sid }, fresh: next.sources, requireGeneration: strict) {
            clearGitHubSelection()
            notice = LText(String(localized: "来源已变化，请重新选择 Issue。"))
        }
        options = next
        // 远程选项明确拒绝管理：撤掉已验证范围，按钮不得残留亮起（有管理权限时不做任何事）。
        if settings.connectionMode == .remote, next.github.canManageSources != true {
            sourcesController?.remoteManagementRevoked()
        }
        // H3：历史打开期间证据变化（账号或来源签名）：按新证据重读首屏。
        if historyShown, let t = historyModel.ticket,
           t.viewerKey != next.github.viewerKey || t.sourceSignature != IssueHistoryTicket.signature(next.sources) {
            let base = historyBase(next)
            Task { await historyModel.start(base) }
        }
        if isFirst {
            // 首读：默认来源与线程锁定的预选（原 loadOptions 的语义，现与其它读取走同一入口）。
            draft.source = IssueTaskRules.defaultSource(next)
            readOnlySource = draft.source
            if let lockedTargetId, let t = next.targets.first(where: { $0.targetId == lockedTargetId && $0.usable }) {
                draft.targetId = t.targetId
                draft.destinationVersion = t.destinationVersion
            }
        }
        optionsFault = nil
        loadError = nil
        syncLanguage()
        // M4 §1：能力位与服务端意图集合按 Kit 对账；只读设备不写草稿。
        if session.canControl { draft.syncDispatchCapability(next) }
        browser.applyOptions(next)
        refreshTargetQueryIfNeeded()
        if browser.browseSourceId != nil { await browser.startList() }
    }

    /// 显式重新检查，或派发失败后的选项刷新：一次读取捕获连接与选项序号，匹配后才应用。
    private func requestOptions(recheck: Bool) async {
        guard !isChecking, session.issueTaskTransport() != nil else { return }
        isChecking = true
        optionsTicket += 1
        let ticket = optionsTicket
        let epoch = session.connectionEpoch
        defer { if ticket == optionsTicket { isChecking = false } }
        if recheck {
            invalidateTargetQuery()
            openTicket += 1
            commentsShown = false
            restoreAnchor = nil
            browser.invalidateForRecheck()
            if draft.source == .github { clearGitHubSelection() }
        }
        do {
            // 广播排空在加载器里完成：返回的结果只可能属于读取结束时的当前代次（M1–M3 §2）。
            // 登记代次与安装都只在票据仍当前时发生（过期结果不登记，M1–M3 §2）。
            guard let fetched = try await sourceGate.fetchOptions(optionsLoader, recheck: recheck, stillCurrent: {
                alive && epoch == session.connectionEpoch && ticket == optionsTicket
            }) else { return }
            await installOptions(fetched.options, strict: fetched.strict)
            Task { @MainActor in consumeReopenAfterAllow() }   // 放到本次读取返回之后，避开 isChecking 门禁
        } catch {
            guard alive, epoch == session.connectionEpoch, ticket == optionsTicket else { return }
            // 已有选项时只显示故障（保留旧内容，浏览保持冻结直到下一次成功读取）；首次读取失败才整页错误。
            if options == nil {
                if IssueTaskFlow.classify(error) == .legacyBridge { unsupported = true } else { loadError = LText(IssueTaskRules.errorCopy(IssueTaskFlow.classify(error))) }
            } else {
                optionsFault = IssueTaskReadFault.classify(error)
            }
        }
    }

    /// 证据失效：未授权清 GitHub 选择并提示；来源不可读或变化时清对应选择。暂态故障不会走到这里。
    private func handleEvidenceLost(_ fault: IssueTaskReadFault, _ origin: IssueTaskBrowseController.ReadOrigin) {
        let touchesSource: Bool
        switch origin {
        case let .list(sid): touchesSource = sid == draft.sourceId
        case let .detail(key): touchesSource = key.sourceId == draft.sourceId
        }
        if fault == .unauthorized || touchesSource { refreshTargetQueryIfNeeded() }
        switch fault {
        case .unauthorized:
            clearGitHubSelection()
            optionsFault = .unauthorized
        case .repoUnreadable, .sourceChanged:
            if case let .detail(key) = origin, draft.sourceId == key.sourceId, draft.issue?.number == key.number {
                clearGitHubSelection()
            }
        default:
            break
        }
    }

    private func invalidatePreview() {
        sourceGate.previewGate.invalidate()
        draft.setPreview(nil)
    }

    /// Esc 顺序：历史 → 详情回列表（保留筛选与锚点）→ 列表态清空搜索 → 关闭。
    enum EscapeStep: Equatable { case closeHistory, backToList, clearSearch, dismiss }

    static func escapeStep(historyShown: Bool, hasDetail: Bool, hasSearch: Bool) -> EscapeStep {
        if historyShown { return .closeHistory }
        if hasDetail { return .backToList }
        if hasSearch { return .clearSearch }
        return .dismiss
    }

    /// 已提交的未允许链接旁，仅在控制器已验证写入范围时给「允许读取…」；点击时 presentAllowRepo 仍复核。
    static func offersAllowRepo(committed: AllowLocation?, current: AllowLocation?, hasWriteScope: Bool) -> Bool {
        guard let committed, committed == current else { return false }
        return hasWriteScope
    }

    /// 推荐理由的显式映射：每种理由一条文案，新增理由时编译器强制补齐。
    static func reasonText(_ r: IssueTaskRecommendReason) -> String {
        switch r {
        case .sameRepo: return IssueTaskCopy.sameRepoReason
        case .lastDispatched: return IssueTaskCopy.lastDispatchedReason
        case .claimHolder: return IssueTaskClaimCopy.claimedHere
        }
    }

    private func handleEscape() {
        switch Self.escapeStep(historyShown: historyShown, hasDetail: browser.detail != nil, hasSearch: !browser.searchText.isEmpty) {
        case .closeHistory: closeHistory()
        case .backToList: backToList()
        case .clearSearch: browser.searchText = ""
        case .dismiss: dismiss()
        }
    }

    /// 未允许链接的提示；仅在已提交且仍是同一位置时给「允许读取…」。
    @ViewBuilder private func linkNoteView(_ o: IssueTaskOptions) -> some View {
        let current = unallowedLocation(o)
        if let loc = committedUnallowed, loc == current {
            Text(IssueTaskCopy.notAllowed(repo: loc.repo)).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
            // 按控制器已验证的写入范围显示；点击时 presentAllowRepo 仍复核。
            if Self.offersAllowRepo(committed: committedUnallowed, current: current,
                                    hasWriteScope: sourcesController?.writeScope != nil) {
                Button(IssueTaskCopy.actionTitle(.allowRepo) ?? String(localized: "允许读取…")) { Task { await presentAllowRepo() } }
                    .buttonStyle(.link)
            }
        } else if let note = browser.linkNote {
            Text(note).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
        }
    }

    private func clearGitHubSelection() {
        invalidatePreview()
        invalidateTargetQuery()
        redispatchPreference = nil
        draft.sourceId = nil
        draft.issue = nil
        draft.ackClosed = false
        step = .source
    }

    /// 打开一个 Issue：只能打开当前允许的仓库；票据失效的旧动作不会打开（指南 §3）。
    private func openIssue(_ key: IssueTaskBrowseController.IssueKey) {
        guard alive, !isChecking, options?.sources.contains(where: { $0.sourceId == key.sourceId }) == true else { return }
        openTicket += 1
        let ticket = openTicket
        commentsShown = false
        restoreAnchor = key
        keyboardRow = key
        Task {
            guard alive, ticket == openTicket, !isChecking else { return }
            await browser.openDetail(key)
        }
    }

    /// 搜索框 Return：只定位（普通词不请求）。定位到的 Issue 直接打开，不改变列表。
    private func submitSearch(_ o: IssueTaskOptions) async {
        userNavigationRevision += 1
        guard let key = browser.locate(browser.searchText, sources: o.sources) else {
            committedUnallowed = unallowedLocation(o)
            if committedUnallowed != nil {
                if sourcesController == nil {
                    sourcesController = IssueSourcesController(session: session, engine: engine, settings: settings)
                }
                Task { await sourcesController?.reload() }
            }
            return
        }
        committedUnallowed = nil
        redispatchPreference = nil
        openIssue(key)
    }

    /// 用户主动打开详情（点击或键盘）：推进导航序号，使旧的允许后重开失效。
    private func userOpenIssue(_ key: IssueTaskBrowseController.IssueKey) {
        userNavigationRevision += 1
        redispatchPreference = nil
        if claimNotice?.key != key { claimNotice = nil }
        openIssue(key)
    }

    /// 当前输入是否是来源外的链接：只由解析结果决定，不读本地化提示文字。
    private func unallowedLocation(_ o: IssueTaskOptions) -> AllowLocation? {
        guard let locator = IssueTaskLocator.parse(browser.searchText),
              case let .repoNotAllowed(repo, number) =
                  locator.resolve(currentSourceId: browser.browseSourceId, sources: o.sources)
        else { return nil }
        return AllowLocation(epoch: session.connectionEpoch, repo: repo, number: number)
    }

    /// 允许读取成功、新 Options 已应用后，只重开确认时的那一个 Issue（一次性）。
    private func consumeReopenAfterAllow() {
        guard alive, let intent = reopenAfterAllow, let options else { return }
        if intent.navigationRevision != userNavigationRevision { reopenAfterAllow = nil; return }
        guard IssueTaskReopenRule.shouldReopen(
                intentEpoch: intent.location.epoch, currentEpoch: session.connectionEpoch,
                intentNavigation: intent.navigationRevision, currentNavigation: userNavigationRevision,
                parsed: IssueTaskLocator.parse(browser.searchText),
                intentRepo: intent.location.repo, intentNumber: intent.location.number,
                sourceOptionsCurrent: sourceGate.optionsCurrent, applied: sourceGate.appliedRevision,
                intentRevision: intent.revision),
              case let .read(sourceId, number) = IssueTaskLocator
                  .link(repo: intent.location.repo, number: intent.location.number)
                  .resolve(currentSourceId: nil, sources: options.sources)
        else { return }
        reopenAfterAllow = nil
        openIssue(.init(sourceId: sourceId, number: number))
    }

    /// 「使用这条 Issue」：唯一写派发来源的入口。需要可控设备、详情身份仍为当前，且仓库仍在允许清单中。
    private func useIssue(_ item: IssueTaskDetail, from identity: IssueTaskBrowseController.DetailIdentity) {
        guard session.canControl, browser.detailIdentity == identity, item.number == identity.key.number,
              options?.sources.contains(where: { $0.sourceId == identity.key.sourceId }) == true else { return }
        draft.source = .github
        if draft.sourceId != identity.key.sourceId {
            // 换来源：先丢弃上一来源的候选，等本来源的候选到达再对账（R2）。
            targetOptions = nil
            targetFault = nil
        }
        draft.sourceId = identity.key.sourceId
        draft.issue = item
        draft.ackClosed = false
        if redispatchPreference?.key != identity.key { redispatchPreference = nil }
        // 已确认来源 → 目标步骤（候选由 sourceId 变化触发读取，锁定在候选到达后对账）。
        enterTargetStep()
    }

    /// 返回列表：保留筛选、状态与已加载页；列表恢复后滚回原行（见 body 的 onChange）。
    private func backToList() {
        userNavigationRevision += 1
        openTicket += 1
        browser.closeDetail()
        commentsShown = false
        claimNotice = nil
        redispatchPreference = nil
    }

    /// 允许读取（M3 §7）：只对输入里链接的仓库打开确认；不在派发 sheet 里直接移除（移除只在设置页）。
    /// 只有本机，或远程且拥有管理权限时才给出确认；其余只提示到设置页。
    private func presentAllowRepo() async {
        let noSuchLink = LText(String(localized: "请在设置里添加这个仓库。"))
        guard let options, let loc = committedUnallowed, loc.epoch == session.connectionEpoch,
              unallowedLocation(options) == loc else {
            notice = noSuchLink
            return
        }
        if sourcesController == nil {
            sourcesController = IssueSourcesController(session: session, engine: engine, settings: settings)
        }
        guard let c = sourcesController else { return }
        let epoch = session.connectionEpoch
        await c.reload()
        // 权限补读有 await：返回后仍须存活、同连接、输入仍指向同一定位，才打开确认（§3）。
        guard alive, epoch == session.connectionEpoch, let current = self.options,
              unallowedLocation(current) == loc else { return }
        guard let scope = c.writeScope else {
            notice = LText(String(localized: "这台设备没有管理 GitHub 来源的权限，请在设置里处理。"))
            return
        }
        allowRepo = AllowIntent(location: loc, scope: scope)
    }

    private func performAction(_ action: IssueTaskNoticeAction) async {
        switch action {
        case .recheck: await requestOptions(recheck: true)
        case .retry:
            // 选项读取失败：重读选项（不重置浏览）；其它故障交给控制器按原对象重试。
            if optionsFault != nil {
                await requestOptions(recheck: false)
            } else if targetFault != nil {
                await loadTargetOptions()
            } else {
                await browser.retryAfterFault()
            }
        case .reload: await browser.startList()
        case .allowRepo: await presentAllowRepo()
        case .upgradeBridge, .repair: break // 升级与修复由设置页与提示给出
        }
    }

    private func makePreview() async {
        syncLanguage()
        // 只读或正在刷新选项时不发预览；预览票据让降权或换票后迟到的回包不再显示（指南 §4.2）。
        guard alive, session.canControl, !isChecking, draft.source != .github || targetedGitHubReady,
              let req = draft.previewRequest(), session.issueTaskBlocker() == nil else { return }
        guard submitGate.reserve() else { return }
        defer { submitGate.release() }
        let started = scope()
        guard let result = await submitCoordinator.requestPreview(req, ticket: sourceGate.previewGate, canControl: { session.canControl }) else { return }
        guard alive else { return }
        switch IssueTaskFlow.resolve(result, started: started, current: scope()) {
        case let .value(p):
            // 回包须与发起时的目的地与来源版本一致；否则不采纳，要求重新预览（M2 §3 expectation 对比）。
            // M4 P2：v2 回包须与所发的模板版本、意图一致，且带非空 digest 与 previewVersion；不符则不采纳（v1 没有这些字段，照旧）。
            guard p.destinationVersion == req.destinationVersion,
                  draft.source != .github || p.sourceVersion == draft.issue?.sourceVersion,
                  IssueTaskPreviewValidity.v2Matches(request: req, preview: p) else {
                invalidatePreview()
                notice = LText(req.templateVersion == nil
                    ? IssueTaskDispatchCopy.previewEvidenceChanged
                    : IssueTaskDispatchCopy.regeneratePreview)
                return
            }
            draft.acceptPreview(p, startedAt: started.draft) // 草稿在途被改过则丢弃（A1-190 F1）
            notice = nil
        case let .failed(failure):
            draft.setPreview(nil) // 失败即作废：旧正文不得继续表示为已核验
            // M4 R2：413 prompt_too_large 给出按是否带评论区分的说明，本地草稿保留，不自动截断。
            if case .refused(code: "prompt_too_large", _) = failure {
                notice = LText(IssueTaskRules.tooLargeCopy(hasComments: !req.comments.isEmpty))
                return
            }
            notice = LText(IssueTaskRules.errorCopy(failure))
            await apply(recovery: failure, started: started)
        case .discarded: return
        }
    }

    /// 当前草稿与连接的作用域：读取结果必须与发起时一致（A1-190 F1）。
    private func scope() -> IssueTaskScope { IssueTaskScope(epoch: session.connectionEpoch, draft: draft.revision) }

    /// 放弃结果未知的请求：按确认框打开时冻结的键与身份清除，并清空说明（在 sheet 内显示）。
    private func discardFrozenRecord(_ f: (key: IssuePendingSlotKey, expect: IssuePendingExpectation)) {
        discardFrozen = nil
        submitCoordinator.discard(frozenKey: f.key, expecting: f.expect)
        notice = nil
    }

    /// 派发确认的同步门禁（L1，m2 §3 canActOnDraft）：步骤、控制权、在途、来源与目标仍是当前有效的（未置灰）。
    /// 按钮的禁用与这里同源，确认的请求也在同步阶段构造。
    private var selectedSourceIsCurrent: Bool {
        if draft.source == .manual { return true }
        guard let id = draft.sourceId, draft.issue != nil, let o = options else { return false }
        return o.github.available && o.sources.contains { $0.sourceId == id }
    }

    private var selectedTargetIsCurrent: Bool {
        guard let id = draft.targetId, let version = draft.destinationVersion else { return false }
        if let lockedTargetId, lockedTargetId != id { return false }
        let snapshot = draft.source == .github ? targetOptions : options
        guard let snapshot else { return false }
        guard !claimUnverifiable(snapshot) else { return false }
        let groups = IssueTaskTargets.group(snapshot, requestedSourceId: draft.source == .github ? draft.sourceId : nil,
                                            claim: currentClaim(snapshot))
        return (groups.recommended + groups.others).contains {
            $0.id == id && $0.blockedReason == nil && $0.target.usable && $0.target.destinationVersion == version
        }
    }

    /// GitHub 草稿可否预览/确认：基础与定向 Options 都须报 gh 可用且仍含该来源（§6）。
    private var targetedGitHubReady: Bool {
        sourceGate.gitHubReady(base: options, targeted: targetOptions, sourceId: draft.sourceId, hasIssue: draft.issue != nil)
    }


    /// 来源、目标、预览与权限都仍有效（不含 sheet 忙态）：点击与协调器复核共用（A1 #2）。
    private var draftEvidenceIsCurrent: Bool {
        alive && step == .review && session.canControl && !isChecking && !targetLoading
            && (!draft.dispatchV2 || MacSession.v2CreateEnabled) && (draft.source != .github || targetedGitHubReady)
            && selectedSourceIsCurrent && selectedTargetIsCurrent && session.issueTaskBlocker() == nil
            && sourceGate.appliedRevision == session.issueSourcesRevision
            && draft.preview.map(IssueTaskRules.canConfirm(preview:)) == true
    }

    private var canActOnDraft: Bool {
        draftEvidenceIsCurrent && !busy && pending == nil && submitCoordinator.slotState == .empty
    }

    /// 点击时冻结的确认证据（A1 #2）；协调器在 reserve 与 POST 之前用同一函数复核。
    private func liveConfirmTicket() -> IssueConfirmTicket? {
        guard let p = draft.preview else { return nil }
        let snapshot = draft.source == .github ? targetOptions : options
        return IssueConfirmTicket(epoch: session.connectionEpoch, draftRevision: draft.revision,
                                  previewDigest: p.textDigest, previewVersion: p.previewVersion,
                                  sourcesRevision: session.issueSourcesRevision, appliedSourcesRevision: sourceGate.appliedRevision,
                                  targetVersion: snapshot?.targets.first { $0.targetId == draft.targetId }?.destinationVersion,
                                  controlRevocations: session.controlRevocations)
    }

    /// 单飞（M2 §4，L1）：同步门禁通过后才占用 gate，并在同一步构造请求；忙时或不满足门禁时不发出任何请求。
    private func startConfirm() {
        guard canActOnDraft, submitGate.reserve() else { return }
        syncLanguage()
        guard let preview = draft.preview, IssueTaskRules.canConfirm(preview: preview),
              let request = draft.createRequest(clientMsgId: UUID().uuidString.lowercased()),
              let targetId = draft.targetId,
              let summary = preview.text.components(separatedBy: "\n").first,
              let frozen = liveConfirmTicket() else {
            submitGate.release()
            return
        }
        let startedEpoch = session.connectionEpoch
        let stillCurrent: () -> Bool = { draftEvidenceIsCurrent && liveConfirmTicket() == frozen }
        Task { defer { submitGate.release() }; await runSubmit(request, summary: summary, targetId: targetId, startedEpoch: startedEpoch, stillCurrent: stillCurrent) }
    }

    /// 原样重投：只使用上一次未知结果保存的完整请求，不重建 UUID 或摘要。
    private func startReplay(_ expected: IssuePendingEnvelope) {
        guard alive, pending == expected, submitGate.reserve() else { return }
        let startedEpoch = session.connectionEpoch
        Task {
            defer { submitGate.release() }
            let outcome = await submitCoordinator.replay(expected, startedEpoch: startedEpoch, alive: { alive })
            await handleSubmitOutcome(outcome, targetId: expected.targetId, first: false)
        }
    }

    /// 首次提交：门禁与状态由协调器决定；这里只按结果更新界面（M1–M3 §4）。
    private func runSubmit(_ req: IssueTaskRequest, summary: String, targetId: String, startedEpoch: Int, stillCurrent: () -> Bool) async {
        let outcome = await submitCoordinator.submit(req, summary: summary, targetId: targetId, startedEpoch: startedEpoch,
                                                     alive: { alive }, stillCurrent: stillCurrent)
        await handleSubmitOutcome(outcome, targetId: targetId, first: true)
    }

    private func handleSubmitOutcome(_ outcome: IssueTaskSubmitCoordinator.Outcome, targetId: String, first: Bool) async {
        if let text = submitCoordinator.notice { notice = LText(text) }
        switch outcome {
        case let .accepted(eventKey, epoch):
            notice = nil
            // 受理后停留在回执卡（不自动关闭）；sheet 已离开时受理结果已由协调器落账。
            if alive { receipt = AcceptedReceipt(epoch: epoch, targetId: targetId, eventKey: eventKey) }
        case let .receiptExpired(epoch):
            // 410：已受理但拿不到 eventKey；说明已由协调器给出，卡片不显示「查看任务」（M4 R3/R4）。
            if alive { receipt = AcceptedReceipt(epoch: epoch, targetId: targetId, eventKey: "") }
        case .unknown:
            // 已关闭：待核对记录已在槽里（M5），下次打开时显示，不弹「派发未确认」。
            break
        case let .refused(failure):
            if first {
                draft.setPreview(nil) // 确认被拒：作废预览，重新预览后才能再发
                await apply(recovery: failure, started: IssueTaskScope(epoch: session.connectionEpoch, draft: draft.revision))
            }
        case .blocked, .noRequest:
            break
        }
    }

    /// 失败后的恢复（R4）：需要更新的版本先重新读取，用户仍须重新预览并显式确认。
    private func apply(recovery failure: IssueTaskFailure, started: IssueTaskScope) async {
        guard case let .refused(code, recovery) = failure else { return }
        switch recovery {
        case .none, .repreview:
            return
        case .refreshDetail:
            guard let transport = session.issueTaskTransport(), let issue = draft.issue, let sourceId = draft.sourceId else { return }
            let revision = session.issueSourcesRevision
            let result = await attempt { try await transport.issueTaskDetail(sourceId: sourceId, number: issue.number) }
            // 回包后复核：仍是同一连接、同一来源代次、同一 Issue；否则结果只留给已过期的上下文。
            guard alive, session.canControl, session.issueSourcesRevision == revision,
                  draft.sourceId == sourceId, draft.issue?.number == issue.number else { return }
            if case let .value(d) = IssueTaskFlow.resolve(result, started: started, current: scope()) {
                draft.ackClosed = false
                draft.issue = d
                // 调用方已写好的拒绝原因（如持有者标签）不被覆盖；只有来源变化才说明 Issue 已更新。
                if code == "source_changed" {
                    notice = LText(String(localized: "Issue 已更新，请确认新内容后重新预览。"))
                }
            }
        case .refreshOptions:
            // M4 R5：经 requestOptions 走 loader 排空与 sourceGate 登记代次，与其它选项入口同一路；不比较草稿版本。
            await requestOptions(recheck: false)
            guard alive, session.connectionEpoch == started.epoch else { return }
            draft.targetId = nil
            draft.destinationVersion = nil
            notice = LText(String(localized: "执行会话已变化，请重新选择。"))
        }
    }
}

/// 来源分段：GitHub 不可用时该段真正禁用（不可点、读屏说明原因），手工需求始终可用。
/// 需求来源切换的唯一规则：GitHub 不可用时拒绝切到 GitHub，其余请求照常接受。
enum IssueSourceSelectionRule {
    static func accepted(requested: IssueTaskDraft.Source, current: IssueTaskDraft.Source, githubEnabled: Bool) -> IssueTaskDraft.Source {
        requested == .github && !githubEnabled ? current : requested
    }
}

private struct IssueSourceSegment: View {
    let source: SwiftUI.Binding<IssueTaskDraft.Source>
    let githubEnabled: Bool

    var body: some View {
        if PalmhelmThemeStore.shared.tokens.components != nil {
            // 纸感：与其他分段同一控件；GitHub 不可用时整段禁用（PalmhelmSegmented 不支持单段禁用）
            // 不整段禁用：不可用时仍可读、仍可切到手工需求；只拦截切到 GitHub 的写入（O1-077 M3）。
            PalmhelmSegmented(options: [(IssueTaskDraft.Source.github, "GitHub Issue"), (.manual, String(localized: "手工需求"))],
                              selection: SwiftUI.Binding(get: { source.wrappedValue }, set: { v in
                                  source.wrappedValue = IssueSourceSelectionRule.accepted(requested: v, current: source.wrappedValue, githubEnabled: githubEnabled)
                              }), segmentWidth: nil)
                .accessibilityHint(githubEnabled ? Text("") : Text(String(localized: "GitHub 来源不可用，请到 Mac 终端检查 gh 登录状态；手工需求仍可用")))
        } else {
            legacyBody
        }
    }

    private var legacyBody: some View {
        HStack(spacing: 4) {
            segment("GitHub Issue", .github, enabled: githubEnabled)
            segment(String(localized: "手工需求"), .manual, enabled: true)
        }
        .padding(3)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .frame(maxWidth: .infinity)
    }

    private func segment(_ title: String, _ value: IssueTaskDraft.Source, enabled: Bool) -> some View {
        let selected = source.wrappedValue == value
        return Button { source.wrappedValue = value } label: {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(selected ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(enabled ? title : String(localized: "\(title)，不可用"))
        .accessibilityHint(enabled ? "" : String(localized: "GitHub 来源不可用，请到 Mac 终端检查 gh 登录状态；手工需求仍可用"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
