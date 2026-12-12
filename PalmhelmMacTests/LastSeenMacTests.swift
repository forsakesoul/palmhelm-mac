import AppKit
import SwiftUI
import XCTest
import PalmhelmKit
@testable import PalmhelmMac

// #202 追加（Mac）：冷启动先显示上次的侧栏与正文、骨架与真实行同尺寸、首个应答不淡入、bridge.id 不符丢弃、wipe 与在途写入并发。

private actor FirstAnswer: SearchTranscriptClient {
    let items: [TranscriptItem]
    init(_ items: [TranscriptItem]) { self.items = items }
    func search(q: String, limit: Int) async throws -> SearchResponse { throw URLError(.notConnectedToInternet) }
    func transcript(targetId: String, before: String?, limit: Int) async throws -> TranscriptPage { throw URLError(.notConnectedToInternet) }
    func targetHistory(targetId: String, before: String?, limit: Int) async throws -> TargetHistoryPage { throw URLError(.notConnectedToInternet) }
    func transcriptConditional(targetId: String, before: String?, limit: Int, ifNoneMatch: String?) async throws -> TranscriptFetch {
        .page(TranscriptPage(status: "ok", sessionEpoch: "e1", revision: "r1", items: items, nextBefore: nil, hasMore: false, partial: false), etag: "\"e\"")
    }
    func transcriptItem(targetId: String, itemId: String, continuation: String) async throws -> TranscriptItemSegment { throw URLError(.notConnectedToInternet) }
}

/// 最新页返回 200 unavailable / agent_absent（窗格已关闭），没有条目；请求进行中回调一次（采样状态）。
private actor AgentAbsent: SearchTranscriptClient {
    var onFetch: (@MainActor @Sendable () -> Void)?
    func setOnFetch(_ f: @escaping @MainActor @Sendable () -> Void) { onFetch = f }
    func search(q: String, limit: Int) async throws -> SearchResponse { throw URLError(.notConnectedToInternet) }
    func transcript(targetId: String, before: String?, limit: Int) async throws -> TranscriptPage { throw URLError(.notConnectedToInternet) }
    func targetHistory(targetId: String, before: String?, limit: Int) async throws -> TargetHistoryPage { throw URLError(.notConnectedToInternet) }
    func transcriptConditional(targetId: String, before: String?, limit: Int, ifNoneMatch: String?) async throws -> TranscriptFetch {
        if let f = onFetch { await f() }
        return .page(TranscriptPage(status: "unavailable", items: [], reason: "agent_absent"), etag: nil)
    }
    func transcriptItem(targetId: String, itemId: String, continuation: String) async throws -> TranscriptItemSegment { throw URLError(.notConnectedToInternet) }
}

/// 一直不应答（可取消）：让「没有缓存」的线程停在骨架。
private actor NeverAnswers: SearchTranscriptClient {
    func search(q: String, limit: Int) async throws -> SearchResponse { throw URLError(.notConnectedToInternet) }
    func transcript(targetId: String, before: String?, limit: Int) async throws -> TranscriptPage { throw URLError(.notConnectedToInternet) }
    func targetHistory(targetId: String, before: String?, limit: Int) async throws -> TargetHistoryPage { throw URLError(.notConnectedToInternet) }
    func transcriptConditional(targetId: String, before: String?, limit: Int, ifNoneMatch: String?) async throws -> TranscriptFetch {
        try await Task.sleep(for: .seconds(60)); throw URLError(.timedOut)
    }
    func transcriptItem(targetId: String, itemId: String, continuation: String) async throws -> TranscriptItemSegment { throw URLError(.notConnectedToInternet) }
}

/// 第一次读取失败，之后返回页面。
private actor FailThenPage: SearchTranscriptClient {
    let items: [TranscriptItem]
    private var calls = 0
    init(_ items: [TranscriptItem]) { self.items = items }
    func search(q: String, limit: Int) async throws -> SearchResponse { throw URLError(.notConnectedToInternet) }
    func transcript(targetId: String, before: String?, limit: Int) async throws -> TranscriptPage { throw URLError(.notConnectedToInternet) }
    func targetHistory(targetId: String, before: String?, limit: Int) async throws -> TargetHistoryPage { throw URLError(.notConnectedToInternet) }
    func transcriptConditional(targetId: String, before: String?, limit: Int, ifNoneMatch: String?) async throws -> TranscriptFetch {
        calls += 1
        if calls == 1 { throw URLError(.timedOut) }
        return .page(TranscriptPage(status: "ok", sessionEpoch: "e1", revision: "r1", items: items, nextBefore: nil, hasMore: false, partial: false), etag: "\"e\"")
    }
    func transcriptItem(targetId: String, itemId: String, continuation: String) async throws -> TranscriptItemSegment { throw URLError(.notConnectedToInternet) }
}

@MainActor
final class LastSeenMacTests: XCTestCase {
    private var roots: [URL] = []
    private var suites: [String] = []
    private let endpoint = BridgeEndpoint(host: "127.0.0.1", port: 47821)

    override func tearDown() {
        roots.forEach { try? FileManager.default.removeItem(at: $0) }
        suites.forEach { UserDefaults(suiteName: $0)?.removePersistentDomain(forName: $0) }
        roots = []; suites = []
        super.tearDown()
    }

