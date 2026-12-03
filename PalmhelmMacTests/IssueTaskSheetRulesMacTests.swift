import XCTest
import PalmhelmKit
@testable import PalmhelmMac

/// IssueTaskSheet 的纯规则：Esc 的分级顺序（C4）、「允许读取…」的出现条件（B7）与推荐理由文案（D1）。
final class IssueTaskSheetRulesMacTests: XCTestCase {
    func testEscapeFromDetailWithSearchGoesBackToListFirst() {
        // 旧逻辑先清搜索；详情态必须先回列表，保留筛选。
        XCTAssertEqual(IssueTaskSheet.escapeStep(historyShown: false, hasDetail: true, hasSearch: true), .backToList)
    }

    func testEscapeFromDetailWithoutSearchGoesBackToList() {
        XCTAssertEqual(IssueTaskSheet.escapeStep(historyShown: false, hasDetail: true, hasSearch: false), .backToList)
    }

    func testEscapeFromListWithSearchClearsSearch() {
        XCTAssertEqual(IssueTaskSheet.escapeStep(historyShown: false, hasDetail: false, hasSearch: true), .clearSearch)
    }

    func testEscapeFromEmptyListDismisses() {
        XCTAssertEqual(IssueTaskSheet.escapeStep(historyShown: false, hasDetail: false, hasSearch: false), .dismiss)
    }

    func testEscapeHistoryTakesPrecedence() {
        XCTAssertEqual(IssueTaskSheet.escapeStep(historyShown: true, hasDetail: true, hasSearch: true), .closeHistory)
    }

    private let location = IssueTaskSheet.AllowLocation(epoch: 1, repo: "forsakesoul-r3-unreadable/no-access-repo", number: 1)
    private let other = IssueTaskSheet.AllowLocation(epoch: 1, repo: "golang/go", number: 2)

    func testOffersAllowRepoWhenWriteScopeVerified() {
        XCTAssertTrue(IssueTaskSheet.offersAllowRepo(committed: location, current: location, hasWriteScope: true))
    }

    func testNoAllowRepoWithoutVerifiedWriteScope() {
        XCTAssertFalse(IssueTaskSheet.offersAllowRepo(committed: location, current: location, hasWriteScope: false))
    }

    func testNoAllowRepoWithoutCommittedLocation() {
        XCTAssertFalse(IssueTaskSheet.offersAllowRepo(committed: nil, current: location, hasWriteScope: true))
    }

    func testNoAllowRepoWhenLocationChanged() {
        XCTAssertFalse(IssueTaskSheet.offersAllowRepo(committed: location, current: other, hasWriteScope: true))
    }

    func testReasonTextSameRepo() {
        XCTAssertEqual(IssueTaskSheet.reasonText(.sameRepo), IssueTaskCopy.sameRepoReason)
    }

    func testReasonTextLastDispatched() {
        XCTAssertEqual(IssueTaskSheet.reasonText(.lastDispatched), IssueTaskCopy.lastDispatchedReason)
    }

    func testReasonTextClaimHolderIsClaimedHere() {
        XCTAssertEqual(IssueTaskSheet.reasonText(.claimHolder), IssueTaskClaimCopy.claimedHere)
    }

    // h11：评论首屏未加载（无 key）时空闲按钮必须是「加载评论」→ .first；已有首页后才是「加载更多」→ .next。
    func testIdleCommentReadIsFirstWhenNothingLoaded() {
        XCTAssertEqual(IssueTaskSheet.idleCommentRead(hasKey: false), .first)
        XCTAssertEqual(IssueTaskSheet.idleCommentTitle(hasKey: false), String(localized: "加载评论"))
    }

    func testIdleCommentReadIsNextAfterFirstPage() {
        XCTAssertEqual(IssueTaskSheet.idleCommentRead(hasKey: true), .next)
        XCTAssertEqual(IssueTaskSheet.idleCommentTitle(hasKey: true), String(localized: "加载更多"))
    }
}
