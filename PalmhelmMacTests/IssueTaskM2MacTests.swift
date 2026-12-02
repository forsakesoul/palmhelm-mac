import XCTest
import PalmhelmKit
@testable import PalmhelmMac

// #160 M2（Mac）：候选对账、提交单飞、候选查询竞态、精确回跳匹配、回执一次落账（m2-guide §6）。
// 不触网：只测纯决策与会话的代次守卫。


@MainActor
final class IssueTaskM2MacTests: XCTestCase {


    // §4 单飞：同步占用后第二次不得发起；释放后才能再占用。
    func testSubmitGateAllowsOneInFlightRequest() {
        let gate = IssueTaskSubmitGate()
        XCTAssertTrue(gate.reserve())
        XCTAssertFalse(gate.reserve(), "在途时第二次确认不发请求")
        XCTAssertTrue(gate.busy)
        gate.release()
        XCTAssertFalse(gate.busy)
        XCTAssertTrue(gate.reserve())
    }



    // §5 会话守卫：旧连接的受理不产生回跳意图；未连接时打开线程不成立，也不留下意图。
    func testRevealRequiresCurrentEpochAndConnectedThread() {
        let s = MacSession()
        s.openIssueTask(IssueTaskSheet.AcceptedReceipt(epoch: s.connectionEpoch - 1, targetId: "t1", eventKey: "api:d:u"))
        XCTAssertNil(s.issueTaskReveal, "旧连接的回跳被丢弃")
        s.openIssueTask(IssueTaskSheet.AcceptedReceipt(epoch: s.connectionEpoch, targetId: "t1", eventKey: "api:d:u"))
        XCTAssertNil(s.issueTaskReveal, "未连接时不打开线程，也不留下回跳意图")
    }

    // §4 回执一次落账：同一受理重复落账只一条；同 eventKey 的另一目标冲突不写入。
    func testRepeatedAcceptRecordsOnce() {
        let s = MacSession()
        let id = "00000000-0000-4000-8000-00000000000b"
        XCTAssertTrue(s.recordIssueAccepted(clientMsgId: id, summary: "[任务] x", targetId: "t1", eventKey: "api:d:u", epoch: s.connectionEpoch))
        XCTAssertTrue(s.recordIssueAccepted(clientMsgId: id, summary: "[任务] x", targetId: "t1", eventKey: "api:d:u", epoch: s.connectionEpoch))
        XCTAssertEqual(s.sent.count, 1, "同一受理不重复追加")
        let conflict = s.recordIssueAccepted(clientMsgId: "00000000-0000-4000-8000-00000000000c", summary: "[任务] y", targetId: "t2", eventKey: "api:d:u", epoch: s.connectionEpoch)
        XCTAssertFalse(conflict)
        XCTAssertEqual(s.sent.count, 1)
    }




    // M1–M3 §3：无来源进入 → 粘贴链接 → 确认后只重开原 Issue（不重开别的、也不在换输入后重开）。
    func testEmptySourceLinkOffersOnlyAllowThenReopensOriginal() {
        let link = IssueTaskLocator.link(repo: "octo/b", number: 17)
        XCTAssertTrue(IssueTaskReopenRule.shouldReopen(intentEpoch: 1, currentEpoch: 1, intentNavigation: 0, currentNavigation: 0,
                                                       parsed: link, intentRepo: "octo/b", intentNumber: 17,
                                                       sourceOptionsCurrent: true, applied: 2, intentRevision: 2))
        XCTAssertFalse(IssueTaskReopenRule.shouldReopen(intentEpoch: 1, currentEpoch: 1, intentNavigation: 0, currentNavigation: 0,
                                                        parsed: .link(repo: "octo/b", number: 18), intentRepo: "octo/b", intentNumber: 17,
                                                        sourceOptionsCurrent: true, applied: 2, intentRevision: 2), "只重开原 Issue")
    }

