import XCTest
import PalmhelmKit
@testable import PalmhelmMac

// M6 §3.1/§3.3：路径选择、单飞与票据比对。
@MainActor
final class IssueClaimActionsTests: XCTestCase {
    private func ticket(generation: String = "7", kind: IssueClaimKind = .check, route: IssueClaimRoute = .device, epoch: Int = 1,
                        sourceGeneration: String? = "g1", canControl: Bool = true,
                        paused: Bool = false, canManage: Bool = false, viewerKey: String? = "v1",
                        sourcesRevision: Int = 1, applied: Int? = 1, controlRevocations: Int = 0, endpoint: String = "ep1") -> IssueClaimTicket {
        IssueClaimTicket(kind: kind, claimId: "0123456789abcdef0123456789abcdef", generation: generation, sourceId: "s1", number: 17,
                         sourceGeneration: sourceGeneration, route: route, epoch: epoch, bridgeId: "bridge-a", deviceId: "dev-1",
                         canManage: canManage, canControl: canControl, paused: paused, viewerKey: viewerKey,
                         sourcesRevision: sourcesRevision, appliedSourcesRevision: applied,
                         controlRevocations: controlRevocations, endpoint: endpoint)
    }

    func testRouteChoosesOneVerifiedPathAndNeverBoth() {
        XCTAssertEqual(IssueClaimRouteRule.choose(localHookVerified: true, remoteControl: true, paused: false), .localHook, "本机已验证优先，且只选一条")
        XCTAssertEqual(IssueClaimRouteRule.choose(localHookVerified: false, remoteControl: true, paused: false), .device)
        XCTAssertNil(IssueClaimRouteRule.choose(localHookVerified: false, remoteControl: true, paused: true), "暂停的设备不能写")
        XCTAssertNil(IssueClaimRouteRule.choose(localHookVerified: false, remoteControl: false, paused: false), "只读不能写，也不回落")
    }

    func testSingleFlightRejectsSecondActionUntilEnded() {
        let flight = IssueClaimFlight()
        let t = ticket()
        XCTAssertTrue(flight.begin(t, current: t))
        XCTAssertFalse(flight.begin(t, current: t), "在途时第二个动作零请求")
        flight.end(t)
        XCTAssertNil(flight.inFlight)
        XCTAssertTrue(flight.begin(t, current: t))
    }

    func testStaleTicketIsRejectedWhenStateChanged() {
        let flight = IssueClaimFlight()
        let old = ticket(generation: "7")
        let now = ticket(generation: "8")
        XCTAssertFalse(flight.begin(old, current: now), "同 ID 换代次：旧票据不发请求")
        XCTAssertFalse(flight.begin(ticket(epoch: 1), current: ticket(epoch: 2)), "换连接：旧票据不发请求")
        XCTAssertFalse(flight.begin(ticket(route: .localHook), current: ticket(route: .device)), "路径不同：不发请求")
    }

    func testLateEndOfOldTicketDoesNotClearNewFlight() {
        let flight = IssueClaimFlight()
        let first = ticket()
        XCTAssertTrue(flight.begin(first, current: first))
        flight.end(first)
        let second = ticket(generation: "8")
        XCTAssertTrue(flight.begin(second, current: second))
        flight.end(first)   // 迟到的旧结束不得清掉新动作
        XCTAssertEqual(flight.inFlight, second)
    }

    // D1：确认框开着时的三种零请求：来源代次变化、降权（不可控）、撤源（来源代次消失）。
    func testFrozenTicketIsRejectedWhenSourceGenerationPermissionOrSourceChanged() {
        let flight = IssueClaimFlight()
        let frozen = ticket(kind: .release, sourceGeneration: "g1")
        XCTAssertFalse(flight.begin(frozen, current: ticket(kind: .release, sourceGeneration: "g2")), "来源代次变化：零请求")
        XCTAssertFalse(flight.begin(frozen, current: ticket(kind: .release, sourceGeneration: "g1", canControl: false)), "降权：零请求")
        XCTAssertFalse(flight.begin(frozen, current: ticket(kind: .release, sourceGeneration: nil)), "撤源：零请求")
        XCTAssertFalse(flight.begin(frozen, current: ticket(kind: .check, sourceGeneration: "g1")), "动作种类不同：零请求")
        XCTAssertFalse(flight.begin(frozen, current: ticket(kind: .release, sourceGeneration: "g1", viewerKey: "v2")), "账号切换（viewerKey 变）：零请求")
        XCTAssertFalse(flight.begin(frozen, current: ticket(kind: .release, sourceGeneration: "g1", viewerKey: nil)), "账号证据不可核验：零请求")
        XCTAssertTrue(flight.begin(frozen, current: frozen), "完全一致才放行")
    }

    // M6 终审 1：执行入口复核（IssueClaimExecution.run），POST 之前零调用。
    private final class ClaimCalls: @unchecked Sendable {
        var clientTaken = 0
        var posts = 0
    }

