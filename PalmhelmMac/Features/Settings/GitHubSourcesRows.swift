import AppKit
import PalmhelmKit
import SwiftUI

// #21 / #160 M3：GitHub 需求来源的权威清单（设置页）。读写都经 IssueSourcesController：
// 本机模式走本机 Hook，远程模式走设备 API 并按管理权限门禁；旧 Bridge 只读展示启动时导入的列表。
// 非法仓库名不提交（输入时就挡住）；写入成功后即时生效，不再需要重启 Bridge。
struct GitHubSourcesRows: View {
    @Environment(EngineSettings.self) private var settings
    @Environment(MacSession.self) private var session
    @Environment(BridgeEngine.self) private var engine
    @State private var controller: IssueSourcesController?
    @State private var newRepo = ""
    @State private var error: LText?
    @State private var options: IssueTaskOptions?
    @State private var statusNote: LText?
    /// 确认意图携带打开时取得的写入范围（M1 §1）：确认时与当前范围不一致即拒绝。
    @State private var confirmAdd: AddIntent?
    @State private var confirmRemove: RemoveIntent?

    struct AddIntent: Equatable { let repo: String; let scope: IssueSourcesController.WriteScope }
    struct RemoveIntent: Equatable { let row: IssueSourcesController.Row; let scope: IssueSourcesController.WriteScope }

    var body: some View {
        Group {
            Text("这里的仓库可以读取 Issue 作为派发来源；只读取标题、正文与状态，不会扫描整个 GitHub 账号，也不会创建评论、PR 或修改 Issue。").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
            ghStatus
            if let c = controller {
                switch c.mode {
                case .legacy:
                    legacyBody(c)
                case .local, .remote:
                    manageBody(c)
                case .unavailable:
                    Text(c.note?.text ?? String(localized: "未连接 Bridge，无法读取来源清单。")).foregroundStyle(PalmhelmTheme.secondaryText)
                }
            } else {
                Text(statusNote?.text ?? String(localized: "正在读取…")).foregroundStyle(PalmhelmTheme.secondaryText)
            }
        }
        // 换连接时重新判定（不沿用旧 Bridge 的状态）；写入成功的广播也触发重读（M3 §4、L4）。
        .task(id: session.connectionEpoch) {
            confirmAdd = nil   // 换连接即关闭确认
            confirmRemove = nil
            if controller == nil { controller = IssueSourcesController(session: session, engine: engine, settings: settings) }
            await loadStatus()
            await controller?.reload()
        }
        .onChange(of: session.issueSourcesRevision) { _, _ in
            Task { await loadStatus(); await controller?.reload() }
        }
        .sheet(isPresented: Binding(get: { confirmAdd != nil }, set: { if !$0 { confirmAdd = nil } })) {
            if let intent = confirmAdd, let c = controller {
                // 无论成功与否都关闭确认（M1）：失败后用户在列表里看到说明与最新清单，再对新的行重新确认。
                IssueSourceAddConfirm(repo: intent.repo, busy: c.busy || c.writeScope != intent.scope) {
                    if await c.add(intent.repo, confirmedIn: intent.scope) { newRepo = "" }
                    confirmAdd = nil
                } onCancel: { confirmAdd = nil }.palmhelmPageBackground().palmhelmDefaultButtons()
            }
        }
        .sheet(isPresented: Binding(get: { confirmRemove != nil }, set: { if !$0 { confirmRemove = nil } })) {
            if let intent = confirmRemove, let c = controller {
                IssueSourceRemoveConfirm(repo: intent.row.repo, busy: c.busy || c.writeScope != intent.scope) {
                    _ = await c.remove(intent.row, confirmedIn: intent.scope)
                    confirmRemove = nil
                } onCancel: { confirmRemove = nil }.palmhelmPageBackground().palmhelmDefaultButtons()
            }
        }
    }

    // MARK: gh 状态（沿用 Kit 的故障文案与复制命令，不再硬编码终端指令）

