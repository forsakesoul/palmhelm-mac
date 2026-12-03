import XCTest
import PalmhelmKit
@testable import PalmhelmMac

// M6 G4：重新打开提示的出现条件。
final class IssueReopenNoteTests: XCTestCase {
    private func row(source: String = "s1", number: Int = 17, state: String = "queued") throws -> IssueTaskHistoryItem {
        try JSONDecoder().decode(IssueTaskHistoryItem.self, from: Data(
            #"{"id":"h1","acceptedAt":1,"dispatchState":"\#(state)","sourceHidden":false,"source":{"kind":"github","sourceId":"\#(source)","number":\#(number)}}"#.utf8))
    }

    func testNoteShowsOnlyForOpenUnclaimedIssueWithMatchingInFlightRow() throws {
        let rows = [try row()]
        XCTAssertTrue(IssueReopenNoteRule.shouldShow(issueOpen: true, card: .unclaimed, items: rows, sourceId: "s1", number: 17))
        XCTAssertFalse(IssueReopenNoteRule.shouldShow(issueOpen: false, card: .unclaimed, items: rows, sourceId: "s1", number: 17), "未开放不显示")
        XCTAssertFalse(IssueReopenNoteRule.shouldShow(issueOpen: true, card: .unsupported, items: rows, sourceId: "s1", number: 17), "非未领取不显示")
        XCTAssertFalse(IssueReopenNoteRule.shouldShow(issueOpen: true, card: .unclaimed, items: rows, sourceId: "s2", number: 17), "其他来源不显示")
        XCTAssertFalse(IssueReopenNoteRule.shouldShow(issueOpen: true, card: .unclaimed, items: rows, sourceId: "s1", number: 18), "其他编号不显示")
    }

    func testTerminalRowsDoNotTriggerTheNote() throws {
        XCTAssertFalse(IssueReopenNoteRule.shouldShow(issueOpen: true, card: .unclaimed, items: [try row(state: "done")], sourceId: "s1", number: 17))
        XCTAssertTrue(IssueReopenNoteRule.shouldShow(issueOpen: true, card: .unclaimed, items: [try row(state: "unknown")], sourceId: "s1", number: 17), "结果未明仍显示")
    }
}
