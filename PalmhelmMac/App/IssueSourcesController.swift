import Foundation
import PalmhelmKit

// #160 M3（Mac）：GitHub 来源的唯一写入与读取入口（设置页与派发 sheet 共用）。
// 本机模式且会话确实连着本机引擎时走本机 Hook；远程模式走会话的 Bridge 传输（与其它派发读写同一条路径），并按服务端的管理权限门禁。
// 写入只在本端成功后递增失效计数；任何失败都只重读，不自动用新代次重试（M3 §2.2）。
@MainActor
@Observable
final class IssueSourcesController {
    enum Mode: Equatable { case local, remote, legacy, unavailable }

    struct Row: Identifiable, Equatable {
        let sourceId: String
        let repo: String
        /// 远程 options 可能不给代次；缺失时禁止移除（M3 §2.2）。
        let generation: String?
        var id: String { sourceId }
    }

    private(set) var mode: Mode = .unavailable
    private(set) var rows: [Row] = []
    private(set) var discovered: [String] = []
    /// 旧 Bridge：只读展示启动时导入的列表。
    private(set) var legacyRepos: [String] = []
    private(set) var canManage = false
    private(set) var note: LText?
    private(set) var busy = false

    /// 写入范围（M1 §1）：打开确认时取得；确认时与当前连接、端点、模式和权限重新比较。旧确认不得写入新的 Bridge。
    struct WriteScope: Equatable {
        let epoch: Int
        let endpoint: BridgeEndpoint?
        let mode: Mode
    }

    /// 最近一次成功读取时的取证结果；连接、读取或权限变化时清空。
    private var verifiedWriteScope: WriteScope?

    /// 设备是否仍具备远程管理条件（连接中、已控制、未暂停）。
    private var remoteDeviceMayManage: Bool {
        session.canControl && session.device?.paused != true
    }

    /// 当前可用于写入的范围；本机或远程缺一即为 nil。
    var writeScope: WriteScope? {
        guard let scope = verifiedWriteScope, scope.epoch == session.connectionEpoch,
              scope.endpoint == session.endpoint, canManage else { return nil }
        switch scope.mode {
        case .local:
            return settings.connectionMode == .local ? scope : nil
        case .remote:
            return settings.connectionMode == .remote && remoteDeviceMayManage ? scope : nil
        case .legacy, .unavailable:
            return nil
        }
    }

    @ObservationIgnored private let session: MacSession
    @ObservationIgnored private let engine: BridgeEngine
    @ObservationIgnored private let settings: EngineSettings
    /// 测试替换本机 Hook 的实现；生产用真实 HookClient。
    @ObservationIgnored var hookFactory: @Sendable (String, Int) -> any HookAdmin = { HookClient(dataDir: $0, hookPort: $1) }
    /// 测试接缝：端口文件与会话端点无法在单测里真实构造；生产为 nil。
    @ObservationIgnored var localHookOverride: (() -> (any HookAdmin)?)?
    /// 测试接缝：远程传输；生产为 nil，即使用会话的 Bridge 传输。
    @ObservationIgnored var remoteTransportOverride: (() -> IssueTaskTransport?)?
    /// 只有上一次确认拥有管理权限时才在读取里带 discover（不向无权设备要发现结果）。
    @ObservationIgnored private var lastCanManage = false
    /// 读取所属的连接代次：换了 Bridge 就复位管理权限的记忆（L4）。
    @ObservationIgnored private var lastEpoch: Int?
    /// 读取票据（M2）：只采纳最新一次读取的结果，较早发起但较晚返回的读取丢弃。
    @ObservationIgnored private var reloadTicket = 0

    init(session: MacSession, engine: BridgeEngine, settings: EngineSettings) {
        self.session = session
        self.engine = engine
        self.settings = settings
    }

    /// 本机 Hook 的目标判定：本机模式、已读到端口文件，且当前会话连的正是本机引擎（主机、端口、证书指纹一致）。
    /// 三者缺一即不用本机 Hook，防止拿本机的 Hook 去改另一个 Bridge（M3 §2.1）。
    static func isLocalHookTarget(mode: ConnectionMode, portFileReady: Bool,
                                  selfEndpoint: BridgeEngine.PalmhelmEndpoint?, sessionEndpoint: BridgeEndpoint?) -> Bool {
        guard mode == .local, portFileReady, let ep = selfEndpoint, let cur = sessionEndpoint else { return false }
        return cur.host == ep.host && cur.port == ep.port && cur.spkiSha256 == ep.spki
    }

