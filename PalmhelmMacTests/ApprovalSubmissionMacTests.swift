import XCTest
import PalmhelmKit
@testable import PalmhelmMac

// #253 M1：会话层接线（与 iPhone 同一套规则）。四种提交在传输失败后保留为「送达待确认」，重连后核对，用户点重试才重投。
// 传输与核对都走 MacSession 的测试接缝（pendingCallOverride / reconcileDetailOverride），不起假 Bridge。

private final class Script: @unchecked Sendable {
    private let lock = NSLock()
    private var _ops: [String] = []
    private var _details = 0
    private var _post: @Sendable () throws -> DecisionResponse = { throw URLError(.networkConnectionLost) }
    private var _detail: @Sendable () throws -> ApprovalDetail = { throw URLError(.notConnectedToInternet) }
    var ops: [String] { lock.withLock { _ops } }
    var detailCalls: Int { lock.withLock { _details } }
    func onPost(_ f: @escaping @Sendable () throws -> DecisionResponse) { lock.withLock { _post = f } }
    func onDetail(_ f: @escaping @Sendable () throws -> ApprovalDetail) { lock.withLock { _detail = f } }
    func recordPost(_ op: String) throws -> DecisionResponse { let f = lock.withLock { () -> @Sendable () throws -> DecisionResponse in _ops.append(op); return _post }; return try f() }
    func recordDetail() throws -> ApprovalDetail { let f = lock.withLock { () -> @Sendable () throws -> ApprovalDetail in _details += 1; return _detail }; return try f() }
}

private final class Fire: @unchecked Sendable { var n = 0 }

@MainActor
final class ApprovalSubmissionMacTests: XCTestCase {
    private nonisolated static let base = 1_900_000_000_000
    private nonisolated static let me = "dev1"

