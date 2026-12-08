import Foundation
import XCTest
import PalmhelmKit
@testable import PalmhelmMac

/// 远程整理的假传输：记录调用；拉取可被闸门挂起，用来在拉取期间投递事件（N1）。
private actor RemoteFake: ArchiveRemoteAPI {
    private(set) var imports: [[ArchiveImportRecord]] = []
    private(set) var fetches = 0
    private(set) var acts: [(String, ArchiveAction, Int)] = []
    private var snapshots: [ArchiveSnapshot]
    private var gate: CheckedContinuation<Void, Never>?
    private var gateFirstFetch = false
    var importFails = false
    var importError: Error?
    var actOutcome: ArchiveActionOutcome?
    init(_ snapshots: [ArchiveSnapshot]) { self.snapshots = snapshots }
    func setImportFails(_ v: Bool) { importFails = v }
    func setImportError(_ e: Error?) { importError = e }
    func setActOutcome(_ o: ArchiveActionOutcome) { actOutcome = o }
    func gateFirst() { gateFirstFetch = true }
    func open() { gate?.resume(); gate = nil }
    var isGated: Bool { gate != nil }

    func archive(ifNoneMatch: String?) async throws -> ArchiveFetch {
        fetches += 1
        if gateFirstFetch { gateFirstFetch = false; await withCheckedContinuation { gate = $0 } }
        let s = snapshots.count > 1 ? snapshots.removeFirst() : snapshots[0]
        return .snapshot(s, etag: "\"\(s.rev)\"")
    }
    func archiveAct(targetId: String, action: ArchiveAction, baseRev: Int) async throws -> ArchiveActionOutcome {
        acts.append((targetId, action, baseRev))
        if let o = actOutcome { return o }
        throw URLError(.notConnectedToInternet)
    }
    func archiveImport(_ records: [ArchiveImportRecord]) async throws -> ArchiveImportResult {
        if let importError { throw importError }
        if importFails { throw URLError(.timedOut) }
        imports.append(records)
        return ArchiveImportResult(merged: records.count, skipped: 0)
    }
}