    private func store() -> LastSeenStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lastseen-\(UUID().uuidString)")
        roots.append(root)
        return LastSeenStore(root: root)
    }

    nonisolated private static func state(_ n: Int, working: Set<Int> = [], bridge: String?) -> BridgeState {
        let bridgeJSON = bridge.map { #""bridge":{"id":"\#($0)"},"# } ?? ""
        let targets = (0..<n).map { i in
            #"{"projectName":"p\#(i)","id":"t\#(i)","online":true,"status":"\#(working.contains(i) ? "working" : "idle")","location":{"workspace":"ws\#(i % 3)","tab":"tab\#(i)"},"workspaceId":"w\#(i % 3)","terminalId":"term-\#(i)"}"#
        }
        let spaces = (0..<3).map { #"{"workspace":"ws\#($0)","agentlessTabCount":0,"workspaceId":"w\#($0)"}"# }
        return try! JSONDecoder().decode(BridgeState.self, from: Data(#"{\#(bridgeJSON)"occupancy":"free","targets":[\#(targets.joined(separator: ","))],"history":{"highWater":0,"items":[]},"spaces":[\#(spaces.joined(separator: ","))],"observation":{"t":1900000000000,"complete":true,"fresh":true}}"#.utf8))
    }

    private func session(_ lens: ThreadLens = .spaces) -> MacSession {
        let s = MacSession()
        let name = "lastseen-\(UUID().uuidString)"; suites.append(name)
        let d = UserDefaults(suiteName: name)!
        s.spaceStore = SpaceOrderStore(defaults: d); s.spaceDocument = SpaceOrderDocument(); s.archive = ThreadArchiveStore(defaults: d)
        s.lens = lens
        s.endpoint = endpoint
        return s
    }

    private func settle() async { for _ in 0..<8 { await Task.yield() } }

    /// 等条件成立（有上限），不用固定次数的 yield；后台节拍与手动 tick 谁先拿到请求都可以。
    private func waitUntil(_ what: String, timeout: Double = 5, _ cond: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond(), Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(cond(), "等待超时：\(what)")
    }

    /// 一个有实时 state 的会话把列表写进 store；返回 store 供「重启后」的会话读取。
    private func savedStore(bridge: String? = "B1", lens: ThreadLens = .spaces, working: Set<Int> = [1]) async throws -> LastSeenStore {
        let st = store()
        let live = session(lens)
        let st0 = Self.state(6, working: working, bridge: bridge)
        live.stateOverride = { st0 }
        live.streamDisabled = true
        try await live.pullState()
        live.lens = lens
        await settle()
        live.lastSeen = st
        live.saveLastSeenListNow()
        st.flush()
        XCTAssertNotNil(st.readList(endpoint: "127.0.0.1:47821"), "实时快照已落盘")
        return st
    }

    private func cold(_ st: LastSeenStore, lens: ThreadLens = .spaces) -> MacSession {
        let s = session(lens)
        s.link = .connecting
        s.enableLastSeen(st)
        return s
    }

    // A：真实行与占位行同尺寸（骨架 = 真实行 + 占位数据）

    func testPlaceholderRowHasTheSameHeightAsARealRowAtBothSizes() {
        let s = MacSession()
        let real = RailRow(id: "t1", title: "一个会话标题", badgeText: "XY", badgeRole: nil, badgeColorSource: "proj", identityLine: "proj · claude", modelShort: "opus", modelAccessibility: nil,
                           place: "ws › tab", branch: "main", selected: false, current: false, pending: 0, activity: .idle, workingSince: nil, pinned: false, canArchive: false)
        func height(_ row: RailRow, _ size: DynamicTypeSize) -> CGFloat {
            let host = NSHostingView(rootView: TargetRowView(row: row).environment(s).dynamicTypeSize(size).frame(width: 300))
            return host.fittingSize.height
        }
        for size in [DynamicTypeSize.large, .xxxLarge] {
            XCTAssertEqual(height(.placeholder(0), size), height(real, size), accuracy: 1, "\(size)：占位行与真实行同高")
        }
    }

    // B：冷启动

    func testColdStartShowsTheSavedSidebarBeforeTheFirstStateAndNothingIsActionable() async throws {
        let st = try await savedStore()
        let s = cold(st)
        XCTAssertNil(s.state)
        let snap = s.railSnapshot
        XCTAssertEqual(snap.rows.count, 6, "首个 state 之前就显示上次的行")
        XCTAssertFalse(snap.sections.isEmpty)
        XCTAssertTrue(snap.rows.values.allSatisfy { $0.readOnly && !$0.canArchive && $0.pending == 0 && !$0.current && !$0.selected }, "行不携带可操作信息")
        XCTAssertTrue(snap.inbox.requests.isEmpty && snap.inbox.blockedWithoutCard.isEmpty, "恢复期间没有审批")
        XCTAssertFalse(s.hasLiveState, "没有实时 state：发送 / 审批 / 归档 / 删除 / 钉住入口不可用")
        XCTAssertNotNil(s.restoredRail)
        XCTAssertTrue(s.pendingApprovals.isEmpty && s.inboxModel.requests.isEmpty, "恢复期间没有审批（菜单栏 / 刘海无可发布内容）")
        s.setPinned("t1", true)
        XCTAssertFalse(s.marks(for: "t1").pinned, "恢复期间钉住无效")
        let sent = await s.send("hi", inThread: "t1")
        XCTAssertNil(sent, "恢复期间发送被拒")
        let av = s.archiveVersion
        s.performArchiveAction(.delete, "t1")
        XCTAssertEqual(s.archiveVersion, av, "恢复期间归档 / 删除无效")
        s.setSpaceGroupPinned(s.railSnapshot.sections.first?.id ?? "", true)
        XCTAssertTrue(s.spaceDocument.state.pinned.isEmpty, "恢复期间分组钉住无效")
    }

    func testInboxLensRestoresTheWorkingRows() async throws {
        let st = try await savedStore(lens: .inbox, working: [1, 2])
        let s = cold(st, lens: .inbox)
        XCTAssertEqual(s.railSnapshot.inbox.working.sorted(), ["t1", "t2"])
    }

    func testOpeningACachedThreadAtColdStartShowsUpdatingWithoutASkeletonAndTheFirstAnswerDoesNotFade() async throws {
        let st = try await savedStore()
        let cached = (0..<4).map { TranscriptItem(id: "c\($0)", role: $0 % 2 == 0 ? "user" : "assistant", text: "缓存 \($0)") }
        st.writeTranscript(cached, targetId: "t1", endpoint: "127.0.0.1:47821", bridgeId: "B1", generation: 0)
        st.flush()
        let s = cold(st)
        s.setTranscriptActive("t1")
        var states: [TranscriptPresentation.ContentState] = [s.transcriptContentState("t1")]
        XCTAssertEqual(s.transcripts["t1"]?.items.map(\.id), cached.map(\.id), "点击当帧就有上次正文")
        XCTAssertEqual(s.transcripts["t1"]?.hasMore, false, "恢复的正文不上翻")
        XCTAssertFalse(s.transcriptShowsSkeleton("t1"))
        XCTAssertEqual(states.last, .updating)
        // 首个 state 到达（连接成功），再读到首个应答：多出新行 n1
        s.link = .connected
        states.append(s.transcriptContentState("t1"))
        s.searchClientOverride = { FirstAnswer(cached + [TranscriptItem(id: "n1", role: "assistant", text: "新")]) }
        let token = try XCTUnwrap(s.transcriptActivation.current)
        await s.activeTranscriptTick(token)
        states.append(s.transcriptContentState("t1"))
        XCTAssertFalse(states.contains(.skeleton), "缓存显示到首个应答之间不出现骨架：\(states)")
        XCTAssertEqual(states.last, .content)
        let baseline = s.transcriptFadeBaseline["t1"]
        XCTAssertEqual(baseline, Set(cached.map(\.id) + ["n1"]), "基线含缓存与首个应答带来的行")
        XCTAssertTrue(LastSeenFade.fadingIds(ids: cached.map(\.id) + ["n1"], baseline: baseline, settled: true).isEmpty, "首个应答的新行不淡入（改前：knownIds 在 onChange 里才记，这一行会淡入）")
        XCTAssertEqual(LastSeenFade.fadingIds(ids: cached.map(\.id) + ["n1", "n2"], baseline: baseline, settled: true), ["n2"], "settle 之后实时追加的行淡入")
        XCTAssertTrue(LastSeenFade.fadingIds(ids: ["x"], baseline: nil, settled: true).isEmpty, "没有基线不淡入")
    }

    // D：身份与清理

    func testFirstStateWithTheSameBridgeIdReplacesTheRestoredSidebar() async throws {
        let st = try await savedStore(bridge: "B1")
        let s = cold(st)
        let st1 = Self.state(6, working: [1], bridge: "B1")
        s.stateOverride = { st1 }
        s.streamDisabled = true
        try await s.pullState()
        await settle()
        XCTAssertNil(s.restoredRail, "实时快照发布后恢复的显示被替换")
        XCTAssertTrue(s.hasLiveState)
        XCTAssertTrue(s.railSnapshot.rows.values.allSatisfy { !$0.readOnly })
    }

    func testFirstStateWithAnotherBridgeIdDropsTheRestoredRowsAndTheEndpointCache() async throws {
        let st = try await savedStore(bridge: "B1")
        let cached = [TranscriptItem(id: "c0", role: "user", text: "旧")]
        st.writeTranscript(cached, targetId: "t1", endpoint: "127.0.0.1:47821", bridgeId: "B1", generation: 0); st.flush()
        let s = cold(st)
        s.setTranscriptActive("t1")
        XCTAssertNotNil(s.transcripts["t1"])
        s.applyStateSnapshot(Self.state(6, bridge: "B2"))
        XCTAssertNil(s.restoredRail, "bridge.id 不符：立即丢弃显示")
        XCTAssertNil(s.transcripts["t1"], "恢复的旧正文一并丢弃")
        st.flush()
        XCTAssertNil(st.readList(endpoint: "127.0.0.1:47821"), "目录被清掉")
        XCTAssertNil(st.readTranscript(endpoint: "127.0.0.1:47821", targetId: "t1", bridgeId: "B1"))
    }

    func testWipeRacingAnInFlightWriteLeavesTheDirectoryEmpty() async throws {
        let st = try await savedStore()
        let s = cold(st)
        let list = LastSeenList(bridgeId: "B1", savedAt: Date(), rows: [LastSeenListRow(id: "t9", title: "x")])
        st.writeList(list, endpoint: "127.0.0.1:47821", generation: s.lastSeenGeneration(for: "127.0.0.1:47821")) // 在途：已提交、尚未落盘
        s.lastSeen = st
        s.wipeLastSeen(endpoint: "127.0.0.1:47821")
        st.writeList(list, endpoint: "127.0.0.1:47821", generation: 0) // wipe 之后才到的旧代次写入
        st.flush()
        let left = (try? FileManager.default.contentsOfDirectory(atPath: st.root.path)) ?? []
        XCTAssertTrue(left.isEmpty, "wipe 之后目录为空：\(left)")
        XCTAssertNil(s.restoredRail)
    }

    func testSavedFilesAreOwnerOnlyAndCarryNoApprovalsOrScope() async throws {
        let st = try await savedStore()
        let url = st.listURL("127.0.0.1:47821")
        var sb = stat(); XCTAssertEqual(stat(url.path, &sb), 0)
        XCTAssertEqual(sb.st_mode & 0o777, 0o600, "文件仅属主可读写")
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        for k in ["requests", "approval", "scope", "capabilities", "terminalId", "workspaceId"] { XCTAssertFalse(text.contains(k), "落盘内容不含 \(k)") }
    }

    // E：上限

    func testTwentyFiveTranscriptsLeaveTheTwentyNewestAndAnOversizedPageIsNotWritten() throws {
        let st = store()
        for i in 0..<25 { st.writeTranscript([TranscriptItem(id: "i\(i)", role: "user", text: String(repeating: "x", count: 2_000))], targetId: "t\(i)", endpoint: "ep", bridgeId: "B1", generation: 0); st.flush() }
        let dir = st.transcriptURL("ep", "t0").deletingLastPathComponent()
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(files.count, 20)
        XCTAssertNil(st.readTranscript(endpoint: "ep", targetId: "t0", bridgeId: "B1"), "最旧的先删")
        XCTAssertNotNil(st.readTranscript(endpoint: "ep", targetId: "t24", bridgeId: "B1"))
        let bytes = try files.reduce(0) { $0 + (try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent($1).path)[.size] as? Int ?? 0) }
        XCTAssertLessThanOrEqual(bytes, 8 << 20)
        st.writeTranscript([TranscriptItem(id: "big", role: "user", text: String(repeating: "x", count: 2 << 20))], targetId: "huge", endpoint: "ep", bridgeId: "B1", generation: 0); st.flush()
        XCTAssertNil(st.readTranscript(endpoint: "ep", targetId: "huge", bridgeId: "B1"), "超过 1MB 的页不落盘")
        XCTAssertEqual(st.droppedWrites, 1)
    }

    // 切换连接不 wipe：另一个端点的缓存互不命中

    func testAnotherEndpointNeverHitsTheSavedList() async throws {
        let st = try await savedStore()
        let s = session(); s.endpoint = BridgeEndpoint(host: "10.0.0.2", port: 47821); s.link = .connecting
        s.enableLastSeen(st)
        XCTAssertNil(s.restoredRail, "不同端点不命中")
        XCTAssertNotNil(st.readList(endpoint: "127.0.0.1:47821"), "也不被清掉")
    }

    // 必改 2：基线只在成功应答后记；失败挂起，重试带来的行不淡入；上翻更早页不淡入

    func testFirstAnswerFailureThenRetryStillKeepsTheNewRowsFromFading() async throws {
        let st = try await savedStore()
        let cached = (0..<3).map { TranscriptItem(id: "c\($0)", role: "user", text: "缓存 \($0)") }
        st.writeTranscript(cached, targetId: "t1", endpoint: "127.0.0.1:47821", bridgeId: "B1", generation: 0); st.flush()
        let s = cold(st)
        s.setTranscriptActive("t1")
        s.link = .connected
        let fresh = cached + [TranscriptItem(id: "n1", role: "assistant", text: "新")]
        let flaky = FailThenPage(fresh)
        s.searchClientOverride = { flaky }
        let token = try XCTUnwrap(s.transcriptActivation.current)
        await s.activeTranscriptTick(token) // 失败：确认了但没有页面
        XCTAssertNil(s.transcriptFadeBaseline["t1"], "失败不记基线（改前记成只含缓存，重试带来的 n1 会淡入）")
        s.transcripts["t1"]?.dirty = true
        await s.activeTranscriptTick(token) // 重试成功
        let b = try XCTUnwrap(s.transcriptFadeBaseline["t1"])
        XCTAssertTrue(b.contains("n1"))
        XCTAssertTrue(LastSeenFade.fadingIds(ids: fresh.map(\.id), baseline: b, settled: true).isEmpty, "失败后重试带来的行不淡入")
    }

    func testFailureWithNoContentDoesNotMakeTheWholeColumnFadeOnTheFirstPage() async throws {
        let s = session()
        s.link = .connected
        s.setTranscriptActive("t1")
        let page = [TranscriptItem(id: "a", role: "user", text: "1"), TranscriptItem(id: "b", role: "assistant", text: "2")]
        let flaky = FailThenPage(page)
        s.searchClientOverride = { flaky }
        let token = try XCTUnwrap(s.transcriptActivation.current)
        await s.activeTranscriptTick(token)
        XCTAssertNil(s.transcriptFadeBaseline["t1"])
        s.transcripts["t1"]?.dirty = true
        await s.activeTranscriptTick(token)
        let b = try XCTUnwrap(s.transcriptFadeBaseline["t1"])
        XCTAssertEqual(b, ["a", "b"], "改前：基线是空集，整列淡入")
    }

    func testAnOlderPageLoadedAboveTheKnownRowsDoesNotFade() {
        let fading = LastSeenFade.fadingIds(ids: ["o0", "o1", "c0", "c1", "n1"], baseline: ["c0", "c1"], settled: true)
        XCTAssertEqual(fading, ["n1"], "上翻加载的更早页在已知末行之前不淡入；末行之后的新行淡入")
    }

    // 必改 4：正文按 bridgeId 匹配

    func testASavedTranscriptOfAnotherBridgeIsNeverShownEvenAfterAStateArrived() async throws {
        let st = try await savedStore(bridge: "B1")
        st.writeTranscript([TranscriptItem(id: "c0", role: "user", text: "旧")], targetId: "t1", endpoint: "127.0.0.1:47821", bridgeId: "B1", generation: 0); st.flush()
        let s = session()
        s.link = .connected
        s.enableLastSeen(st)
        s.applyStateSnapshot(Self.state(6, bridge: "B2")) // 已有实时 state，bridge.id 不同
        s.setTranscriptActive("t1")
        XCTAssertNil(s.transcripts["t1"], "state 之后打开线程：另一台 Bridge 的正文按未命中")
        // 没有列表（bridgeId 未知）、也没有 state：不读
        let st2 = store()
        st2.writeTranscript([TranscriptItem(id: "c0", role: "user", text: "旧")], targetId: "t1", endpoint: "127.0.0.1:47821", bridgeId: "B1", generation: 0); st2.flush()
        let s2 = cold(st2)
        s2.setTranscriptActive("t1")
        XCTAssertNil(s2.transcripts["t1"], "身份未知不显示")
        XCTAssertNotNil(st2.readTranscript(endpoint: "127.0.0.1:47821", targetId: "t1", bridgeId: "B1"), "也不会因此清掉缓存")
    }

    // 视图层探针（C）：真实 MainWindow，冷启动 → 首个应答，无淡入、无骨架；无缓存时骨架探针会计数（正控）

    func testHostedColdStartNeverFadesOrShowsASkeletonWhenACachedPageExists() async throws {
        guard NSScreen.main != nil else { throw XCTSkip("没有屏幕") }
        let ud = UserDefaults.standard
        let keys = ["palmhelm.mainPage", "palmhelm.sidebarShown"]
        let previous = keys.map { ud.object(forKey: $0) }
        ud.set(0, forKey: "palmhelm.mainPage"); ud.set(true, forKey: "palmhelm.sidebarShown")
        defer { for (k, v) in zip(keys, previous) { if let v { ud.set(v, forKey: k) } else { ud.removeObject(forKey: k) } } }
        let st = try await savedStore()
        let cached = (0..<6).map { TranscriptItem(id: "c\($0)", role: $0 % 2 == 0 ? "user" : "assistant", text: "缓存 \($0)") }
        st.writeTranscript(cached, targetId: "t1", endpoint: "127.0.0.1:47821", bridgeId: "B1", generation: 0); st.flush()
        for withCache in [true, false] {
            let s: MacSession
            if withCache { s = cold(st) } else { // 正控：有实时 state、没有缓存、读取不应答 → 骨架
                s = session()
                let live = Self.state(6, bridge: "B1")
                s.stateOverride = { live }
                s.streamDisabled = true
                try await s.pullState()
                s.link = .connecting
            }
            s.preferences = UserDefaults(suiteName: suites[0])!
            s.setCredentialsForTest(endpoint: endpoint, token: "t")
            s.streamDisabled = true
            let hang = NeverAnswers()
            s.searchClientOverride = { hang } // 挂载后的首次读取不应答：骨架 / 缓存状态停在原地，由下面放行首个应答
            s.selectedTarget = "t1"; s.selectedThread = "t1"
            let settings = EngineSettings(defaults: UserDefaults(suiteName: "LastSeenHost.\(UUID().uuidString)")!)
            let hv = NSHostingView(rootView: MainWindow().environment(s).environment(BridgeEngine(settings: settings)).environment(settings).frame(width: 1100, height: 700))
            let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false; win.contentView = hv; win.orderBack(nil)
            defer { win.orderOut(nil); win.contentView = nil; win.close() }
            func spin(_ sec: Double) async {
                try? await Task.sleep(for: .seconds(sec / 2)); hv.needsLayout = true; hv.layoutSubtreeIfNeeded(); try? await Task.sleep(for: .seconds(sec / 2))
            }
            await spin(0.6)
            s.setTranscriptActive("t1")
            await spin(0.6)
            s.link = .connected
            s.searchClientOverride = { FirstAnswer(cached + [TranscriptItem(id: "n1", role: "assistant", text: "新")]) }
            if let token = s.transcriptActivation.current { await s.activeTranscriptTick(token) }
            await spin(0.8)
            if withCache {
                XCTAssertEqual(s.threadRenderProbe.skeletons, 0, "有缓存：从缓存显示到首个应答之间没有骨架")
                XCTAssertEqual(s.threadRenderProbe.fadeIns, 0, "有缓存：首个应答带来的行不淡入")
            } else {
                XCTAssertGreaterThan(s.threadRenderProbe.skeletons, 0, "正控：没有缓存时骨架探针会计数")
            }
            s.setTranscriptActive(nil)
        }
    }

    // A2-004：两端一致性

    func testWipeOfOneEndpointDoesNotDropAnotherEndpointsInFlightWrite() async throws {
        let st = store()
        let s = session(); s.lastSeen = st
        let list = LastSeenList(bridgeId: "B", savedAt: Date(), rows: [LastSeenListRow(id: "t1", title: "x")])
        let a = "10.0.0.1:1", b = "10.0.0.2:1"
        st.writeList(list, endpoint: b, generation: s.lastSeenGeneration(for: b)) // B 在途
        s.wipeLastSeen(endpoint: a)
        st.writeList(list, endpoint: a, generation: 0) // A 的旧代次：丢
        st.flush()
        XCTAssertNotNil(st.readList(endpoint: b), "wipe A 不影响 B")
        XCTAssertNil(st.readList(endpoint: a))
        s.wipeLastSeen(endpoint: nil)
        st.writeList(list, endpoint: b, generation: 1)
        st.flush()
        XCTAssertNil(st.readList(endpoint: b), "全局 wipe 抬高所有端点的最低代次")
    }

    func testBridgeMismatchGoesThroughWipeAndDropsALateWriteFromBeforeIt() async throws {
        let st = try await savedStore(bridge: "B1")
        let s = cold(st)
        let key = "127.0.0.1:47821"
        let before = s.lastSeenGeneration(for: key)
        s.applyStateSnapshot(Self.state(6, bridge: "B2"))
        XCTAssertGreaterThan(s.lastSeenGeneration(for: key), before, "不符走 wipe：代次抬高")
        st.writeList(LastSeenList(bridgeId: "B1", savedAt: Date()), endpoint: key, generation: before)
        st.flush()
        XCTAssertNil(st.readList(endpoint: key), "抬代次之前提交的在途写入作废")
    }

    func testNilBridgeIdIsStoredAsNilAndMatchesNilNotLocal() async throws {
        let st = store()
        let live = session()
        let noId = try JSONDecoder().decode(BridgeState.self, from: Data(#"{"occupancy":"free","targets":[{"projectName":"p0","id":"t0","online":true,"status":"idle"}],"history":{"highWater":0,"items":[]},"observation":{"t":1900000000000,"complete":true,"fresh":true}}"#.utf8))
        live.stateOverride = { noId }; live.streamDisabled = true
        try await live.pullState(); await settle()
        live.lastSeen = st; live.saveLastSeenListNow(); st.flush()
        let list = try XCTUnwrap(st.readList(endpoint: "127.0.0.1:47821"))
        XCTAssertNil(list.bridgeId, "没有 bridge.id 就存 nil，不存 \"local\"")
        let s = cold(st)
        s.applyStateSnapshot(noId)
        XCTAssertNotNil(s.restoredRail, "nil 与 nil 相等：保留恢复的显示直到实时快照发布")
        s.applyStateSnapshot(Self.state(1, bridge: "B9"))
        let s2 = cold(st)
        s2.applyStateSnapshot(Self.state(1, bridge: "B9"))
        XCTAssertNil(s2.restoredRail, "nil 与有 id 的 Bridge 不同")
    }

    func testTranscriptIsSavedAsTheFollowingPageWithoutReceiptsOrContinuations() async throws {
        let st = try await savedStore()
        let live = session()
        live.stateOverride = { Self.state(2, bridge: "B1") }; live.streamDisabled = true
        try await live.pullState(); await settle()
        live.lastSeen = st
        var t = TranscriptThread(); t.status = .ok
        t.items = [TranscriptItem(id: "a", role: "assistant", text: "长", truncated: true, continuation: "tok-1")]
        live.transcripts["t1"] = t
        live.saveLastSeenTranscript("t1"); st.flush()
        let back = try XCTUnwrap(st.readTranscript(endpoint: "127.0.0.1:47821", targetId: "t1", bridgeId: "B1"))
        XCTAssertNil(back.first?.continuation, "续读令牌不落盘")
        XCTAssertNil(back.first?.receipt)
    }

    func testRestoreOnlyFillsAMissingThreadAndNeverOverwritesAnExistingState() async throws {
        let st = try await savedStore()
        st.writeTranscript([TranscriptItem(id: "c0", role: "user", text: "缓存")], targetId: "t1", endpoint: "127.0.0.1:47821", bridgeId: "B1", generation: 0); st.flush()
        let s = cold(st)
        var failed = TranscriptThread(); failed.status = .failed("x")
        s.transcripts["t1"] = failed
        s.restoreLastSeenTranscriptIfNeeded("t1")
        XCTAssertEqual(s.transcripts["t1"]?.items.count, 0, "已有条目（.failed）不被覆盖")
        XCTAssertNotEqual(s.transcripts["t1"]?.status, .ok)
    }

    // MARK: #344 两端同名的裁决单测（差异 1–5；mobile 同名）

    func testDifference1_FadeFollowsTheLastKnownRow() {
        // 新行必须排在“最后一个已知行”之后才淡入；没有已知行（空基线）不淡入；窗口不从 0 开始也按完整顺序判定。
        let all = (0..<100).map { "r\($0)" } + ["new"]
        XCTAssertEqual(LastSeenFade.fadingIds(ids: all, baseline: Set(all.dropLast()), settled: true), ["new"])
        XCTAssertTrue(LastSeenFade.fadingIds(ids: ["a", "b"], baseline: [], settled: true).isEmpty, "空内容不整列淡入（#199）")
        XCTAssertTrue(LastSeenFade.fadingIds(ids: ["o", "a"], baseline: ["a"], settled: true).isEmpty, "上翻更早页不淡入")
        XCTAssertTrue(LastSeenFade.fadingIds(ids: ["first"], baseline: [], settled: true).isEmpty, "空会话第一条不淡入（有意变化）")
    }

    func testDifference2_FadeIgnoresRole() {
        // Kit 不带角色：助手行与用户行结果相同（mobile 的助手行排除在调用点）。
        XCTAssertEqual(LastSeenFade.fadingIds(ids: ["a", "n"], baseline: ["a"], settled: true), ["n"])
    }

    func testDifference3_NotPairedInitialIsConnectingWhenRestored() async throws {
        let st = try await savedStore()
        let s = cold(st)
        XCTAssertNotNil(s.restoredRail)
        s.link = .notPaired
        XCTAssertEqual(s.transcriptLink, .connecting, "冷启动首帧：link 还是初值，但已有恢复的列表")
        s.link = .offline(LText("连不上"))
        XCTAssertEqual(s.transcriptLink, .disconnected, "引擎没起来 / 连不上：不常驻「正在更新」")
        XCTAssertEqual(LastSeenBanner.text(restoredShown: s.restoredRail != nil, link: s.transcriptLink), .stale)
    }

    func testDifference4_TranscriptIsSavedAsSoonAsStateArrivesEvenWhileTheRestoredListShows() async throws {
        let st = try await savedStore()
        let s = cold(st)
        s.stateOverride = { Self.state(2, bridge: "B1") }; s.streamDisabled = true
        try await s.pullState()
        XCTAssertNotNil(s.state)
        var t = TranscriptThread(); t.status = .ok
        t.items = [TranscriptItem(id: "a", role: "user", text: "x")]
        s.transcripts["t1"] = t
        s.saveLastSeenTranscript("t1"); st.flush()
        XCTAssertNotNil(st.readTranscript(endpoint: "127.0.0.1:47821", targetId: "t1", bridgeId: "B1"), "门禁是 state != nil")
    }

    func testDifference5_DisconnectedShowsTheStaleBannerAndConnectingShowsUpdating() {
        XCTAssertEqual(LastSeenBanner.text(restoredShown: true, link: .connecting), .updating)
        XCTAssertEqual(LastSeenBanner.text(restoredShown: true, link: .disconnected), .stale)
        XCTAssertNil(LastSeenBanner.text(restoredShown: true, link: .connected))
    }

    func testEvictionIgnoresTempFilesAndDeductsTheListSize() throws {
        let st = store()
        let ep = "ep"
        st.writeList(LastSeenList(bridgeId: "B", savedAt: Date(), rows: [LastSeenListRow(id: "t", title: "x")]), endpoint: ep, generation: 0)
        st.writeTranscript([TranscriptItem(id: "i", role: "user", text: "x")], targetId: "t0", endpoint: ep, bridgeId: "B", generation: 0); st.flush()
        let dir = st.transcriptURL(ep, "t0").deletingLastPathComponent()
        try Data(count: 9 << 20).write(to: dir.appendingPathComponent(".tmp-leftover"))
        st.writeTranscript([TranscriptItem(id: "i", role: "user", text: "y")], targetId: "t1", endpoint: ep, bridgeId: "B", generation: 0); st.flush()
        XCTAssertNotNil(st.readTranscript(endpoint: ep, targetId: "t0", bridgeId: "B"), "残留的 .tmp 不算额度，不会挤掉正常文件")
        XCTAssertNotNil(st.readTranscript(endpoint: ep, targetId: "t1", bridgeId: "B"))
    }

    func testRootStaysPrivateAndExcludedFromBackupAfterAFullWipe() throws {
        let st = store()
        st.wipe(endpoint: nil, minGeneration: 1); st.flush()
        st.writeList(LastSeenList(bridgeId: "B", savedAt: Date(), rows: [LastSeenListRow(id: "t", title: "x")]), endpoint: "ep", generation: 1); st.flush()
        let v = try st.root.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(v.isExcludedFromBackup, true)
        var sb = stat(); XCTAssertEqual(stat(st.root.path, &sb), 0)
        XCTAssertEqual(sb.st_mode & 0o777, 0o700)
    }

    func testActivationClearsTheFadeBaselineAndDroppingAThreadRemovesIt() {
        let s = session()
        s.transcriptFadeBaseline["t1"] = ["a"]
        s.setTranscriptActive("t1")
        XCTAssertNil(s.transcriptFadeBaseline["t1"], "新激活清基线")
        s.setTranscriptActive(nil)
    }

    // #321：窗格已关闭（agent_absent）。无缓存不停在骨架；有磁盘缓存保留内容并标陈旧，全程没有骨架。

    func testClosedPaneWithNoCacheSettlesToTheUnavailableCardNotTheSkeleton() async throws {
        let s = session()
        s.link = .connected
        s.setTranscriptActive("t1")
        XCTAssertEqual(s.transcriptContentState("t1"), .skeleton, "首个应答之前是骨架（对照）")
        let client = AgentAbsent()
        s.searchClientOverride = { client }
        let token = try XCTUnwrap(s.transcriptActivation.current)
        await s.activeTranscriptTick(token)
        await waitUntil("首个应答被采纳") { s.transcriptSettled("t1") }
        XCTAssertTrue(s.transcriptSettled("t1"), "确认已写入：走 TranscriptUnavailableCard，不走 noContentRetry 覆盖层")
        XCTAssertNotEqual(s.transcriptContentState("t1"), .skeleton)
        XCTAssertFalse(s.transcriptShowsSkeleton("t1"))
        XCTAssertEqual(s.transcripts["t1"]?.status, .unavailable)
        XCTAssertEqual(s.transcripts["t1"]?.unavailableReason, "agent_absent")
        XCTAssertTrue(s.transcripts["t1"]?.items.isEmpty ?? false)
    }

    func testClosedPaneWithADiskCacheKeepsTheContentMarksItStaleAndNeverShowsASkeleton() async throws {
        let st = try await savedStore()
        let cached = (0..<3).map { TranscriptItem(id: "c\($0)", role: $0 % 2 == 0 ? "user" : "assistant", text: "缓存 \($0)") }
        st.writeTranscript(cached, targetId: "t1", endpoint: "127.0.0.1:47821", bridgeId: "B1", generation: 0); st.flush()
        let s = cold(st)
        s.link = .connected
        XCTAssertNil(s.transcripts["t1"], "内存里没有")
        s.setTranscriptActive("t1")
        var seen: [TranscriptPresentation.ContentState] = [s.transcriptContentState("t1")]
        XCTAssertEqual(s.transcripts["t1"]?.items, cached, "激活当帧：条目等于磁盘里那一页")
        XCTAssertEqual(seen.last, .updating)
        let client = AgentAbsent()
        await client.setOnFetch { [unowned s] in seen.append(s.transcriptContentState("t1")) } // 请求进行中再采一次
        s.searchClientOverride = { client }
        let token = try XCTUnwrap(s.transcriptActivation.current)
        await s.activeTranscriptTick(token)
        await waitUntil("首个应答被采纳") { s.transcriptSettled("t1") }
        seen.append(s.transcriptContentState("t1"))
        XCTAssertEqual(s.transcripts["t1"]?.items, cached, "首个应答之后条目不变")
        XCTAssertEqual(s.transcripts["t1"]?.stale, true)
        XCTAssertEqual(s.transcriptContentState("t1"), .staleCached)
        XCTAssertFalse(seen.contains(.skeleton), "从头到尾没有骨架：\(seen)")
    }

    // MARK: A2-095 预勾补测（M1 / C14 / C19 / M5 / C16 / C10）

    func testClickingARowWhileRestoredMovesTheHighlight() async throws {
        let s = cold(try await savedStore())
        s.selectedTarget = "t1"; s.publishRailSelection()
        XCTAssertTrue(s.railSnapshot.rows["t1"]?.selected == true, "恢复期间点行：高亮跟着走")
        s.selectedTarget = "t2"; s.publishRailSelection()
        XCTAssertTrue(s.railSnapshot.rows["t1"]?.selected == false && s.railSnapshot.rows["t2"]?.selected == true)
    }

    func testTheFirstFrameAfterLaunchCountsAsConnectingWhenACacheWasRestored() async throws {
        let s = session()
        s.link = .notPaired // 冷启动的初值，连接还没开始
        XCTAssertEqual(s.transcriptLink, .disconnected, "没有缓存：真的没配对")
        s.enableLastSeen(try await savedStore())
        XCTAssertEqual(s.transcriptLink, .connecting, "有缓存：首帧是 .updating，不是「无法更新」")
    }

    func testOnlyRowsReferencedBySectionsAreSaved() async throws {
        let live = session()
        let st0 = Self.state(6, working: [1], bridge: "B1")
        live.stateOverride = { st0 }; live.streamDisabled = true
        try await live.pullState()
        live.lens = .spaces
        await settle()
        var snap = live.railStore
        XCTAssertFalse(snap.rows.isEmpty)
        var extra = snap.rows["t0"]!; extra.id = "zz"; snap.rows["zz"] = extra
        let list = MacSession.lastSeenList(from: snap, bridgeId: "B1")
        XCTAssertFalse(list.rows.contains { $0.id == "zz" }, "没被分组引用的行不落盘")
        XCTAssertTrue(list.rows.contains { $0.id == "t0" })
    }

    // K6：线程标题、分组标题与视角随列表落盘；视角只作恢复期显示覆盖，不改用户偏好。
    func testConversationTitlesSectionTitlesAndLensRoundTripWithoutTouchingTheLensPreference() async throws {
        let st = try await savedStore(lens: .inbox)
        let s = cold(st, lens: .spaces)
        s.lens = .spaces
        let snap = try XCTUnwrap(s.restoredRail)
        let id = try XCTUnwrap(snap.rows.keys.sorted().first)
        var live = MacSession.lastSeenList(from: snap, bridgeId: "B1", conversationTitles: [id: "对话零"], lens: "inbox")
        XCTAssertEqual(live.lens, "inbox")
        XCTAssertEqual(live.rows.first { $0.id == id }?.conversationTitle, "对话零")
        live.sections = live.sections.map { var x = $0; x.title = "组名"; return x }
        let back = MacSession.restoredRailSnapshot(live, scope: "scope")
        XCTAssertEqual(back.rows[id]?.conversationTitle, "对话零")
        XCTAssertTrue(back.sections.allSatisfy { $0.title == "组名" }, "分组标题用落盘的，不再按行位置猜")
        XCTAssertEqual(s.displayLens, ThreadLens(rawValue: s.restoredLens ?? "") ?? .spaces)
        XCTAssertEqual(s.lens, .spaces, "恢复的视角不赋给 lens")
    }

    func testAnEndpointChangeAfterCredentialsDropsTheRestoredDisplayButKeepsTheDisk() async throws {
        let st = try await savedStore()
        let s = cold(st)
        XCTAssertNotNil(s.restoredRail)
        s.endpoint = BridgeEndpoint(host: "127.0.0.1", port: 1) // loadCredentials 换了端点
        s.revalidateLastSeenEndpoint()
        XCTAssertNil(s.restoredRail, "按旧端点恢复的显示不能留给新端点")
        XCTAssertNotNil(st.readList(endpoint: "127.0.0.1:47821"), "旧端点的盘不动")
    }

    func testWritingAfterAWipeOfEverythingStillKeepsTheRootPrivate() async throws {
        let st = try await savedStore()
        st.wipe(endpoint: nil, minGeneration: 1)
        st.writeList(LastSeenList(bridgeId: "B1", savedAt: Date(), rows: [LastSeenListRow(id: "t1", title: "x")]), endpoint: "127.0.0.1:47821", generation: 2); st.flush()
        var sb = stat(); XCTAssertEqual(stat(st.root.path, &sb), 0)
        XCTAssertEqual(sb.st_mode & 0o777, 0o700, "根目录仍是 0700")
        XCTAssertEqual(try st.root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true, "仍排除备份")
        XCTAssertNotNil(st.readList(endpoint: "127.0.0.1:47821"))
    }

    func testActivationAndEvictionBothClearTheFadeBaseline() {
        let s = session()
        s.transcriptFadeBaseline["t1"] = ["a"]
        s.setTranscriptActive("t1")
        XCTAssertNil(s.transcriptFadeBaseline["t1"], "新激活：基线重来")
        s.transcriptFadeBaseline["t2"] = []
        s.dropTranscript("t2")
        XCTAssertNil(s.transcriptFadeBaseline["t2"], "淘汰时一并删除")
    }

    func testATranscriptRestoredAfterAStateArrivedSurvivesTheNextStateFrameAndTheDirectoryStays() async throws {
        let st = try await savedStore(bridge: "B1")
        let cached = [TranscriptItem(id: "c0", role: "user", text: "旧")]
        st.writeTranscript(cached, targetId: "t1", endpoint: "127.0.0.1:47821", bridgeId: "B1", generation: 0); st.flush()
        let s = session(); s.link = .connected
        s.enableLastSeen(st)
        s.applyStateSnapshot(Self.state(6, bridge: "B1")) // 先有 state
        s.setTranscriptActive("t1")                       // 再从盘恢复正文
        XCTAssertEqual(s.transcripts["t1"]?.items.map(\.id), ["c0"])
        s.applyStateSnapshot(Self.state(6, bridge: "B1")) // 下一个 state 帧
        XCTAssertEqual(s.transcripts["t1"]?.items.map(\.id), ["c0"], "下一帧不清正文")
        st.flush()
        XCTAssertNotNil(st.readList(endpoint: "127.0.0.1:47821"), "目录不被删")
        XCTAssertNotNil(st.readTranscript(endpoint: "127.0.0.1:47821", targetId: "t1", bridgeId: "B1"))
    }

    func testLeftoverTempFilesAreSweptAndNeverCountTowardTheBudget() async throws {
        let st = try await savedStore()
        let dir = st.transcriptURL("127.0.0.1:47821", "t1").deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stray = dir.appendingPathComponent(".tmp-stray")
        try Data(count: 1000).write(to: stray)
        st.writeTranscript([TranscriptItem(id: "c0", role: "user", text: "x")], targetId: "t1", endpoint: "127.0.0.1:47821", bridgeId: "B1", generation: 0); st.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray.path), "淘汰时清掉残留临时文件")
        let stray2 = dir.appendingPathComponent(".tmp-stray2")
        try Data(count: 10).write(to: stray2)
        _ = LastSeenStore(root: st.root).droppedWrites // init 的清扫在队列上，droppedWrites 同步等它
        XCTAssertFalse(FileManager.default.fileExists(atPath: stray2.path), "启动时清掉")
    }

    /// 底栏说明的两个判定（视图直接用它们）。宿主视图的辅助功能树在测试里取不到 SwiftUI 文字，所以断言判定本身；真实呈现由 O1 录屏核对。
    func testFooterGatesStayQuietWhileRestoredAndSpeakOnceAStateIsLive() async throws {
        let s = cold(try await savedStore())
        s.connectionModeProvider = { .remote } // 远程模式冷启动：连接中 canControl 为 false，这是原先闪「只读」的来源
        XCTAssertTrue(s.footerRestoring, "恢复期：同高禁用占位，不进入「不在 Bridge 列表」「不支持直接发送」分支")
        XCTAssertFalse(s.showsReadOnlyNote, "恢复期不闪「只读」说明与菜单提示（canControl 此时为 false）")
        XCTAssertFalse(s.canControl)
        let live = session(); live.link = .connected
        let st0 = Self.state(6, bridge: "B1")
        live.stateOverride = { st0 }; live.streamDisabled = true
        try await live.pullState()
        XCTAssertFalse(live.footerRestoring)
        XCTAssertEqual(live.showsReadOnlyNote, !live.canControl, "有 state 后照常：只读身份才说明")
        let remote = session(); remote.link = .connecting; remote.connectionModeProvider = { .remote }
        XCTAssertTrue(remote.footerRestoring && !remote.showsReadOnlyNote, "没有 state 也没有缓存：同样不闪")
    }

    func testAZeroTargetStateFromTheSameBridgeEndsTheRestoredDisplayInThatFrame() async throws {
        for id in ["B1", nil] as [String?] {
            let s = cold(try await savedStore(bridge: id))
            XCTAssertNotNil(s.restoredRail)
            s.link = .connected
            s.publishRail(RailSnapshot(scope: s.railScope)) // state 之前已发布过一份同 scope 的空快照（无 id 的 Bridge：railBridgeId 前后都是 local，scope 不变）
            s.applyStateSnapshot(Self.state(0, bridge: id)) // 同一台 Bridge，现在一个 target 都没有：实时快照与现有 railStore 可能相等
            await settle()
            XCTAssertNil(s.restoredRail, "bridge.id=\(id ?? "nil")：实时 state 到达后恢复的显示退场")
            XCTAssertTrue(s.hasLiveState)
        }
    }

    // 头部「正在更新」/ 「未连接」与正文「无法更新」同口径（A1-016/017）。
    func testRestoringHeaderSaysUpdatingWhileConnectingAndNotConnectedOnceDisconnected() async throws {
        let s = cold(try await savedStore())
        s.setCredentialsForTest(endpoint: endpoint, token: "tok")
        s.link = .notPaired
        XCTAssertEqual(s.transcriptLink, .connecting)
        XCTAssertEqual(s.restoringStatusText, "正在更新")
        s.disconnect(reason: LText("Bridge 已停止"))
        XCTAssertEqual(s.transcriptLink, .disconnected)
        XCTAssertEqual(s.restoringStatusText, "未连接")
    }

    func testStaleNoteFollowsContentStateNotTheRawStaleFlag() async throws {
        let s = cold(try await savedStore())
        s.setCredentialsForTest(endpoint: endpoint, token: "tok")
        var t = TranscriptThread(); t.status = .ok; t.items = [TranscriptItem(id: "a", role: "assistant", text: "正文")]; t.markStale()
        s.transcripts["t1"] = t
        s.link = .notPaired
        XCTAssertEqual(s.transcriptContentState("t1"), .updating)
        XCTAssertFalse(s.transcriptShowsStaleNote("t1"), "连接中读失败过：只显示「正在更新」，不同时说「无法更新」")
        s.disconnect(reason: LText("Bridge 已停止"))
        XCTAssertEqual(s.transcriptContentState("t1"), .staleCached)
        XCTAssertTrue(s.transcriptShowsStaleNote("t1"))
    }

    func testCanRetryReadHidesRetryForUnlistedOrOfflineTargets() throws {
        func target(_ online: String) throws -> TargetSummary { try JSONDecoder().decode(TargetSummary.self, from: Data(#"{"projectName":"p","id":"t0"\#(online),"status":"idle"}"#.utf8)) }
        XCTAssertTrue(MacSession.canRetryRead(target: nil, hasState: false), "恢复期：不知道，照常给")
        XCTAssertFalse(MacSession.canRetryRead(target: nil, hasState: true), "目标不在列表（#306）")
        XCTAssertTrue(MacSession.canRetryRead(target: try target(#","online":true"#), hasState: true))
        XCTAssertTrue(MacSession.canRetryRead(target: try target(""), hasState: true), "旧 Bridge 不报 online：按在线")
        XCTAssertFalse(MacSession.canRetryRead(target: try target(#","online":false"#), hasState: true), "最近关闭：目标仍登记但不在线")
    }

    // M1：已配对（钥匙串里有凭据）但引擎不会自己起来：link 停在初值也不能常驻「正在更新」。
    func testPairedButEngineDownDisconnectsInsteadOfShowingUpdatingForever() async throws {
        let s = cold(try await savedStore())
        s.setCredentialsForTest(endpoint: endpoint, token: "tok")
        s.link = .notPaired
        XCTAssertTrue(s.isPaired)
        XCTAssertEqual(s.transcriptLink, .connecting, "引擎正在启动：先不闪未连接")
        XCTAssertFalse(BridgeDownDisconnect.shouldDisconnect(link: s.link, isPaired: s.isPaired, hasRestored: s.restoredRail != nil, status: .starting))
        XCTAssertTrue(BridgeDownDisconnect.shouldDisconnect(link: s.link, isPaired: s.isPaired, hasRestored: s.restoredRail != nil, status: .stopped))
        XCTAssertTrue(BridgeDownDisconnect.shouldDisconnect(link: s.link, isPaired: s.isPaired, hasRestored: s.restoredRail != nil, status: .failed(LText("没有二进制"))))
        s.disconnect(reason: LText("Bridge 已停止"))
        XCTAssertEqual(s.transcriptLink, .disconnected)
        XCTAssertEqual(LastSeenBanner.text(restoredShown: s.restoredRail != nil, link: s.transcriptLink), .stale)
        XCTAssertFalse(BridgeDownDisconnect.shouldDisconnect(link: s.link, isPaired: s.isPaired, hasRestored: s.restoredRail != nil, status: .stopped), "已断开后不重复处理")
        let bare = session() // 没有恢复列表：只有 isPaired 能让初值算连接中
        bare.setCredentialsForTest(endpoint: endpoint, token: "tok"); bare.link = .notPaired
        XCTAssertEqual(bare.transcriptLink, .connecting, "已配对、引擎启动中：连接中，不是未配对")
        bare.disconnect(reason: LText("Bridge 已停止"))
        XCTAssertEqual(bare.transcriptLink, .disconnected)
        XCTAssertFalse(BridgeDownDisconnect.shouldDisconnect(link: .notPaired, isPaired: false, hasRestored: false, status: .stopped), "从未配对且无恢复列表：保持未配对")
    }

    func testBannerLabelsMatchTheKitTexts() {
        XCTAssertEqual(LastSeenBannerLabel.string(.updating), String(localized: "正在更新"))
        XCTAssertEqual(LastSeenBannerLabel.string(.stale), String(localized: "未连接 · 以下是上次同步的快照"))
    }

    // 调用点：窗口不从 0 开始（挂载 / 可见子集）时，新行仍按完整 items 淡入。
    func testFadingItemIdsUseTheFullItemListAtTheCallSite() throws {
        let s = session()
        s.link = .connected
        s.setTranscriptActive("t1")
        s.transcriptConfirmedToken = try XCTUnwrap(s.transcriptActivation.current)
        var t = TranscriptThread(); t.status = .ok
        t.items = [TranscriptItem(id: "a", role: "user", text: "1"), TranscriptItem(id: "b", role: "assistant", text: "2"), TranscriptItem(id: "n", role: "user", text: "3")]
        s.transcriptFadeBaseline["t1"] = ["a", "b"]
        XCTAssertTrue(s.transcriptSettled("t1"))
        XCTAssertEqual(s.fadingItemIds(t, "t1"), ["n"], "按完整 items：n 在最后一个已知行之后，淡入")
        XCTAssertEqual(LastSeenFade.fadingIds(ids: ["n"], baseline: ["a", "b"], settled: true), [], "只给挂载窗口的子集（没有已知行）不淡入：调用点必须传完整 items")
    }

    func testRestoredLensIsClearedWhenTheRestoredListRetires() async throws {
        let s = cold(try await savedStore(lens: .inbox))
        XCTAssertNotNil(s.restoredLens)
        s.link = .connected
        s.applyStateSnapshot(Self.state(6, bridge: "B1"))
        await settle()
        XCTAssertNil(s.restoredRail)
        XCTAssertNil(s.restoredLens, "恢复列表退场时视角覆盖一起清掉")
    }

    // O1 实测：钥匙串读不到（isPaired 假）但有恢复列表、引擎停止：界面按「连接中」常驻「正在更新」，必须同口径断开。
    func testRestoredListWithoutCredentialsAndEngineDownDisconnects() async throws {
        let s = cold(try await savedStore())
        s.link = .notPaired
        XCTAssertFalse(s.isPaired)
        XCTAssertNotNil(s.restoredRail)
        XCTAssertEqual(s.transcriptLink, .connecting)
        XCTAssertFalse(BridgeDownDisconnect.shouldDisconnect(link: s.link, isPaired: s.isPaired, hasRestored: s.restoredRail != nil, status: .starting))
        XCTAssertTrue(BridgeDownDisconnect.shouldDisconnect(link: s.link, isPaired: s.isPaired, hasRestored: s.restoredRail != nil, status: .stopped))
        s.disconnect(reason: LText("Bridge 已停止"))
        XCTAssertEqual(s.transcriptLink, .disconnected)
        XCTAssertEqual(LastSeenBanner.text(restoredShown: s.restoredRail != nil, link: s.transcriptLink), .stale)
        // 连续两轮刷新不翻转：断开后 link 是 .offline，该分支不再处理；没有凭据时 disconnect 只停流、改 link。
        for _ in 0..<2 {
            XCTAssertFalse(BridgeDownDisconnect.shouldDisconnect(link: s.link, isPaired: s.isPaired, hasRestored: s.restoredRail != nil, status: .stopped))
        }
        XCTAssertEqual(s.transcriptLink, .disconnected)
        XCTAssertFalse(BridgeDownDisconnect.shouldDisconnect(link: .notPaired, isPaired: false, hasRestored: false, status: .stopped), "无凭据且无恢复列表：不处理")
    }

    /// 恢复期折叠呈现的最后一条，连上后即使 agent 在工作也保持折叠，直到用户展开；新的一条仍按“正在写”不折叠。
    func testRestoredFoldedRowStaysFoldedWhenLiveWorking() {
        let l = RestoredFoldLatch()
        XCTAssertFalse(l.streaming(id: "a", isLast: true, working: false, hasState: false, foldable: true, expanded: false))
        XCTAssertFalse(l.streaming(id: "a", isLast: true, working: true, hasState: true, foldable: true, expanded: false), "恢复期折叠过：实时后不展开")
        XCTAssertTrue(l.streaming(id: "b", isLast: true, working: true, hasState: true, foldable: true, expanded: false), "新一条仍是正在写")
        l.reset()
        XCTAssertTrue(l.streaming(id: "a", isLast: true, working: true, hasState: true, foldable: true, expanded: false), "切线程后清空")
    }

    /// 锁存过的行不进 holdUnfolded（否则实时后被 hold 展开）；恢复期已展开或不可折叠的行不记入。
    func testRestoredFoldLatchDoesNotHoldAndSkipsExpandedOrUnfoldable() {
        let l = RestoredFoldLatch()
        _ = l.streaming(id: "a", isLast: true, working: false, hasState: false, foldable: true, expanded: false)
        _ = l.streaming(id: "e", isLast: true, working: false, hasState: false, foldable: true, expanded: true)
        _ = l.streaming(id: "u", isLast: true, working: false, hasState: false, foldable: false, expanded: false)
        XCTAssertFalse(l.holds(id: "a", working: true), "锁存过的行不进 hold")
        XCTAssertTrue(l.holds(id: "e", working: true), "恢复期已展开的行不记入")
        XCTAssertTrue(l.holds(id: "u", working: true), "不可折叠的行不记入")
        XCTAssertFalse(l.holds(id: "x", working: false), "没在写不 hold")
    }
}