    // M4 §1：能力位与意图集合只按服务端声明对账；未知项不出现，版本不为 1 或缺能力时没有 v2。
    func testIssueV2IntentCapabilityFollowsServerDeclaration() throws {
        func options(_ cap: String) throws -> IssueTaskOptions {
            try JSONDecoder().decode(IssueTaskOptions.self, from: Data(
                "{\"createSupported\":true,\"dispatchEnabled\":true,\"github\":{\"available\":true,\"createSupported\":true},\"sources\":[],\"targets\":[],\"maxPromptUnits\":8000\(cap)}".utf8))
        }
        func available(_ draft: IssueTaskDraft) -> [IssueTaskIntent] {
            IssueTaskIntent.allCases.filter { draft.dispatchIntents.contains($0.rawValue) }
        }
        var draft = IssueTaskDraft()
        draft.syncDispatchCapability(try options(",\"issueDispatchV2\":{\"intents\":[\"review\",\"implement\",\"mystery\"],\"templateVersion\":1,\"claims\":false,\"history\":false}"))
        XCTAssertTrue(draft.dispatchV2)
        XCTAssertEqual(available(draft), [.implement, .review], "未知意图不出现在选择器里")

        var legacy = IssueTaskDraft()
        legacy.syncDispatchCapability(try options(",\"issueDispatchV2\":{\"intents\":[\"implement\"],\"templateVersion\":2,\"claims\":false,\"history\":false}"))
        XCTAssertFalse(legacy.dispatchV2, "版本不为 1 时按旧格式降级")
        XCTAssertTrue(available(legacy).isEmpty)

        var missing = IssueTaskDraft()
        missing.syncDispatchCapability(try options(""))
        XCTAssertFalse(missing.dispatchV2, "缺能力位时没有 v2")
    }

    // M4 P2：模板或意图不符、缺 previewVersion 的 v2 预览不被采纳；v1 请求不受影响。
    func testV2PreviewMismatchIsNotAccepted() throws {
        let v2 = IssueTaskRequest(targetId: "t1", destinationVersion: "dv", source: .manual(title: "T", description: "D", referenceUrl: nil),
                                  instructions: "x", ackClosed: false, templateVersion: 1, intent: .review)
        let v1 = IssueTaskRequest(targetId: "t1", destinationVersion: "dv", source: .manual(title: "T", description: "D", referenceUrl: nil),
                                  instructions: "x", ackClosed: false)
        func preview(_ extra: String, digest: String = "d") throws -> IssueTaskPreview {
            try JSONDecoder().decode(IssueTaskPreview.self, from: Data(
                "{\"text\":\"t\",\"textDigest\":\"\(digest)\",\"destinationVersion\":\"dv\",\"sourceVersion\":null\(extra)}".utf8))
        }
        XCTAssertTrue(IssueTaskPreviewValidity.v2Matches(request: v2,
            preview: try preview(",\"templateVersion\":1,\"intent\":\"review\",\"previewVersion\":\"pv\"")))
        XCTAssertFalse(IssueTaskPreviewValidity.v2Matches(request: v2,
            preview: try preview(",\"templateVersion\":1,\"intent\":\"implement\",\"previewVersion\":\"pv\"")), "意图不符不采纳")
        XCTAssertFalse(IssueTaskPreviewValidity.v2Matches(request: v2,
            preview: try preview(",\"templateVersion\":2,\"intent\":\"review\",\"previewVersion\":\"pv\"")), "模板版本不符不采纳")
        XCTAssertFalse(IssueTaskPreviewValidity.v2Matches(request: v2,
            preview: try preview(",\"templateVersion\":1,\"intent\":\"review\"")), "缺 previewVersion 不采纳")
        XCTAssertFalse(IssueTaskPreviewValidity.v2Matches(request: v2,
            preview: try preview(",\"templateVersion\":1,\"intent\":\"review\",\"previewVersion\":\"pv\"", digest: "")), "textDigest 为空不采纳")
        XCTAssertTrue(IssueTaskPreviewValidity.v2Matches(request: v1, preview: try preview("")), "v1 没有 v2 字段也照旧接受")
    }
}