    private func resolveLocalHook() -> (any HookAdmin)? {
        if let localHookOverride { return localHookOverride() }
        guard let pf = engine.portFile,
              Self.isLocalHookTarget(mode: settings.connectionMode, portFileReady: true,
                                     selfEndpoint: engine.selfEndpoint, sessionEndpoint: session.endpoint) else { return nil }
        return hookFactory(engine.activeDataDir, pf.hookPort)
    }

    /// 已验证的本机 Hook（M6 §3.1）：与来源管理同一判定；没有已验证的本机目标时为 nil。
    func localHookAdmin() -> (any HookAdmin)? { resolveLocalHook() }

    private func resolveRemoteTransport() -> IssueTaskTransport? {
        if let remoteTransportOverride { return remoteTransportOverride() }
        return session.issueTaskTransport()
    }

    /// 读取或写入结果仍属于发起时的连接与读取：否则丢弃（M2、连接切换）。
    private func isCurrent(_ epoch: Int, _ ticket: Int) -> Bool {
        epoch == session.connectionEpoch && ticket == reloadTicket
    }

    /// sheet 收到明确拒绝管理的远程选项：立即撤掉已验证范围，并让在途读取作废（本机 Hook 判据不受影响）。
    func remoteManagementRevoked() {
        guard settings.connectionMode == .remote else { return }
        reloadTicket += 1
        lastCanManage = false
        canManage = false
        verifiedWriteScope = nil
    }

    // MARK: 读取

    func reload() async {
        let epoch = session.connectionEpoch
        if lastEpoch != epoch {
            lastEpoch = epoch
            lastCanManage = false   // 换了 Bridge：不沿用旧的管理权限判断（L4）
            // 换了 Bridge：旧 Bridge 的行、发现结果与说明都不得留在界面上。
            rows = []
            discovered = []
            canManage = false
            note = nil
        }
        reloadTicket += 1
        let ticket = reloadTicket
        verifiedWriteScope = nil
        // 端点在读取开始时取定：读取期间连接换了端点，结果不得绑定到新端点上（写入范围按发起时的端点核对）。
        let endpoint = session.endpoint
        if let hook = resolveLocalHook() {
            do {
                let list = try await hook.sources(discover: true)
                guard isCurrent(epoch, ticket) else { return }
                mode = .local
                canManage = true
                rows = list.sources.map { Row(sourceId: $0.sourceId, repo: $0.repo, generation: $0.generation) }
                discovered = list.discovered ?? []
                note = nil
                verifiedWriteScope = WriteScope(epoch: epoch, endpoint: endpoint, mode: .local)
            } catch HookClient.HookError.http(404) {
                // 旧 Bridge 没有来源路由：只读展示导入列表（M3 LEGACY）。
                guard isCurrent(epoch, ticket) else { return }
                setLegacy()
            } catch {
                guard isCurrent(epoch, ticket) else { return }
                note = Self.failureNote(error)
            }
            return
        }
        if settings.connectionMode == .remote, let transport = resolveRemoteTransport() {
            do {
                let options = try await transport.issueTaskOptions(IssueTaskOptionsQuery(discover: lastCanManage && remoteDeviceMayManage))
                guard isCurrent(epoch, ticket) else { return }
                guard options.github.sourceManagementSupported == true else { setLegacy(); return }
                let can = options.github.canManageSources == true && session.canControl && session.device?.paused != true
                lastCanManage = can
                mode = .remote
                canManage = can
                rows = options.sources.map { Row(sourceId: $0.sourceId, repo: $0.repo, generation: $0.generation) }
                discovered = options.github.discoveredRepos ?? []
                note = nil
                verifiedWriteScope = WriteScope(epoch: epoch, endpoint: endpoint, mode: .remote)
            } catch {
                guard isCurrent(epoch, ticket) else { return }
                note = Self.failureNote(error)
            }
            return
        }
        guard isCurrent(epoch, ticket) else { return }
        mode = .unavailable
        rows = []
        canManage = false
    }

    private func setLegacy() {
        verifiedWriteScope = nil
        mode = .legacy
        canManage = false
        rows = []
        discovered = []
        legacyRepos = settings.githubIssueRepos
        note = nil
    }

    // MARK: 写入