    private final class CountingHook: HookAdmin, @unchecked Sendable {
        let calls: ClaimCalls
        init(_ calls: ClaimCalls) { self.calls = calls }
        func issuePairCode() async throws -> HookClient.PairCode { throw HookClient.HookError.http(404) }
        func setPermission(deviceId: String, _ permission: DevicePermission) async throws { throw HookClient.HookError.http(404) }
        func devices(all: Bool) async throws -> [HookClient.Device] { throw HookClient.HookError.http(404) }
        func remove(deviceId: String) async throws { throw HookClient.HookError.http(404) }
        func checkIssueClaim(claimId: String, generation: String) async throws -> IssueTaskClaimResult {
            calls.posts += 1
            return try JSONDecoder().decode(IssueTaskClaimResult.self, from: Data(#"{"released":false,"cancelledCount":0,"mayStillRun":false,"status":"holding"}"#.utf8))
        }
        func releaseIssueClaim(claimId: String, generation: String) async throws -> IssueTaskClaimResult {
            calls.posts += 1
            return try JSONDecoder().decode(IssueTaskClaimResult.self, from: Data(#"{"released":true,"cancelledCount":0,"mayStillRun":false}"#.utf8))
        }
    }

    private func claim() throws -> IssueTaskClaim {
        try JSONDecoder().decode(IssueTaskClaim.self, from: Data(#"{"claimId":"0123456789abcdef0123456789abcdef","generation":"7","status":"holding"}"#.utf8))
    }

    func testSourceRevokedAfterConfirmOpenedMakesNoCall() async throws {
        let flight = IssueClaimFlight()
        let calls = ClaimCalls()
        let frozen = ticket(kind: .release)
        let result = await IssueClaimExecution.run(.release, frozen: frozen, flight: flight, live: { nil },
                                                   hook: { calls.clientTaken += 1; return CountingHook(calls) }, transport: { calls.clientTaken += 1; return nil })
        XCTAssertNil(result)
        XCTAssertEqual(calls.clientTaken, 0)
        XCTAssertEqual(calls.posts, 0)
    }

    func testViewerKeyChangedMakesNoCall() async throws {
        let flight = IssueClaimFlight()
        let calls = ClaimCalls()
        let frozen = ticket(kind: .release, viewerKey: "v1")
        let current = ticket(kind: .release, viewerKey: "v2")
        let result = await IssueClaimExecution.run(.release, frozen: frozen, flight: flight, live: { (current, try! self.claim()) },
                                                   hook: { calls.clientTaken += 1; return CountingHook(calls) }, transport: { calls.clientTaken += 1; return nil })
        XCTAssertNil(result)
        XCTAssertNil(flight.inFlight)
        XCTAssertEqual(calls.clientTaken, 0)
        XCTAssertEqual(calls.posts, 0)
    }

    func testControlRoundTripMakesNoCall() async throws {
        let flight = IssueClaimFlight()
        let calls = ClaimCalls()
        let frozen = ticket(kind: .release, controlRevocations: 0)
        let current = ticket(kind: .release, controlRevocations: 1)
        let result = await IssueClaimExecution.run(.release, frozen: frozen, flight: flight, live: { (current, try! self.claim()) },
                                                   hook: { calls.clientTaken += 1; return CountingHook(calls) }, transport: { calls.clientTaken += 1; return nil })
        XCTAssertNil(result)
        XCTAssertEqual(calls.clientTaken, 0)
        XCTAssertEqual(calls.posts, 0)
    }

    func testEpochChangedBeforeTaskMakesNoCall() async throws {
        let flight = IssueClaimFlight()
        let calls = ClaimCalls()
        let frozen = ticket(kind: .release, epoch: 1)
        let current = ticket(kind: .release, epoch: 2)
        let result = await IssueClaimExecution.run(.release, frozen: frozen, flight: flight, live: { (current, try! self.claim()) },
                                                   hook: { calls.clientTaken += 1; return CountingHook(calls) }, transport: { calls.clientTaken += 1; return nil })
        XCTAssertNil(result)
        XCTAssertEqual(calls.clientTaken, 0)
        XCTAssertEqual(calls.posts, 0)
    }

    func testCheckPassesThenGetsOnlySelectedRouteClient() async throws {
        let flight = IssueClaimFlight()
        let calls = ClaimCalls()
        let current = ticket(route: .localHook)
        let result = await IssueClaimExecution.run(.check, frozen: current, flight: flight, live: { (current, try! self.claim()) },
                                                   hook: { calls.clientTaken += 1; return CountingHook(calls) }, transport: { calls.clientTaken += 1000; return nil })
        XCTAssertNotNil(result)
        XCTAssertEqual(calls.posts, 1)
        XCTAssertEqual(calls.clientTaken, 1, "只取所选路径的客户端（本机 Hook），不取设备传输")
        XCTAssertNil(flight.inFlight)
    }

    func testRouteClientUnavailableAfterCheckMakesNoCall() async throws {
        let flight = IssueClaimFlight()
        let calls = ClaimCalls()
        let current = ticket(route: .localHook)
        var transportTaken = 0
        let result = await IssueClaimExecution.run(.check, frozen: current, flight: flight, live: { (current, try! self.claim()) },
                                                   hook: { nil }, transport: { transportTaken += 1; return nil })
        XCTAssertNil(result)
        XCTAssertEqual(transportTaken, 0, "不回落到设备路径")
        XCTAssertEqual(calls.posts, 0)
        XCTAssertNil(flight.inFlight)
    }

    // A1-203 2：核对在点击时冻结；点击后权限往返（代次推进）：Task 内复核失败，零 POST、零取客户端。
    func testCheckRoundTripAfterClickMakesNoPost() async throws {
        let flight = IssueClaimFlight()
        let calls = ClaimCalls()
        let frozen = ticket(kind: .check, controlRevocations: 0)
        let current = ticket(kind: .check, controlRevocations: 1)
        let result = await IssueClaimExecution.run(.check, frozen: frozen, flight: flight, live: { (current, try! self.claim()) },
                                                   hook: { calls.clientTaken += 1; return CountingHook(calls) }, transport: { calls.clientTaken += 1; return nil })
        XCTAssertNil(result)
        XCTAssertEqual(calls.clientTaken, 0)
        XCTAssertEqual(calls.posts, 0)
        XCTAssertNil(flight.inFlight)
    }
}
