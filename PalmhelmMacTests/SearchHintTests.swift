import XCTest
import PalmhelmKit
@testable import PalmhelmMac

final class SearchHintTests: XCTestCase {
    func testHintFollowsNormalizedQuery() {
        XCTAssertEqual(SearchText.queryUnits, 2...128, "文案里写死的 2 与 128 要同步")
        let empty = SearchText.hint(for: "")
        XCTAssertEqual(SearchText.hint(for: "  \n "), empty)
        XCTAssertEqual(SearchText.hint(for: " a "), String(localized: "至少输入 2 个字符"))
        XCTAssertEqual(SearchText.hint(for: "ab"), String(localized: "按回车搜索会话内容"))
        XCTAssertEqual(SearchText.hint(for: String(repeating: "a", count: 128)), String(localized: "按回车搜索会话内容"))
        XCTAssertEqual(SearchText.hint(for: String(repeating: "a", count: 129)), String(localized: "最多 128 个字符"))
        // UTF-16 计长：64 个 emoji 是 128 单元，65 个超限，但 count 都 ≤ 65
        XCTAssertNotNil(SearchText.normalizedQuery(String(repeating: "😀", count: 64)))
        XCTAssertEqual(SearchText.hint(for: String(repeating: "😀", count: 65)), String(localized: "最多 128 个字符"))
        XCTAssertEqual(SearchText.hint(for: "😀"), String(localized: "按回车搜索会话内容"))
    }
}
