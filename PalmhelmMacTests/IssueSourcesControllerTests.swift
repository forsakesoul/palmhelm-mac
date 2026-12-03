import Foundation
import PalmhelmKit
import XCTest
@testable import PalmhelmMac

// #160 M3 §8：来源控制器的本机判定、409 只重读、未知结果、迟到回包丢弃、失效广播只在成功时递增、旧 Bridge 只读。
// 使用假 HookAdmin（不连真实 Bridge，不读真实 hook.secret）。

/// 可控的延迟屏障（本文件专用）。
actor SourcesGate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        open = true
        for w in waiters { w.resume() }
        waiters = []
    }
}

final class SourcesHook: HookAdmin, @unchecked Sendable {
    var sourceList = HookClient.SourceList(sources: [], sourceGeneration: "1", discovered: nil)
    var sourcesError: Error?
    var addError: Error?
    var removeError: Error?
    var addGate: SourcesGate?
    private(set) var listCalls = 0
    private(set) var addCalls = 0
    private(set) var removeCalls = 0

    func sources(discover: Bool) async throws -> HookClient.SourceList {
        listCalls += 1
        if let sourcesError { throw sourcesError }
        return sourceList
    }

    func addSource(repo: String) async throws -> HookClient.SourceItem {
        addCalls += 1
        if let addGate { await addGate.wait() }
        if let addError { throw addError }
        let item = HookClient.SourceItem(sourceId: "fedcba9876543210", repo: repo, generation: "8")
        sourceList = HookClient.SourceList(sources: sourceList.sources + [item], sourceGeneration: "8", discovered: nil)
        return item
    }

    func removeSource(sourceId: String, generation: String) async throws -> Bool {
        removeCalls += 1
        if let removeError { throw removeError }
        sourceList = HookClient.SourceList(sources: sourceList.sources.filter { $0.sourceId != sourceId },
                                           sourceGeneration: "9", discovered: nil)
        return true
    }

    func issuePairCode() async throws -> HookClient.PairCode { throw HookClient.HookError.http(404) }
    func setPermission(deviceId: String, _ permission: DevicePermission) async throws { throw HookClient.HookError.http(404) }
    func devices(all: Bool) async throws -> [HookClient.Device] { throw HookClient.HookError.http(404) }
    func remove(deviceId: String) async throws { throw HookClient.HookError.http(404) }
}

/// 远程传输的假实现：只记录调用，不连真实 Bridge。
final class RemoteSourcesTransport: IssueTaskTransport, @unchecked Sendable {
    var nextOptions: IssueTaskOptions
    /// 只作用于下一次读取：读取在此等待，用来模拟较慢的旧读取。
    var optionsGate: SourcesGate?
    private(set) var queries: [IssueTaskOptionsQuery] = []
    var addError: Error?
    var removeError: Error?
    private(set) var addCalls = 0
    private(set) var removeCalls = 0

    init(_ options: IssueTaskOptions) { nextOptions = options }

    private static func result(_ json: String) throws -> IssueTaskSourceResult {
        try JSONDecoder().decode(IssueTaskSourceResult.self, from: Data(json.utf8))
    }

    func issueTaskOptions() async throws -> IssueTaskOptions { throw IssueTaskError.unsupported }

    func issueTaskOptions(_ query: IssueTaskOptionsQuery) async throws -> IssueTaskOptions {
        queries.append(query)
        let value = nextOptions
        if let gate = optionsGate {
            optionsGate = nil
            await gate.wait()
        }
        return value
    }

    func issueTaskList(sourceId: String, page: Int) async throws -> IssueTaskListPage { throw IssueTaskError.unsupported }
    func issueTaskDetail(sourceId: String, number: Int) async throws -> IssueTaskDetail { throw IssueTaskError.unsupported }
    func issueTaskPreview(_ request: IssueTaskRequest) async throws -> IssueTaskPreview { throw IssueTaskError.unsupported }
    func issueTaskCreate(_ request: IssueTaskRequest) async throws -> IssueTaskCreated { throw IssueTaskError.unsupported }