    @ViewBuilder private var ghStatus: some View {
        if let github = options?.github {
            if github.available {
                LabeledContent("GitHub CLI") { Text("可读取").foregroundStyle(PalmhelmTheme.secondaryText) }
            } else if let fault = IssueTaskReadFault(githubReason: github.reason) {
                let n = IssueTaskCopy.notice(fault, surface: .mac, canManageSources: github.canManageSources == true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(n.title).font(.caption.weight(.semibold)).foregroundStyle(PalmhelmTheme.warn)
                    if !n.detail.isEmpty { Text(n.detail).font(.caption).foregroundStyle(PalmhelmTheme.secondaryText) }
                    if let command = n.command {
                        Text(command).font(.caption.monospaced()).textSelection(.enabled)
                        Button(IssueTaskCopy.copyCommandTitle) {
                            let pasteboard = NSPasteboard.general
                            pasteboard.clearContents()
                            pasteboard.setString(command, forType: .string)
                        }
                    }
                }
            }
        } else {
            LabeledContent("GitHub CLI") { Text(statusNote?.text ?? String(localized: "正在读取…")).foregroundStyle(PalmhelmTheme.secondaryText) }
        }
    }

    // MARK: 清单

    @ViewBuilder private func legacyBody(_ c: IssueSourcesController) -> some View {
        Text("这台 Bridge 还不支持在 App 里管理来源，请升级 Bridge。下面是启动时导入的列表（只读）。").font(.caption).foregroundStyle(PalmhelmTheme.warn)
        if c.legacyRepos.isEmpty { Text("尚未允许任何来源仓库。").foregroundStyle(PalmhelmTheme.secondaryText) }
        ForEach(c.legacyRepos, id: \.self) { repo in Text(repo) }
    }

    @ViewBuilder private func manageBody(_ c: IssueSourcesController) -> some View {
        if c.mode == .remote, !c.canManage {
            Text("这台 Mac 连接的是远程 Bridge，没有「管理 GitHub 来源」权限，只能查看。").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
        }
        if c.rows.isEmpty { Text("尚未允许任何来源仓库。").foregroundStyle(PalmhelmTheme.secondaryText) }
        ForEach(c.rows) { row in
            HStack {
                Text(row.repo)
                Spacer()
                if c.canManage {
                    if row.generation == nil {
                        Text("这台 Bridge 没有给出来源代次，暂时不能从这里移除。").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                    }
                    Button("移除", role: .destructive) {
                        if let scope = c.writeScope { confirmRemove = RemoveIntent(row: row, scope: scope) }
                    }
                    .palmhelmPaperPrimary()
                    .disabled(row.generation == nil || c.busy || c.writeScope == nil)
                        .accessibilityLabel("移除来源仓库 \(row.repo)")
                }
            }
        }
        if c.canManage {
            HStack {
                TextField("owner/repo", text: $newRepo)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(requestAdd)
                    .accessibilityLabel("添加来源仓库")
                Button("添加", action: requestAdd)
                    .disabled(newRepo.trimmingCharacters(in: .whitespaces).isEmpty || c.busy)
            }
            if !c.discovered.isEmpty {
                Text("会话目录里发现的仓库").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                ForEach(c.discovered, id: \.self) { repo in
                    HStack {
                        Text(repo)
                        Spacer()
                        Button("允许读取…") {
                            if let scope = c.writeScope { confirmAdd = AddIntent(repo: repo, scope: scope) }
                        }
                        .disabled(c.busy || c.writeScope == nil)
                    }
                }
            }
        }
        if let error { Text(error.text).font(.caption).foregroundStyle(PalmhelmTheme.warn) }
        if let note = c.note { Text(note.text).font(.caption).foregroundStyle(PalmhelmTheme.warn) }
    }

    /// 输入只负责校验并打开确认；不会直接写入（M3 §3）。
    private func requestAdd() {
        let repo = newRepo.trimmingCharacters(in: .whitespaces)
        guard EngineSettings.validGitHubRepo(repo) else {
            error = LText(String(localized: "请输入 owner/repo 形式的仓库名，例如 octo/handoff。"))
            return
        }
        error = nil
        guard let c = controller, let scope = c.writeScope else {
            error = LText(String(localized: "这台设备现在不能修改来源清单，请稍后再试。"))
            return
        }
        confirmAdd = AddIntent(repo: repo, scope: scope)
    }

    /// gh 状态随所属连接读取：迟到的旧连接结果不落地（L4）。
    private func loadStatus() async {
        let epoch = session.connectionEpoch
        guard let client = session.issueTaskClient() else {
            options = nil
            statusNote = LText(String(localized: "未连接 Bridge，无法读取 gh 状态。"))
            return
        }
        do {
            let next = try await client.issueTaskOptions()
            guard epoch == session.connectionEpoch else { return }
            options = next
            statusNote = nil
        } catch {
            guard epoch == session.connectionEpoch else { return }
            options = nil
            statusNote = LText(String(localized: "Bridge 未运行或尚未支持此功能。"))
        }
    }
}