    /// 允许读取一个仓库。输入先去空白并校验；返回是否成功（只有成功才清空调用方的输入）。
    func add(_ repo: String, confirmedIn scope: WriteScope, onCommitted: ((Int) -> Void)? = nil) async -> Bool {
        let name = repo.trimmingCharacters(in: .whitespaces)
        guard !busy, writeScope == scope, EngineSettings.validGitHubRepo(name) else { return false }
        let epoch = scope.epoch
        let mode0 = scope.mode
        busy = true
        defer { busy = false }
        var failure: Error?
        do {
            switch mode0 {
            case .local:
                guard let hook = resolveLocalHook() else { return false }
                _ = try await hook.addSource(repo: name)
            case .remote:
                guard canManage, let transport = resolveRemoteTransport() else { return false }
                _ = try await transport.addSource(repo: name)
            default:
                return false
            }
        } catch {
            failure = error
        }
        return await finishWrite(epoch: epoch, endpoint: scope.endpoint, mode0: mode0, error: failure, onCommitted: onCommitted)
    }

    /// 移除一个仓库：必须带代次；远程缺代次或无权限时零调用（M3 §2.2）。
    func remove(_ row: Row, confirmedIn scope: WriteScope) async -> Bool {
        // 确认时的那一行必须仍在、同一来源、同一代次；否则可能删掉已被替换的同名仓库。
        guard !busy, writeScope == scope,
              rows.contains(where: { $0.sourceId == row.sourceId && $0.generation == row.generation && row.generation != nil })
        else { return false }
        let epoch = scope.epoch
        let mode0 = scope.mode
        busy = true
        defer { busy = false }
        var failure: Error?
        do {
            switch mode0 {
            case .local:
                guard let hook = resolveLocalHook(), let generation = row.generation else { return false }
                _ = try await hook.removeSource(sourceId: row.sourceId, generation: generation)
            case .remote:
                guard canManage, let generation = row.generation, let transport = resolveRemoteTransport() else { return false }
                _ = try await transport.removeSource(sourceId: row.sourceId, generation: generation)
            default:
                return false
            }
        } catch {
            failure = error
        }
        return await finishWrite(epoch: epoch, endpoint: scope.endpoint, mode0: mode0, error: failure)
    }

    /// 写入收尾：连接或模式已变则丢弃结果；成功才广播失效；失败只重读，说明在重读之后给出。
    private func finishWrite(epoch: Int, endpoint: BridgeEndpoint?, mode0: Mode, error: Error?, onCommitted: ((Int) -> Void)? = nil) async -> Bool {
        guard epoch == session.connectionEpoch, session.endpoint == endpoint, mode == mode0 else { return false }
        if let error {
            await reload()
            guard epoch == session.connectionEpoch, session.endpoint == endpoint else { return false }
            note = Self.failureNote(error)
            return false
        }
        note = nil
        session.noteIssueSourcesChanged()
        onCommitted?(session.issueSourcesRevision)   // 与成功写入同帧登记代次，中间不得 await
        await reload()
        return true
    }

    // MARK: 失败文案（M3 §2.3）：只按类别给固定文案，错误体、URL 与密钥都不进入。

    /// 区分「确定没有写入」与「结果不明」：前者可直接说明原因，后者只能重读并让用户重新确认（L3）。
    static func failureNote(_ error: Error) -> LText {
        if let b = error as? BridgeError, case .badURL = b {
            // 请求在发出前就被本机校验拒绝：没有写入。
            return LText(String(localized: "没能更新来源清单，请稍后重试。"))
        }
        if let e = error as? HookClient.HookError {
            switch e {
            case .bridgeNotRunning:
                return LText(String(localized: "Bridge 未运行"))
            case .http(404):
                // 写路径上的 404：旧 Bridge 没有写路由，确定未写入。
                return LText(String(localized: "这台 Bridge 还不支持在 App 里管理来源，请升级 Bridge。"))
            case .conflict:
                return LText(IssueTaskRules.sourceRemovalCopy(forCode: "source_changed"))
            case .unauthorized:
                return LText(String(localized: "连接已失效，请重新配对。"))
            case .invalidRequest, .invalidResponse, .http(400):
                return LText(String(localized: "没能更新来源清单，请稍后重试。"))
            default:
                return LText(String(localized: "没能确认结果，已重新读取清单。"))
            }
        }
        if let e = error as? IssueTaskError {
            switch e {
            case .unsupported:
                return LText(String(localized: "这台 Bridge 还不支持在 App 里管理来源，请升级 Bridge。"))
            case let .http(_, code, _, _):
                switch code {
                case "source_changed":
                    return LText(IssueTaskRules.sourceRemovalCopy(forCode: "source_changed"))
                case "github_source_management_required", "unauthorized":
                    return LText(IssueTaskRules.errorCopy(.refused(code: code, recovery: .none)))
                default:
                    return LText(String(localized: "没能更新来源清单，请稍后重试。"))
                }
            }
        }
        return LText(String(localized: "没能确认结果，已重新读取清单。"))
    }
}
