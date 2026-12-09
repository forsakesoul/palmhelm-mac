import XCTest
@testable import PalmhelmMac

// #287：滚到顶自动加载的触发规则真值表。
final class TopAutoLoadRulesTests: XCTestCase {
    private func load(old: CGFloat = 80, new: CGFloat = 40, layout: Bool = false, user: Bool = true, button: Bool = true, loading: Bool = false) -> Bool {
        TopAutoLoadRules.shouldLoad(oldOffsetY: old, newOffsetY: new, layoutChanged: layout, userDriven: user, showsLoadButton: button, loadingOlder: loading)
    }

    func testUserScrollingUpIntoTheTopLoads() {
        XCTAssertTrue(load())
        XCTAssertTrue(load(old: 61, new: 60), "恰好在阈值上算到顶")
        XCTAssertTrue(load(old: 10, new: 0))
    }

    func testNothingElseLoads() {
        XCTAssertFalse(load(old: 40, new: 80), "往下滚")
        XCTAssertFalse(load(old: 40, new: 40), "没有移动")
        XCTAssertFalse(load(old: 400, new: 300), "还没到顶")
        XCTAssertFalse(load(old: 80, new: 61), "刚过阈值")
        XCTAssertFalse(load(layout: true), "布局变化（打开对话、内容增长、新消息）不算")
        XCTAssertFalse(load(user: false), "程序滚动（加载后停在原第一条）不算，不会连环加载")
        XCTAssertFalse(load(button: false), "已到会话开头（显示开头标记）")
        XCTAssertFalse(load(loading: true), "已有请求在途")
    }
}