    private nonisolated static func view(_ id: String, status: String = "pending", decidedBy: String? = nil, kind: String? = nil) -> ApprovalView {
        var v = ApprovalView(id: id, status: status, targetLabel: "T", attribution: "exact", toolName: "Bash", summary: "x", createdT: base, expiresT: base + 600_000, decidedBy: decidedBy)
        v.kind = kind
        return v
    }
    private nonisolated static func detail(_ v: ApprovalView) -> ApprovalDetail {
        let data = try! JSONEncoder().encode(v)
        return try! JSONDecoder().decode(ApprovalDetail.self, from: Data(("{\"view\":" + String(decoding: data, as: UTF8.self) + "}").utf8))
    }
    private nonisolated static func state(_ approvals: [ApprovalView]) throws -> BridgeState {
        let list = String(decoding: try JSONEncoder().encode(approvals), as: UTF8.self)
        return try JSONDecoder().decode(BridgeState.self, from: Data(#"{"occupancy":"free","targets":[],"approvals":\#(list),"history":{"highWater":0,"items":[]}}"#.utf8))
    }
    private nonisolated static func ok(_ status: String) -> DecisionResponse { try! JSONDecoder().decode(DecisionResponse.self, from: Data("{\"status\":\"\(status)\"}".utf8)) }

    private func fixture() -> (s: MacSession, script: Script) {
        let s = MacSession()
        s.streamDisabled = true
        s.dateProvider = { Date(timeIntervalSince1970: Double(Self.base) / 1000) }
        s.setCredentialsForTest(endpoint: BridgeEndpoint(host: "127.0.0.1", port: 1), token: "\(Self.me).secret")
        s.link = .connected
        s.approvals["a1"] = Self.view("a1")
        s.approvalsListOverride = { nil } // 失败后的列表重拉也失败：与断网一致
        let script = Script()
        s.pendingCallOverride = { [script] op in try script.recordPost(op) }
        s.reconcileDetailOverride = { [script] _ in try script.recordDetail() }
        return (s, script)
    }
    private func key(_ s: MacSession) -> SubmissionKey { SubmissionKey(scope: s.connectionId, deviceId: Self.me, approvalId: "a1") }
    private func phase(_ s: MacSession) -> SubmissionPhase? { s.submissions.record(key(s))?.phase }

    private enum Kind: CaseIterable { case allow, deny, answer, revise, release
        var finalStatus: String { switch self { case .allow, .answer: "allowed"; case .deny, .revise: "denied"; case .release: "withdrawn" } }
        var op: String { switch self { case .allow, .deny: "decide"; case .answer: "answer"; case .revise: "revise"; case .release: "release" } }
    }
    private func submit(_ s: MacSession, _ kind: Kind) async {
        let a = s.approvals["a1"]!
        switch kind {
        case .allow: await s.decide(a, .allowOnce)
        case .deny: await s.decide(a, .deny, message: "换个做法")
        case .answer: await s.answer(a, [.text(question: 0, text: "好")])
        case .revise: await s.revise(a, message: "第二步写具体点")
        case .release: await s.release(a)
        }
    }

    // MARK: 四种提交：传输失败 → 送达待确认 → 重连核对 → 本机生效

    func testTransportFailureThenReconnectReconcilesToMine() async {
        for kind in Kind.allCases {
            let (s, script) = fixture()
            await submit(s, kind)
            XCTAssertEqual(phase(s), .unconfirmed, "\(kind)：传输失败是送达待确认，不是失败")
            XCTAssertNil(s.decideError["a1"], "\(kind)：卡片显示状态机的文案，不再另写“提交失败”")
            XCTAssertEqual(s.pendingApprovals.count, 1, "held 不并入 pendingApprovals（刘海、计数、门禁口径不变）")
            XCTAssertTrue(s.hasOpenSubmission("a1"), "刘海按钮据此禁用")

            script.onDetail { Self.detail(Self.view("a1", status: kind.finalStatus, decidedBy: Self.me)) }
            await s.reconcileSubmissions()
            guard case .settled(.mine(let status, let response)) = phase(s) else { XCTFail("\(kind)：\(String(describing: phase(s)))"); continue }
            XCTAssertEqual(status.rawValue, kind.finalStatus)
            XCTAssertNil(response, "核对路径没有原因投影")
            XCTAssertEqual(script.ops, [kind.op], "\(kind)：核对不重发")
        }
    }

    /// 接线：链路没断（不会再拉 state），流里推来该审批已结算的帧，就自动核对并结算；仍是 pending 的帧不发请求（自测 W2-035 §2）。
    func testApprovalFrameThatIsNoLongerPendingReconcilesUnconfirmedSubmission() async {
        let (s, script) = fixture()
        await submit(s, .allow)
        XCTAssertEqual(phase(s), .unconfirmed)

        let calls = script.detailCalls
        s.applyApprovalFrame(Self.view("a1"))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(phase(s), .unconfirmed, "仍是 pending 的帧不触发核对")
        XCTAssertEqual(script.detailCalls, calls)

        script.onDetail { Self.detail(Self.view("a1", status: "allowed", decidedBy: Self.me)) }
        s.applyApprovalFrame(Self.view("a1", status: "allowed", decidedBy: Self.me))
        for _ in 0..<100 where phase(s) == .unconfirmed || phase(s) == .reconciling { try? await Task.sleep(for: .milliseconds(20)) }
        guard case .settled(.mine) = phase(s) else { XCTFail("应自动结算为本机生效：\(String(describing: phase(s)))"); return }
        XCTAssertEqual(script.ops, ["decide"], "核对不重发")
    }

    func testRetryAfterAlreadyEffectiveNeverResends() async {
        let (s, script) = fixture()
        await submit(s, .allow)
        s.approvals["a1"] = nil // 目标端已处理，列表重拉后这条已不在 approvals：重试仍要能核对
        script.onDetail { Self.detail(Self.view("a1", status: "allowed", decidedBy: Self.me)) }
        await s.retrySubmission(Self.view("a1"))
        XCTAssertEqual(script.ops.count, 1, "重试先核对，发现已生效，目标端仍只有一次决定")
        guard case .settled(.mine) = phase(s) else { return XCTFail("\(String(describing: phase(s)))") }
    }

    func testRetryWhenNotReceivedResubmitsExactlyOnce() async {
        let (s, script) = fixture()
        await submit(s, .deny)
        script.onDetail { Self.detail(Self.view("a1")) } // 仍 pending：没送达
        await s.reconcileSubmissions()
        XCTAssertEqual(phase(s), .retryable)
        XCTAssertEqual(script.ops.count, 1, "没有自动重发")
        script.onPost { Self.ok("denied") }
        await s.retrySubmission(Self.view("a1"))
        XCTAssertEqual(script.ops, ["decide", "decide"], "用户点重试后重投同一个选择")
        guard case .settled(.mine(_, let r)) = phase(s), r != nil else { return XCTFail("\(String(describing: phase(s)))") }
    }

    // MARK: C1：重投之后必须回报一个 POST 结果，记录不停在 submitting

    func testEveryResubmitExitReportsAPostResult() async {
        let cases: [(String, @Sendable () throws -> DecisionResponse, (SubmissionPhase?) -> Bool)] = [
            ("断线", { throw URLError(.networkConnectionLost) }, { $0 == .unconfirmed }),
            ("500", { throw BridgeError.http(status: 500) }, { $0 == .unconfirmed }),
            ("400", { throw BridgeError.http(status: 400) }, { $0 == nil }),
            ("403 read_only", { throw BridgeError.http(status: 403) }, { $0 == nil }),
            ("401", { throw BridgeError.http(status: 401) }, { $0 == .settled(.refused(.auth)) }),
        ]
        for (name, post, expect) in cases {
            let (s, script) = fixture()
            await submit(s, .allow)
            script.onDetail { Self.detail(Self.view("a1")) }
            script.onPost(post)
            await s.retrySubmission(Self.view("a1"))
            XCTAssertTrue(expect(phase(s)), "\(name)：\(String(describing: phase(s)))")
            XCTAssertNotEqual(phase(s), .submitting, "\(name)：不得停在 submitting")
        }
    }

    func testResubmitWithoutQuestionsReportsDefinitive() async {
        let (s, script) = fixture()
        await submit(s, .answer)
        script.onDetail { Self.detail(Self.view("a1")) } // 没有题目正文：无法复核
        await s.retrySubmission(Self.view("a1"))
        XCTAssertNil(phase(s), "作答重投前复核不过：没发请求，也不停在 submitting")
        XCTAssertEqual(script.ops.count, 1)
    }

    func testConflictOnResubmitReconcilesAgain() async {
        let (s, script) = fixture()
        await submit(s, .allow)
        script.onDetail { Self.detail(Self.view("a1")) }
        script.onPost { throw BridgeError.http(status: 409) }
        await s.retrySubmission(Self.view("a1"))
        XCTAssertEqual(phase(s), .settled(.refused(.conflict)), "409 后仍 pending：被拒收，不给无限重试")
    }

    // MARK: HTTP 映射（v3.1 R1）

    func testFirstPostStatusMapping() async {
        func run(_ error: Error, detailView: ApprovalView? = nil) async -> SubmissionPhase? {
            let (s, script) = fixture()
            script.onPost { throw error }
            if let detailView { script.onDetail { Self.detail(detailView) } }
            await s.decide(s.approvals["a1"]!, .allowOnce)
            return phase(s)
        }
        let r401 = await run(BridgeError.http(status: 401)), r403 = await run(BridgeError.http(status: 403)), r404 = await run(BridgeError.http(status: 404)), r503 = await run(BridgeError.http(status: 503)), r413 = await run(BridgeError.http(status: 413))
        XCTAssertEqual(r401, .settled(.refused(.auth)))
        XCTAssertNil(r403, "403 read_only：确定性失败，走原失败文案")
        XCTAssertNil(r404)
        XCTAssertNil(r413, "413：请求体过大，确定性失败，不是送达待确认")
        XCTAssertEqual(r503, .unconfirmed)
        let c1 = await run(BridgeError.http(status: 409), detailView: Self.view("a1"))
        XCTAssertEqual(c1, .settled(.refused(.conflict)))
        let c2 = await run(BridgeError.http(status: 409), detailView: Self.view("a1", status: "allowed", decidedBy: "other"))
        XCTAssertEqual(c2, .settled(.elsewhere))
        let c3 = await run(BridgeError.http(status: 409), detailView: Self.view("a1", status: "allowed", decidedBy: Self.me))
        XCTAssertEqual(c3, .settled(.mine(status: .allowed, response: nil)))
        let c4 = await run(BridgeError.http(status: 409))
        XCTAssertEqual(c4, .unconfirmed, "409 后核对也失败：等重连")
    }

    func testPost401ShowsOnlyTheDeviceLostText() async {
        let (s, script) = fixture()
        script.onPost { throw BridgeError.http(status: 401) }
        await s.decide(s.approvals["a1"]!, .allowOnce)
        XCTAssertEqual(phase(s), .settled(.refused(.auth)))
        XCTAssertNil(s.decideError["a1"], "卡片只显示设备失效，不再写“提交失败”")
    }

    func testReconcileStatusMapping() async {
        func run(_ f: @escaping @Sendable () throws -> ApprovalDetail) async -> SubmissionPhase? {
            let (s, script) = fixture()
            await s.decide(s.approvals["a1"]!, .allowOnce)
            script.onDetail(f)
            await s.reconcileSubmissions()
            return phase(s)
        }
        let a = await run({ throw BridgeError.http(status: 401) }), b = await run({ throw BridgeError.http(status: 403) }), c = await run({ throw BridgeError.http(status: 404) }), d = await run({ throw URLError(.timedOut) })
        XCTAssertEqual(a, .settled(.refused(.auth)))
        XCTAssertEqual(b, .settled(.refused(.auth)))
        XCTAssertEqual(c, .settled(.unverifiable))
        XCTAssertEqual(d, .unconfirmed, "detail 传输失败：保持送达待确认")
        let e = await run({ Self.detail(Self.view("a1", status: "allowed", decidedBy: "other")) }), f = await run({ Self.detail(Self.view("a1", status: "expired")) }), g = await run({ Self.detail(Self.view("a1", status: "withdrawn")) })
        XCTAssertEqual(e, .settled(.elsewhere))
        XCTAssertEqual(f, .settled(.expired))
        XCTAssertEqual(g, .settled(.withdrawnByAgent))
    }

    // MARK: authLost（refreshAuthFailed 分支）

    func testRefreshAuthFailureSettlesOpenRecords() async {
        let (s, _) = fixture()
        await s.decide(s.approvals["a1"]!, .allowOnce)
        XCTAssertEqual(phase(s), .unconfirmed)
        s.stateOverride = { throw BridgeError.http(status: 401) }
        await s.refresh()
        XCTAssertEqual(phase(s), .settled(.refused(.auth)), "令牌失效：不再等重连，卡片显示设备失效")
    }

    // MARK: C2：拿到 state 之后自动核对“已不在 pending 里”的 retryable

    func testRetryableRecordsAreReconciledOnlyWhenNoLongerPending() async {
        let (s, script) = fixture()
        await s.decide(s.approvals["a1"]!, .allowOnce)
        script.onDetail { Self.detail(Self.view("a1")) }
        await s.reconcileSubmissions()
        XCTAssertEqual(phase(s), .retryable)

        let calls = script.detailCalls
        await s.reconcileSubmissions() // 仍在 pending：不动，由用户点重试
        XCTAssertEqual(phase(s), .retryable)
        XCTAssertEqual(script.detailCalls, calls)

        s.approvals["a1"] = nil // 别处已处理，state 不再列出
        script.onDetail { Self.detail(Self.view("a1", status: "denied", decidedBy: "other")) }
        await s.reconcileSubmissions()
        XCTAssertEqual(phase(s), .settled(.elsewhere), "不让“可重试”一直挂着")
    }

    /// 接线：拉到 state 之后自动核对（不直接调 reconcileSubmissions）。仍在 pending 列表里的 retryable 不发请求；已不在列表里的自动结算。
    func testStatePullAutoReconcilesRetryableOnlyWhenNoLongerListed() async throws {
        let (s, script) = fixture()
        await s.decide(s.approvals["a1"]!, .allowOnce)
        script.onDetail { Self.detail(Self.view("a1")) }
        await s.reconcileSubmissions()
        XCTAssertEqual(phase(s), .retryable)

        let calls = script.detailCalls
        s.stateOverride = { try Self.state([Self.view("a1")]) }
        await s.refresh()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(phase(s), .retryable, "state 仍列出它：不发请求")
        XCTAssertEqual(script.detailCalls, calls)

        script.onDetail { Self.detail(Self.view("a1", status: "denied", decidedBy: "other")) }
        s.stateOverride = { try Self.state([]) }
        await s.refresh()
        for _ in 0..<50 where phase(s) == .retryable || phase(s) == .reconciling { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(phase(s), .settled(.elsewhere), "state 不再列出：拉到 state 后自动核对并结算")
    }

    /// 本机连接收到 POST 401：只结算这一条记录，不当作远程鉴权失效（连接与令牌不动）。
    func testPost401DoesNotTearDownTheCurrentConnection() async {
        let (s, script) = fixture()
        script.onPost { throw BridgeError.http(status: 401) }
        await s.decide(s.approvals["a1"]!, .allowOnce)
        XCTAssertEqual(phase(s), .settled(.refused(.auth)))
        XCTAssertEqual(s.link, .connected, "不影响当前连接")
        XCTAssertFalse(s.refreshAuthFailed)
        XCTAssertNotNil(s.approvals["a1"], "没有走 forget：审批仍在")
    }

    // MARK: held 的口径

    func testHeldMergesIntoInboxAndDetailButNeverIntoPendingApprovals() async {
        let (s, _) = fixture()
        let a = s.approvals["a1"]!
        s.selectedRequest = "a1"
        await s.settle()
        let before = s.pendingApprovals
        let fired = Fire()
        withObservationTracking { _ = s.pendingApprovals } onChange: { fired.n += 1 }
        await s.decide(a, .allowOnce)
        XCTAssertEqual(fired.n, 0, "提交状态变化不使 pendingApprovals 的消费者（刘海、计数、门禁）失效")
        XCTAssertEqual(s.pendingApprovals, before)

        let merged = s.withHeld(s.pendingApprovals)
        XCTAssertEqual(merged.count, 1, "同一 id 同时在 held 和 pending：只显示 held 那张")
        XCTAssertEqual(s.activeRequest?.id, "a1", "请求详情页按 id 解析 held")
        s.approvals["a1"] = nil // 目标端已处理：pending 里没有了，详情页与收件箱仍显示 held
        XCTAssertEqual(s.activeRequest?.id, "a1")
        XCTAssertEqual(s.withHeld(s.pendingApprovals).map(\.id), ["a1"])
        XCTAssertEqual(s.submissionRecord("a1")?.phase, .unconfirmed)
    }

    // MARK: #270 M1 普通审批交回终端

    func testReleaseOnAnOrdinaryApprovalPostsReleaseAndEntersDeliveryPending() async {
        let (s, script) = fixture()
        let a = s.approvals["a1"]!
        XCTAssertEqual(a.pendingKind, .approval)
        _ = await s.release(a) // 默认脚本：传输中断
        XCTAssertEqual(script.ops, ["release"])
        XCTAssertEqual(phase(s), .unconfirmed)
        XCTAssertTrue(s.submissionRecord("a1")!.display.text.hasPrefix("送达待确认"))
    }

    func testOldBridgeRejectingReleaseWithA400ShowsTheUpgradeTextAndKeepsTheCard() async {
        let (s, script) = fixture()
        script.onPost { throw BridgeError.http(status: 400) }
        let a = s.approvals["a1"]!
        let acknowledged = await s.release(a)
        XCTAssertFalse(acknowledged)
        XCTAssertEqual(s.decideError["a1"]?.text, "这台电脑上的 Bridge 还不支持交回终端，请更新 Mac 上的 Palmhelm")
        XCTAssertNil(s.submissionRecord("a1"), "400 是确定性失败：不进送达待确认")
        XCTAssertEqual(s.pendingApprovals.map(\.id), ["a1"], "卡片保留")
        await s.decide(a, .allowOnce)
        XCTAssertNotEqual(s.decideError["a1"]?.text, "这台电脑上的 Bridge 还不支持交回终端，请更新 Mac 上的 Palmhelm", "同一个 400 对允许沿用原文案")
    }

    func testReleaseOnQuestionOrPlanCardWith400DoesNotShowTheUpgradeText() async {
        for kind in ["question", "plan"] {
            let (s, script) = fixture()
            s.approvals["a1"] = Self.view("a1", kind: kind)
            script.onPost { throw BridgeError.http(status: 400) }
            let a = s.approvals["a1"]!
            XCTAssertNotEqual(a.pendingKind, .approval)
            _ = await s.release(a)
            XCTAssertNotEqual(s.decideError["a1"]?.text, "这台电脑上的 Bridge 还不支持交回终端，请更新 Mac 上的 Palmhelm", kind)
        }
    }

    func testSecondSubmissionWhileOpenSendsNothing() async {
        let (s, script) = fixture()
        let a = s.approvals["a1"]!
        await s.decide(a, .allowOnce)
        await s.decide(a, .deny, message: "x")
        let released = await s.release(a)
        XCTAssertFalse(released)
        XCTAssertEqual(script.ops.count, 1, "单飞：不发第二次请求")
    }

    // MARK: 代次变化：在途提交记为 transport，迟到的 200 仍然结算

    func testStopStreamAbandonsInFlightButKeepsRecord() async {
        let (s, script) = fixture()
        let gate = Gate()
        s.pendingCallOverride = { [script] op in _ = try script.recordPost(op); await gate.wait(); return Self.ok("allowed") }
        script.onPost { Self.ok("allowed") }
        let a = s.approvals["a1"]!
        let task = Task { await s.decide(a, .allowOnce) }
        for _ in 0..<50 where phase(s) != .submitting { await Task.yield() }
        XCTAssertEqual(phase(s), .submitting)
        s.stopStream()
        XCTAssertEqual(phase(s), .unconfirmed, "代次变化：在途提交记为传输未确认，记录不清除")
        await gate.open()
        await task.value
        guard case .settled(.mine) = phase(s) else { return XCTFail("迟到的 200 仍应结算：\(String(describing: phase(s)))") }
    }
}

private actor Gate {
    private var opened = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async { if opened { return }; await withCheckedContinuation { waiter = $0 } }
    func open() { opened = true; waiter?.resume(); waiter = nil }
}

extension MacSession { fileprivate func settle() async { for _ in 0..<8 { await Task.yield() } } }