// #150 S4：Mac 的远程整理接线。Bridge 带 archiveRev 才进远程模式；位置由 Kit 的 ArchivePlacement 决定。
@MainActor
final class MacArchiveRemoteTests: XCTestCase {
    static let day = 24 * 60 * 60 * 1000
    static let t0 = 1_700_000_000_000
    private var suite = ""
    override func setUp() { super.setUp(); suite = "mac-archive-remote-\(UUID().uuidString)" }
    override func tearDown() { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite); super.tearDown() }

    private func state(rev: Int?, targets: String? = nil, history: String = "[]", commands: String = "[]", approvals: String? = nil) -> BridgeState {
        let list = targets ?? #"[{"projectName":"P","id":"A","online":false},{"projectName":"Q","id":"B","online":true}]"#
        let r = rev.map { #","archiveRev":\#($0)"# } ?? ""
        let ap = approvals.map { #","approvals":\#($0)"# } ?? ""
        return try! JSONDecoder().decode(BridgeState.self, from: Data(#"{"bridge":{"id":"b1"},"occupancy":"free","targets":\#(list),"history":{"highWater":1,"items":\#(history)},"commands":\#(commands)\#(r)\#(ap)}"#.utf8))
    }

    private func session(_ fake: RemoteFake?) -> MacSession {
        let s = MacSession()
        let d = UserDefaults(suiteName: suite)!
        s.archive = ThreadArchiveStore(defaults: d)
        s.archiveDefaults = d
        s.lens = .spaces
        if let fake { s.archiveRemoteClientOverride = { fake } }
        return s
    }

    private func feed(_ s: MacSession, _ st: BridgeState) async throws {
        s.stateOverride = { st }
        try await s.pullState()
    }

    private func waitUntil(_ what: String, _ cond: @MainActor () async -> Bool) async throws {
        for _ in 0..<400 { if await cond() { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("timeout: \(what)")
    }

    private func rec(_ id: String, absent: Int? = nil, archived: ArchiveReason? = nil, deleted: Bool = false, rev: Int, title: String? = nil) -> ArchiveRemoteRecord {
        ArchiveRemoteRecord(targetId: id, absentSince: absent, archived: archived, deleted: deleted, rev: rev, title: title, lastActivity: Self.t0)
    }

    private func placed(_ s: MacSession) -> RailPlacement { s.placeRail(facts: s.railFacts(pending: s.pendingApprovals)) }

    // 迁移：每个 Bridge 只导入一次；本机记录保留；失败时留在本机模式并在下次连接重试。
    func testImportsLocalRecordsOnceAndKeepsThem() async throws {
        let fake = RemoteFake([ArchiveSnapshot(rev: 1, records: [])])
        let s = session(fake)
        s.archive.touch("b1|A", title: "P", lastActivity: Self.t0)
        _ = s.archive.transform("b1|A") { ArchiveRules.archiveManually($0, ArchiveEvidence(online: false)) }
        try await feed(s, state(rev: 1))
        try await waitUntil("ready") { s.remoteArchiveReady }
        var imports = await fake.imports
        XCTAssertEqual(imports.count, 1)
        XCTAssertEqual(imports.first?.map(\.targetId), ["A"])
        XCTAssertNotNil(s.archive.record("b1|A")?.archived, "the local record stays so an old Bridge still works")
        try await feed(s, state(rev: 1))
        try await Task.sleep(for: .milliseconds(100))
        imports = await fake.imports
        XCTAssertEqual(imports.count, 1, "imported once per bridge")
    }

    func testImportFailureStaysLocalAndRetriesNextConnection() async throws {
        let fake = RemoteFake([ArchiveSnapshot(rev: 1, records: [])])
        await fake.setImportFails(true)
        let s = session(fake)
        s.archive.touch("b1|A", title: "P", lastActivity: Self.t0)
        _ = s.archive.transform("b1|A") { ArchiveRules.archiveManually($0, ArchiveEvidence(online: false)) }
        try await feed(s, state(rev: 1))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(s.remoteArchiveMode)
        XCTAssertEqual(s.archivedThreads.map(\.id), ["A"], "local mode keeps showing the local records")
        await fake.setImportFails(false)
        try await feed(s, state(rev: 1))
        try await waitUntil("ready") { s.remoteArchiveReady }
        let n = await fake.imports.count
        XCTAssertEqual(n, 1)
    }

    func testNoArchiveRevKeepsLocalMode() async throws {
        let fake = RemoteFake([ArchiveSnapshot(rev: 1, records: [rec("A", archived: .manual, rev: 1)])])
        let s = session(fake)
        try await feed(s, state(rev: 1))
        try await waitUntil("ready") { s.remoteArchiveReady }
        try await feed(s, state(rev: nil))
        XCTAssertFalse(s.remoteArchiveMode, "Bridge rolled back to an old version: back to the local records")
        XCTAssertTrue(s.archivedThreads.isEmpty)
    }

    // 展示位置：最近关闭 / 已归档 / 删除，位置由 Kit 的 place 决定。
    func testRemoteRecordsDecidePlacement() async throws {
        let fake = RemoteFake([ArchiveSnapshot(rev: 3, records: [rec("A", absent: Self.t0, rev: 1, title: "P"), rec("X", archived: .auto, rev: 2, title: "旧的"), rec("Y", deleted: true, rev: 3)])])
        let s = session(fake)
        try await feed(s, state(rev: 3))
        try await waitUntil("ready") { s.remoteArchiveReady }
        let p = placed(s)
        XCTAssertEqual(p.closed.map(\.key), ["A"])
        XCTAssertEqual(p.main.map(\.key), ["B"])
        XCTAssertEqual(p.archived.map(\.id), ["X"])
        XCTAssertFalse(p.main.contains { $0.key == "Y" } || p.closed.contains { $0.key == "Y" })
    }

    // Q3：同一编组的离线成员合成一行；「最近关闭」排在空间视角最后、默认收起。
    func testClosedTeamMembersMergeIntoOneRow() async throws {
        let targets = #"[{"projectName":"task_8dc4d9a5cb40_design","id":"A","online":false},{"projectName":"task_8dc4d9a5cb40_execute","id":"C","online":false},{"projectName":"Q","id":"B","online":true}]"#
        let fake = RemoteFake([ArchiveSnapshot(rev: 2, records: [rec("A", absent: Self.t0, rev: 1), rec("C", absent: Self.t0, rev: 2)])])
        let s = session(fake)
        try await feed(s, state(rev: 2, targets: targets))
        try await waitUntil("ready") { s.remoteArchiveReady }
        let last = try XCTUnwrap(s.railSections.last)
        XCTAssertTrue(last.collapsedByDefault)
        XCTAssertEqual(last.rows.count, 1)
        XCTAssertEqual(Set(last.rows[0].keys), ["A", "C"])
        XCTAssertTrue(last.rows[0].title.contains("task_8dc4d9a5cb40"))
    }

    // Q4：本机草稿让离线行留在主列表并写明原因；Bridge 侧的待答审批同理。
    func testDraftAndApprovalKeepOfflineRowOnMainWithReason() async throws {
        let fake = RemoteFake([ArchiveSnapshot(rev: 1, records: [rec("A", absent: Self.t0, rev: 1)])])
        let s = session(fake)
        try await feed(s, state(rev: 1))
        try await waitUntil("ready") { s.remoteArchiveReady }
        XCTAssertEqual(placed(s).closed.map(\.key), ["A"])
        var d = MacSession.ComposerDraft(); d.text = "写到一半"
        s.setDraft(d, for: "A")
        let p = placed(s)
        XCTAssertTrue(p.main.contains { $0.key == "A" })
        XCTAssertEqual(p.reasons["A"], ArchivePlacement.Reason.draft.text)
    }

    // N2：正在打开的会话即使已进入「最近关闭」，也留在当前视图直到离开。
    func testOpenConversationStaysInViewUntilUserLeaves() async throws {
        let fake = RemoteFake([ArchiveSnapshot(rev: 1, records: [rec("A", absent: Self.t0, rev: 1)])])
        let s = session(fake)
        try await feed(s, state(rev: 1))
        try await waitUntil("ready") { s.remoteArchiveReady }
        s.selectedTarget = "A"
        XCTAssertTrue(placed(s).main.contains { $0.key == "A" })
        XCTAssertFalse(placed(s).closed.contains { $0.key == "A" })
        s.selectedTarget = "B"
        XCTAssertTrue(placed(s).closed.contains { $0.key == "A" })
    }

    // N1：拉取期间到达的 archive_changed 不能丢——拉完仍落后就再拉。
    func testEventDuringFetchTriggersAnotherFetch() async throws {
        let fake = RemoteFake([ArchiveSnapshot(rev: 5, records: []), ArchiveSnapshot(rev: 6, records: [rec("A", archived: .manual, rev: 6)])])
        await fake.gateFirst()
        let s = session(fake)
        try await feed(s, state(rev: 5))
        try await waitUntil("first fetch gated") { await fake.isGated }
        s.applyStreamEventForTest(.archiveChanged(rev: 6))
        await fake.open()
        try await waitUntil("second fetch applied") { s.archiveRemote.rev == 6 }
        let n = await fake.fetches
        XCTAssertEqual(n, 2)
        XCTAssertEqual(s.archivedThreads.map(\.id), ["A"])
    }

    func testStaleEventDoesNotRefetch() async throws {
        let fake = RemoteFake([ArchiveSnapshot(rev: 5, records: [])])
        let s = session(fake)
        try await feed(s, state(rev: 5))
        try await waitUntil("ready") { s.remoteArchiveReady }
        s.applyStreamEventForTest(.archiveChanged(rev: 5))
        try await Task.sleep(for: .milliseconds(100))
        let n = await fake.fetches
        XCTAssertEqual(n, 1)
    }

    // I8：远程到达的删除只改位置，不清本机历史与草稿。
    func testRemoteDeleteKeepsLocalDraftAndHistory() async throws {
        let history = #"[{"seq":1,"uuid":"outbox:u1","text":"旧的对话","kind":"text","target":{"id":"A","projectName":"P"},"t":1700000000000}]"#
        let fake = RemoteFake([ArchiveSnapshot(rev: 1, records: []), ArchiveSnapshot(rev: 2, records: [rec("A", deleted: true, rev: 2)])])
        let s = session(fake)
        try await feed(s, state(rev: 1, history: history))
        try await waitUntil("ready") { s.remoteArchiveReady }
        var d = MacSession.ComposerDraft(); d.text = "没发的草稿"
        s.setDraft(d, for: "A")
        s.applyStreamEventForTest(.archiveChanged(rev: 2))
        try await waitUntil("deleted applied") { s.archiveRemote.rev == 2 }
        XCTAssertFalse(s.draft("A").isEmpty, "a remote delete must not clear the local draft")
        XCTAssertTrue(s.history.contains { $0.target?.id == "A" }, "a remote delete must not clear local history")
    }

    // 动作：带这条记录自己的 baseRev；200 之后才清本机缓存；409 说明原因并采用当前记录。
    func testOwnDeleteClearsLocalCopyOnlyAfterOk() async throws {
        let history = #"[{"seq":1,"uuid":"outbox:u1","text":"旧的对话","kind":"text","target":{"id":"A","projectName":"P"},"t":1700000000000}]"#
        let fake = RemoteFake([ArchiveSnapshot(rev: 4, records: [rec("A", absent: Self.t0, rev: 4)])])
        let s = session(fake)
        try await feed(s, state(rev: 4, history: history))
        try await waitUntil("ready") { s.remoteArchiveReady }
        // 失败（网络）：不清、不改位置
        _ = await s.remoteArchiveAct(.delete, "A")
        XCTAssertTrue(s.history.contains { $0.target?.id == "A" })
        XCTAssertNotNil(s.navNotice)
        await fake.setActOutcome(.ok(rev: 5, record: rec("A", deleted: true, rev: 5)))
        _ = await s.remoteArchiveAct(.delete, "A")
        let acts = await fake.acts
        XCTAssertEqual(acts.last?.0, "A"); XCTAssertEqual(acts.last?.1, .delete); XCTAssertEqual(acts.last?.2, 4, "baseRev is the record's own rev")
        XCTAssertFalse(s.history.contains { $0.target?.id == "A" })
        XCTAssertTrue(placed(s).closed.isEmpty && !placed(s).main.contains { $0.key == "A" })
        XCTAssertEqual(s.archive.record("b1|A")?.deleted, true, "the local record becomes a tombstone too")
        // 断线后回到本机模式：已删除的会话不会重新出现在主列表或已归档窗口
        s.resetArchiveRemote()
        try await feed(s, state(rev: nil))
        XCTAssertFalse(placed(s).main.contains { $0.key == "A" })
        XCTAssertTrue(s.archivedThreads.isEmpty)
    }

    func testConflictShowsReasonAndAdoptsCurrentRecord() async throws {
        let fake = RemoteFake([ArchiveSnapshot(rev: 4, records: [rec("A", absent: Self.t0, rev: 4)])])
        await fake.setActOutcome(.conflict(current: rec("A", archived: .manual, rev: 6)))
        let s = session(fake)
        try await feed(s, state(rev: 4))
        try await waitUntil("ready") { s.remoteArchiveReady }
        s.navNotice = nil
        _ = await s.remoteArchiveAct(.restore, "A")
        XCTAssertEqual(s.navNotice.map { "\($0)" }?.isEmpty, false)
        XCTAssertEqual(s.archivedThreads.map(\.id), ["A"], "the other device's state wins and is shown")
    }

    // 降级（验收 9）：旧 Bridge 没有 archiveRev，本机模式照样把缺席的会话放进「最近关闭」，草稿保护同样写明原因。
    func testOldBridgeLocalModeStillShowsClosedAndReason() async throws {
        let s = session(nil)
        let obs = { (t: Int) in #","observation":{"t":\#(t),"complete":true,"fresh":true}"# }
        func st(_ t: Int) -> BridgeState {
            try! JSONDecoder().decode(BridgeState.self, from: Data(#"{"bridge":{"id":"b1"},"occupancy":"free","targets":[{"projectName":"P","id":"A","online":false},{"projectName":"Q","id":"B","online":true}],"history":{"highWater":1,"items":[]}\#(obs(t))}"#.utf8))
        }
        try await feed(s, st(Self.t0))
        XCTAssertFalse(s.remoteArchiveMode)
        XCTAssertEqual(placed(s).closed.map(\.key), ["A"])
        var d = MacSession.ComposerDraft(); d.text = "草稿"
        s.setDraft(d, for: "A")
        XCTAssertEqual(placed(s).reasons["A"], ArchivePlacement.Reason.draft.text)
    }

    // 已导入过的设备重启后：第一份远程快照到手之前，位置仍按本机记录判定（已归档不回主列表）；拉取一直失败也一样。
    func testArchivedStaysOffMainBeforeFirstRemoteSnapshot() async throws {
        let fake = RemoteFake([ArchiveSnapshot(rev: 1, records: [])])
        let s = session(fake)
        s.archive.touch("b1|A", title: "P", lastActivity: Self.t0)
        _ = s.archive.transform("b1|A") { ArchiveRules.archiveManually($0, ArchiveEvidence(online: false)) }
        try await feed(s, state(rev: 1)) // 导入并拉到第一份快照
        try await waitUntil("ready") { s.remoteArchiveReady }
        // 模拟重启：远程状态清空、导入标记仍在，之后拉取挂起
        s.resetArchiveRemote()
        await fake.gateFirst()
        try await feed(s, state(rev: 1))
        try await waitUntil("fetch gated") { await fake.isGated }
        XCTAssertTrue(s.remoteArchiveMode)
        XCTAssertFalse(s.remoteArchiveReady)
        XCTAssertFalse(placed(s).main.contains { $0.key == "A" }, "archived must not return to the main list before the first snapshot")
        XCTAssertEqual(placed(s).archived.map(\.id), ["A"])
        XCTAssertEqual(s.railSections.flatMap(\.keys).contains("A"), false)
        await fake.open()
    }

    // 删除确认的文案随模式变化：远程模式写明同步到所有设备，本机模式保持原文。
    func testDeleteConfirmMessageFollowsMode() async throws {
        let fake = RemoteFake([ArchiveSnapshot(rev: 1, records: [])])
        let s = session(fake)
        try await feed(s, state(rev: nil))
        let local = s.deleteConfirmMessage
        XCTAssertTrue(local.contains("Mac") && !s.remoteArchiveMode)
        try await feed(s, state(rev: 1))
        try await waitUntil("ready") { s.remoteArchiveReady }
        XCTAssertNotEqual(s.deleteConfirmMessage, local)
        XCTAssertEqual(s.deleteConfirmMessage, String(localized: "从所有设备的列表中移除，聊天记录不受影响"))
        XCTAssertFalse(s.deleteConfirmMessage.contains("这台 Mac"))
    }

    // 只读设备（导入 403）：跳过导入、不打标记，仍拉取快照并只读显示；升级到控制权限后下次连接补导入。
    func testReadOnlyDeviceSkipsImportButShowsRemoteState() async throws {
        let fake = RemoteFake([ArchiveSnapshot(rev: 2, records: [rec("X", archived: .manual, rev: 2)])])
        await fake.setImportError(BridgeError.http(status: 403))
        let s = session(fake)
        s.archive.touch("b1|A", title: "P", lastActivity: Self.t0)
        _ = s.archive.transform("b1|A") { ArchiveRules.archiveManually($0, ArchiveEvidence(online: false)) }
        try await feed(s, state(rev: 2))
        try await waitUntil("ready") { s.remoteArchiveReady }
        XCTAssertEqual(s.archivedThreads.map(\.id), ["X"], "the remote state is shown read-only")
        XCTAssertNil((UserDefaults(suiteName: suite)!.dictionary(forKey: "palmhelm.archiveImported.v1") as? [String: Bool])?["b1"], "no imported mark")
        // 升级到控制权限后的下一次连接：补导入并打标记
        s.resetArchiveRemote()
        await fake.setImportError(nil)
        try await feed(s, state(rev: 2))
        try await waitUntil("ready again") { s.remoteArchiveReady }
        let imports = await fake.imports
        XCTAssertEqual(imports.count, 1)
        XCTAssertEqual(imports.first?.map(\.targetId), ["A"])
        XCTAssertEqual((UserDefaults(suiteName: suite)!.dictionary(forKey: "palmhelm.archiveImported.v1") as? [String: Bool])?["b1"], true)
    }
}