    func addSource(repo: String) async throws -> IssueTaskSourceResult {
        addCalls += 1
        if let addError { throw addError }
        return try Self.result(#"{"source":{"sourceId":"fedcba9876543210","repo":"\#(repo)","generation":"8"},"sourceGeneration":"8"}"#)
    }

    func removeSource(sourceId: String, generation: String) async throws -> IssueTaskSourceResult {
        removeCalls += 1
        if let removeError { throw removeError }
        return try Self.result(#"{"removed":true,"sourceGeneration":"9"}"#)
    }
}

@MainActor
final class IssueSourcesControllerTests: XCTestCase {
    private let sid = "0123456789abcdef"

    private func makeController(_ hook: SourcesHook) -> (IssueSourcesController, MacSession, EngineSettings) {
        let session = MacSession()
        let suite = "palmhelm.m3.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = EngineSettings(defaults: defaults)
        let engine = BridgeEngine(settings: settings)
        let controller = IssueSourcesController(session: session, engine: engine, settings: settings)
        controller.localHookOverride = { hook }
        return (controller, session, settings)
    }

    private func seeded(_ hook: SourcesHook, generation: String = "7") {
        hook.sourceList = HookClient.SourceList(
            sources: [HookClient.SourceItem(sourceId: sid, repo: "octo/handoff", generation: generation)],
            sourceGeneration: generation, discovered: nil)
    }

    // §8 本机 Hook 只在「本机模式 + 会话连着本机引擎 + 端点一致」时使用
    func testLocalUsesHookOnlyWhenSessionIsLocalEngine() {
        let ep = BridgeEngine.PalmhelmEndpoint(host: "127.0.0.1", port: 8443, https: true, spki: "abc")
        let same = BridgeEndpoint(host: "127.0.0.1", port: 8443, transport: .https, spkiSha256: "abc")
        func check(_ mode: ConnectionMode, _ ready: Bool, _ e: BridgeEndpoint?, _ want: Bool, _ note: String) {
            XCTAssertEqual(IssueSourcesController.isLocalHookTarget(mode: mode, portFileReady: ready, selfEndpoint: ep, sessionEndpoint: e), want, note)
        }
        check(.local, true, same, true, "本机且端点一致")
        check(.remote, true, same, false, "远程模式不用本机 Hook")
        check(.local, false, same, false, "端口文件未就绪")
        check(.local, true, nil, false, "会话没有端点")
        check(.local, true, BridgeEndpoint(host: "127.0.0.1", port: 9999, transport: .https, spkiSha256: "abc"), false, "端口不一致")
        check(.local, true, BridgeEndpoint(host: "127.0.0.1", port: 8443, transport: .https, spkiSha256: "zzz"), false, "证书指纹不一致")
    }

    // §8 409：只重读一次，不用新代次自动重试，说明为来源清单已变化
    func testConflictReloadsWithoutRetry() async {
        let hook = SourcesHook()
        seeded(hook)
        hook.removeError = HookClient.HookError.conflict
        let (c, _, _) = makeController(hook)
        hook.addError = nil
        await c.reload()
        let row = c.rows[0]
        let listBefore = hook.listCalls
        let ok = await c.remove(row, confirmedIn: scopeOf(c))
        XCTAssertFalse(ok)
        XCTAssertEqual(hook.removeCalls, 1, "只提交一次，不自动重试")
        XCTAssertEqual(hook.listCalls - listBefore, 1, "只重读一次")
        XCTAssertEqual(c.note?.text, IssueTaskRules.sourceRemovalCopy(forCode: "source_changed"))
    }

    // §8 结果未知：固定说明，重读一次，清单不乐观更新
    func testUnknownResultReloadsAndKeepsList() async {
        let hook = SourcesHook()
        seeded(hook)
        hook.removeError = URLError(.timedOut)
        let (c, _, _) = makeController(hook)
        await c.reload()
        let row = c.rows[0]
        let listBefore = hook.listCalls
        let ok = await c.remove(row, confirmedIn: scopeOf(c))
        XCTAssertFalse(ok)
        XCTAssertEqual(hook.listCalls - listBefore, 1)
        XCTAssertEqual(c.note?.text, String(localized: "没能确认结果，已重新读取清单。"))
        XCTAssertEqual(c.rows.map(\.sourceId), [sid], "未知结果不删除本地行")
    }

    // §8 失效广播只在本端写成功后递增
    func testRevisionBumpsOnlyOnSuccess() async {
        let hook = SourcesHook()
        seeded(hook)
        let (c, session, _) = makeController(hook)
        await c.reload()
        let start = session.issueSourcesRevision
        let added = await c.add("octo/new", confirmedIn: scopeOf(c))
        XCTAssertTrue(added)
        XCTAssertEqual(session.issueSourcesRevision, start + 1)

        hook.addError = HookClient.HookError.conflict
        let failed = await c.add("octo/other", confirmedIn: scopeOf(c))
        XCTAssertFalse(failed)
        XCTAssertEqual(session.issueSourcesRevision, start + 1, "失败不广播")
    }

    // §8 迟到回包：连接已切换 → 丢弃，不更新清单、不递增计数
    func testLateReplyAfterConnectionSwitchIsDropped() async throws {
        let hook = SourcesHook()
        seeded(hook)
        let gate = SourcesGate()
        hook.addGate = gate
        let (c, session, _) = makeController(hook)
        await c.reload()
        let start = session.issueSourcesRevision
        let listBefore = hook.listCalls
        let pending = Task { @MainActor in await c.add("octo/new", confirmedIn: scopeOf(c)) }
        for _ in 0..<2000 where hook.addCalls == 0 { await Task.yield() }
        XCTAssertEqual(hook.addCalls, 1)
        session.stopStream() // 连接代次变化
        await gate.release()
        let ok = await pending.value
        XCTAssertFalse(ok)
        XCTAssertEqual(session.issueSourcesRevision, start, "迟到回包不广播")
        XCTAssertEqual(hook.listCalls, listBefore, "不为旧连接重读")
        XCTAssertEqual(c.rows.map(\.repo), ["octo/handoff"], "迟到结果不更新界面")
    }

    // §8 旧 Bridge（本机 404）：只读展示导入列表，写入一律不发
    func testLegacyIsReadOnly() async {
        let hook = SourcesHook()
        hook.sourcesError = HookClient.HookError.http(404)
        let (c, _, settings) = makeController(hook)
        settings.githubIssueRepos = ["octo/legacy"]
        await c.reload()
        XCTAssertEqual(c.mode, .legacy)
        XCTAssertEqual(c.legacyRepos, ["octo/legacy"])
        let added = await c.add("octo/new", confirmedIn: scopeOf(c))
        XCTAssertFalse(added)
        let removed = await c.remove(IssueSourcesController.Row(sourceId: sid, repo: "octo/legacy", generation: "1"), confirmedIn: scopeOf(c))
        XCTAssertFalse(removed)
        XCTAssertEqual(hook.addCalls, 0)
        XCTAssertEqual(hook.removeCalls, 0)
    }

    // §8 没有代次的行不可移除（远程规则；这里用本机路径核对「缺代次不发请求」）
    func testRemoveWithoutGenerationNeverCallsHook() async {
        let hook = SourcesHook()
        seeded(hook)
        let (c, _, _) = makeController(hook)
        await c.reload()
        let ok = await c.remove(IssueSourcesController.Row(sourceId: sid, repo: "octo/handoff", generation: nil), confirmedIn: scopeOf(c))
        XCTAssertFalse(ok)
        XCTAssertEqual(hook.removeCalls, 0)
    }

    /// 测试用：取当前写入范围；不可写时给一个不匹配的范围（调用必须被拒绝）。
    private func scopeOf(_ c: IssueSourcesController) -> IssueSourcesController.WriteScope {
        c.writeScope ?? IssueSourcesController.WriteScope(epoch: -1, endpoint: nil, mode: .unavailable)
    }

    private func remoteTransportOverrideSwap(_ c: IssueSourcesController, _ t: RemoteSourcesTransport) {
        c.remoteTransportOverride = { t }
    }

    private func remoteOptions(canManage: Bool, repos: [String] = ["octo/handoff"], discovered: [String] = []) throws -> IssueTaskOptions {
        let list = repos.enumerated().map { "{\"sourceId\":\"0123456789abcdef\",\"repo\":\"\($0.element)\",\"generation\":\"7\"}" }.joined(separator: ",")
        let disc = discovered.map { "\"\($0)\"" }.joined(separator: ",")
        return try JSONDecoder().decode(IssueTaskOptions.self, from: Data(
            "{\"createSupported\":true,\"dispatchEnabled\":true,\"github\":{\"available\":true,\"createSupported\":true,\"sourceManagementSupported\":true,\"canManageSources\":\(canManage),\"discoveredRepos\":[\(disc)]},\"sources\":[\(list)],\"targets\":[],\"maxPromptUnits\":8000}".utf8))
    }

    private func makeRemoteController(_ transport: RemoteSourcesTransport) -> (IssueSourcesController, MacSession) {
        let session = MacSession()
        let suite = "palmhelm.m3.remote.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = EngineSettings(defaults: defaults)
        settings.connectionMode = .remote
        let engine = BridgeEngine(settings: settings)
        let controller = IssueSourcesController(session: session, engine: engine, settings: settings)
        controller.localHookOverride = { nil }
        controller.remoteTransportOverride = { transport }
        return (controller, session)
    }

    // §8 远程：无管理权限时增删零调用，读取不带 discover；有权限时经传输写入
    func testRemoteUsesDeviceApiAndCapabilityGate() async throws {
        let transport = RemoteSourcesTransport(try remoteOptions(canManage: false))
        let (c, _) = makeRemoteController(transport)
        await c.reload()
        XCTAssertEqual(c.mode, .remote)
        XCTAssertFalse(c.canManage)
        XCTAssertEqual(transport.queries.last?.discover, false, "无权限不要发现结果")
        let added = await c.add("octo/new", confirmedIn: scopeOf(c))
        XCTAssertFalse(added)
        XCTAssertEqual(transport.addCalls, 0)
        let removed = await c.remove(IssueSourcesController.Row(sourceId: "0123456789abcdef", repo: "octo/handoff", generation: "7"), confirmedIn: scopeOf(c))
        XCTAssertFalse(removed)
        XCTAssertEqual(transport.removeCalls, 0)

        transport.nextOptions = try remoteOptions(canManage: true, discovered: ["octo/found"])
        await c.reload()
        XCTAssertTrue(c.canManage)
        XCTAssertEqual(c.discovered, ["octo/found"])
        let ok = await c.add("octo/new", confirmedIn: scopeOf(c))
        XCTAssertTrue(ok)
        XCTAssertEqual(transport.addCalls, 1)
    }

    // §8 远程：缺代次禁止移除（零调用）；403 与 409 映射到固定说明
    func testRemoteGenerationAndErrorMapping() async throws {
        let transport = RemoteSourcesTransport(try remoteOptions(canManage: true))
        let (c, _) = makeRemoteController(transport)
        await c.reload()
        let noGeneration = await c.remove(IssueSourcesController.Row(sourceId: "0123456789abcdef", repo: "octo/handoff", generation: nil), confirmedIn: scopeOf(c))
        XCTAssertFalse(noGeneration)
        XCTAssertEqual(transport.removeCalls, 0)

        transport.removeError = IssueTaskError.http(status: 403, code: "github_source_management_required", reason: nil, holderLabel: nil)
        let forbidden = await c.remove(IssueSourcesController.Row(sourceId: "0123456789abcdef", repo: "octo/handoff", generation: "7"), confirmedIn: scopeOf(c))
        XCTAssertFalse(forbidden)
        XCTAssertEqual(c.note?.text, IssueTaskRules.errorCopy(.refused(code: "github_source_management_required", recovery: .none)))

        transport.removeError = IssueTaskError.http(status: 409, code: "source_changed", reason: nil, holderLabel: nil)
        let changed = await c.remove(IssueSourcesController.Row(sourceId: "0123456789abcdef", repo: "octo/handoff", generation: "7"), confirmedIn: scopeOf(c))
        XCTAssertFalse(changed)
        XCTAssertEqual(c.note?.text, IssueTaskRules.sourceRemovalCopy(forCode: "source_changed"))
    }

    // M2：较早发起、较晚返回的读取不得覆盖较新的结果。
    func testOlderReloadCannotOverwriteNewerResult() async throws {
        let transport = RemoteSourcesTransport(try remoteOptions(canManage: false, repos: ["octo/old"]))
        let gate = SourcesGate()
        transport.optionsGate = gate
        let (c, _) = makeRemoteController(transport)
        let older = Task { @MainActor in await c.reload() }
        for _ in 0..<2000 where transport.queries.isEmpty { await Task.yield() }
        transport.nextOptions = try remoteOptions(canManage: false, repos: ["octo/new"])
        await c.reload()
        XCTAssertEqual(c.rows.map(\.repo), ["octo/new"])
        await gate.release()
        await older.value
        XCTAssertEqual(c.rows.map(\.repo), ["octo/new"], "旧读取晚到不得覆盖新结果")
    }

    // L4：换 Bridge 后不沿用旧的管理权限判断，下一次读取不带 discover
    func testDiscoverResetsAfterConnectionChange() async throws {
        let transport = RemoteSourcesTransport(try remoteOptions(canManage: true))
        let (c, session) = makeRemoteController(transport)
        await c.reload()
        await c.reload()
        XCTAssertEqual(transport.queries.last?.discover, true)
        session.stopStream()   // 连接代次变化
        await c.reload()
        XCTAssertEqual(transport.queries.last?.discover, false)
    }

    // L3：确定没有写入的失败与结果不明分开说明
    func testWriteFailuresClassifyDefiniteRefusalsSeparately() {
        XCTAssertEqual(IssueSourcesController.failureNote(BridgeError.badURL).text, String(localized: "没能更新来源清单，请稍后重试。"))
        XCTAssertEqual(IssueSourcesController.failureNote(HookClient.HookError.bridgeNotRunning).text, String(localized: "Bridge 未运行"))
        XCTAssertEqual(IssueSourcesController.failureNote(HookClient.HookError.http(404)).text,
                       String(localized: "这台 Bridge 还不支持在 App 里管理来源，请升级 Bridge。"))
        XCTAssertEqual(IssueSourcesController.failureNote(URLError(.timedOut)).text, String(localized: "没能确认结果，已重新读取清单。"))
    }

    // M1 §1：旧确认不得写入新的 Bridge：A 的确认在切到 B 后零写入；B 的新确认只写一次。
    func testOldConfirmationCannotWriteToNewBridge() async throws {
        let a = RemoteSourcesTransport(try remoteOptions(canManage: true))
        let (c, session) = makeRemoteController(a)
        await c.reload()
        let oldScope = try XCTUnwrap(c.writeScope)

        let b = RemoteSourcesTransport(try remoteOptions(canManage: true))
        remoteTransportOverrideSwap(c, b)
        session.stopStream()                       // 连接代次变化
        let beforeRead = await c.add("octo/new", confirmedIn: oldScope)
        XCTAssertFalse(beforeRead, "B 读取前，A 的确认不可用")
        await c.reload()                           // B 读取成功且有写权限
        let afterRead = await c.add("octo/new", confirmedIn: oldScope)
        XCTAssertFalse(afterRead, "切换后旧确认不可用于新 Bridge")
        XCTAssertEqual(a.addCalls, 0)
        XCTAssertEqual(b.addCalls, 0)

        let newScope = try XCTUnwrap(c.writeScope)
        let ok = await c.add("octo/new", confirmedIn: newScope)
        XCTAssertTrue(ok)
        XCTAssertEqual(b.addCalls, 1, "只有 B 的新确认写入一次")
        XCTAssertEqual(a.addCalls, 0)
    }

    // M1 §1：本机确认在连接代次推进并替换假 Hook 后，两个 Hook 的写入计数都为零。
    func testLocalConfirmationDoesNotUseReplacementHook() async throws {
        let first = SourcesHook()
        seeded(first)
        let (c, session, _) = makeController(first)
        await c.reload()
        let oldScope = try XCTUnwrap(c.writeScope)

        let second = SourcesHook()
        seeded(second)
        c.localHookOverride = { second }
        session.stopStream()
        let ok = await c.add("octo/new", confirmedIn: oldScope)
        XCTAssertFalse(ok)
        XCTAssertEqual(first.addCalls, 0)
        XCTAssertEqual(second.addCalls, 0)
    }

    // M1 §1：同一连接内降为只读或暂停：旧确认零写，下一次读取 discover 为 false；恢复后新确认可用。
    func testRemoteDowngradeStopsWriteAndDiscoverInSameEpoch() async throws {
        let transport = RemoteSourcesTransport(try remoteOptions(canManage: true))
        let (c, session) = makeRemoteController(transport)
        await c.reload()
        let scope = try XCTUnwrap(c.writeScope)

        session.device = try JSONDecoder().decode(DeviceInfo.self, from: Data(
            #"{"id":"0123456789abcdef","name":"n","paused":true,"permission":"control"}"#.utf8))
        let refused = await c.add("octo/new", confirmedIn: scope)
        XCTAssertFalse(refused, "暂停后旧确认零写")
        XCTAssertEqual(transport.addCalls, 0)
        await c.reload()
        XCTAssertEqual(transport.queries.last?.discover, false, "暂停后不再要发现结果")

        session.device = nil
        await c.reload()
        let restored = try XCTUnwrap(c.writeScope)
        let ok = await c.add("octo/new", confirmedIn: restored)
        XCTAssertTrue(ok)
        XCTAssertEqual(transport.addCalls, 1)
    }

    // h9d：sheet 收到明确拒绝管理的远程选项后，已验证范围立即撤掉。
    func testRemoteRevokeClearsWriteScope() async throws {
        let transport = RemoteSourcesTransport(try remoteOptions(canManage: true))
        let (c, _) = makeRemoteController(transport)
        await c.reload()
        XCTAssertNotNil(c.writeScope)
        c.remoteManagementRevoked()
        XCTAssertNil(c.writeScope)
        XCTAssertFalse(c.canManage)
    }

    // h9d：撤销前发起的读取晚返回（仍带管理权限）→ 结果被丢弃，范围不得复活。
    func testRevokeDropsInFlightReload() async throws {
        let transport = RemoteSourcesTransport(try remoteOptions(canManage: true))
        let (c, _) = makeRemoteController(transport)
        await c.reload()
        XCTAssertNotNil(c.writeScope, "先建立已验证的远程范围，再让刷新在途")
        let gate = SourcesGate()
        transport.optionsGate = gate
        let before = transport.queries.count
        let pending = Task { await c.reload() }
        while transport.queries.count == before { await Task.yield() }
        c.remoteManagementRevoked()
        await gate.release()
        await pending.value
        XCTAssertNil(c.writeScope, "撤销后晚到的读取不得重新点亮写入范围")
        XCTAssertFalse(c.canManage)
    }

    // h9e：首次远程读取尚未返回（mode 仍为 .unavailable）时撤销，旧读晚到也不得点亮写入范围。
    func testRevokeBeforeFirstRemoteReloadSettles() async throws {
        let transport = RemoteSourcesTransport(try remoteOptions(canManage: true))
        let (c, _) = makeRemoteController(transport)
        let gate = SourcesGate()
        transport.optionsGate = gate
        let pending = Task { await c.reload() }
        for _ in 0..<2000 where transport.queries.isEmpty { await Task.yield() }
        XCTAssertFalse(transport.queries.isEmpty, "首读应已发出")
        XCTAssertEqual(c.mode, .unavailable, "首读未返回时 mode 尚未更新")
        c.remoteManagementRevoked()
        await gate.release()
        await pending.value
        XCTAssertNil(c.writeScope, "首读晚到的 canManage=true 不得复活写入范围")
        XCTAssertFalse(c.canManage)
    }

    // h9d：本机模式下撤销无影响（本机 Hook 判据不变）。
    func testLocalModeRevokeHasNoEffect() async throws {
        let hook = SourcesHook()
        seeded(hook)
        let (c, _, _) = makeController(hook)
        await c.reload()
        XCTAssertNotNil(c.writeScope)
        c.remoteManagementRevoked()
        XCTAssertNotNil(c.writeScope, "本机模式不受远程撤销影响")
    }
}
