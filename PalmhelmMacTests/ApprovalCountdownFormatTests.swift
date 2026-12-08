import AppKit
import XCTest
@testable import PalmhelmMac

// 审批倒计时格式（#270 C0）：不少于 1 小时显示 h:mm:ss，不到 1 小时保持 m:ss；朗读与刘海摘要不少于 1 小时只说到分钟。
final class ApprovalCountdownFormatTests: XCTestCase {
    func testClockBoundaries() {
        XCTAssertEqual(ApprovalCountdown.clock(59 * 60 + 59), "59:59")
        XCTAssertEqual(ApprovalCountdown.clock(3600), "1:00:00")
        XCTAssertEqual(ApprovalCountdown.clock(23 * 3600 + 59 * 60 + 59), "23:59:59")
    }

    func testSpokenLabel() {
        let short = ApprovalCountdown.spoken(59 * 60 + 59, label: "后交回终端")
        XCTAssertTrue(short.contains("59") && !short.contains("小时"), short)
        let long = ApprovalCountdown.spoken(23 * 3600 + 59 * 60 + 59, label: "后交回终端")
        XCTAssertTrue(long.contains("23") && long.contains("59") && !long.contains("秒"), long)
    }

    func testNotchSummary() {
        let short = NotchRules.accessibilitySummary(base: .waiting, pending: 1, running: 0, remaining: 59 * 60 + 59)
        XCTAssertEqual(short, "1 条待答，59 分 59 秒后超时")
        let one = NotchRules.accessibilitySummary(base: .waiting, pending: 1, running: 0, remaining: 3600)
        XCTAssertEqual(one, "1 条待答，1 小时 0 分后超时")
        let long = NotchRules.accessibilitySummary(base: .waiting, pending: 2, running: 0, remaining: 23 * 3600 + 59 * 60 + 59)
        XCTAssertEqual(long, "2 条待答，23 小时 59 分后超时，最近一条")
    }

    /// 刘海右翼要放得下“+N”加最长的倒计时（23:59:59），不折行。
    func testWaitingWingFitsLongCountdownWithExtraCount() {
        let digits = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        let extra = NSFont.systemFont(ofSize: 10)
        let countdown = ("23:59:59" as NSString).size(withAttributes: [.font: digits]).width
        let plus = ("+9" as NSString).size(withAttributes: [.font: extra]).width
        let room = NotchGeometry.wingRight(.waiting) - NotchGeometry.trailingInset
        XCTAssertLessThanOrEqual(countdown + 4 + plus, room)
    }

    /// “+49”加 23:59:59 在 0.85 缩放下也要放得下，刘海那一行才不会折成两行（视图上 lineLimit(1) + minimumScaleFactor(0.85)）。
    func testWaitingWingFitsTwoDigitExtraCountAtMinimumScale() {
        let digits = NSFont.monospacedSystemFont(ofSize: 10, weight: .regular)
        let extra = NSFont.systemFont(ofSize: 10)
        let countdown = ("23:59:59" as NSString).size(withAttributes: [.font: digits]).width
        let plus = ("+49" as NSString).size(withAttributes: [.font: extra]).width
        let room = NotchGeometry.wingRight(.waiting) - NotchGeometry.trailingInset
        XCTAssertLessThanOrEqual(countdown * 0.85 + 4 + plus, room)
        XCTAssertEqual(NotchGeometry.wingRight(.waiting), 76, "右翼宽度保持 76")
    }
}
