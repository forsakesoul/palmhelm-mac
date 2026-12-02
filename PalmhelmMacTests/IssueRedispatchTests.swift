import XCTest
import PalmhelmKit
@testable import PalmhelmMac

// M6 §5 再派：可见性规则——只对 GitHub 行，且控制、未暂停、派发开启、槽为空、来源仍允许。
final class IssueRedispatchTests: XCTestCase {
    private func item(kind: String = "github") throws -> IssueTaskHistoryItem {
        let json = #"{"id":"h1","acceptedAt":1,"dispatchState":"accepted","sourceHidden":false,"source":{"kind":"\#(kind)","sourceId":"s1","number":17},"target":{"id":"t1","label":"A","available":true}}"#
        return try JSONDecoder().decode(IssueTaskHistoryItem.self, from: Data(json.utf8))
    }

    func testRedispatchOnlyForVisibleGitHubRowsWhenEverythingHolds() throws {
        let gh = try item()
        XCTAssertTrue(IssueRedispatchRule.allowed(gh, control: true, paused: false, dispatchEnabled: true, connected: true, slotState: .empty, sourceAllowed: true, seedReady: true))
        XCTAssertFalse(IssueRedispatchRule.allowed(try item(kind: "manual"), control: true, paused: false, dispatchEnabled: true, connected: true, slotState: .empty, sourceAllowed: true, seedReady: true), "手工行没有可重发的内容")
        XCTAssertFalse(IssueRedispatchRule.allowed(gh, control: false, paused: false, dispatchEnabled: true, connected: true, slotState: .empty, sourceAllowed: true, seedReady: true), "只读不给")
        XCTAssertFalse(IssueRedispatchRule.allowed(gh, control: true, paused: true, dispatchEnabled: true, connected: true, slotState: .empty, sourceAllowed: true, seedReady: true), "暂停不给")
        XCTAssertFalse(IssueRedispatchRule.allowed(gh, control: true, paused: false, dispatchEnabled: false, connected: true, slotState: .empty, sourceAllowed: true, seedReady: true), "派发关闭不给")
        XCTAssertFalse(IssueRedispatchRule.allowed(gh, control: true, paused: false, dispatchEnabled: true, connected: true, slotState: .pending(try pendingEnvelope()), sourceAllowed: true, seedReady: true), "已有待核对记录：先处理它")
        XCTAssertFalse(IssueRedispatchRule.allowed(gh, control: true, paused: false, dispatchEnabled: true, connected: true, slotState: .unreadable, sourceAllowed: true, seedReady: true), "不可读：不给")
        XCTAssertFalse(IssueRedispatchRule.allowed(gh, control: true, paused: false, dispatchEnabled: true, connected: true, slotState: .empty, sourceAllowed: false, seedReady: true), "来源已撤：不给")
    }

    private func pendingEnvelope() throws -> IssuePendingEnvelope {
        let request = IssueTaskRequest(targetId: "t1", destinationVersion: "dv", source: .manual(title: "T", description: "D", referenceUrl: nil),
                                       instructions: "x", ackClosed: false, clientMsgId: "00000000-0000-4000-8000-0000000000b1", textDigest: "digest")
        let kit = try XCTUnwrap(IssueTaskPendingRecord.make(bridgeScope: "bridge-a", deviceId: "dev-1", draftId: nil, createdAt: 1, request: request))
        return IssuePendingEnvelope(record: kit, summary: "s", targetId: "t1")
    }

    func testNeedsConnectionAndSeedAndEmptySlot() throws {
        let gh = try item()
        XCTAssertFalse(IssueRedispatchRule.allowed(gh, control: true, paused: false, dispatchEnabled: true, connected: false, slotState: .empty, sourceAllowed: true, seedReady: true), "未连通不给")
        XCTAssertFalse(IssueRedispatchRule.allowed(gh, control: true, paused: false, dispatchEnabled: true, connected: true, slotState: .empty, sourceAllowed: true, seedReady: false), "没有新表单起点不给")
    }
}
