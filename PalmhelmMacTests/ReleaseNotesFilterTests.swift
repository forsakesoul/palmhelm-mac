import XCTest
@testable import PalmhelmMac

final class ReleaseNotesFilterTests: XCTestCase {
    private let md = """
    ## 1.0 (173) · 2026-12-10

    ### Added
    - new

    ## 1.0 (172)

    ### Fixed
    - mid

    ## 1.0 (171) · 2026-12-08

    - old

    [Full changelog](https://example.com)
    """
    // Sparkle 渲染后标题没有 "## "
    private let rendered = "1.0 (173) · 2026-12-10\n\nAdded\n- new\n\n1.0 (172)\n\nFixed\n- mid\n\n1.0 (171) · 2026-12-08\n\n- old\n\nFull changelog"

    private func cut(_ installed: String, _ d: String? = nil, _ r: String? = nil) -> String? {
        let r = r ?? rendered
        return ReleaseNotesFilter.cutLocation(rendered: r, description: d ?? md, installedBuild: installed).map { (r as NSString).substring(to: $0) }
    }

    func test_cutsBeforeTheFirstSectionAlreadySeen() {
        XCTAssertEqual(cut("172"), "1.0 (173) · 2026-12-10\n\nAdded\n- new")
        XCTAssertEqual(cut("171"), "1.0 (173) · 2026-12-10\n\nAdded\n- new\n\n1.0 (172)\n\nFixed\n- mid")
    }
    func test_headingWithDateIsFoundAndLocated() {
        XCTAssertEqual(ReleaseNotesFilter.firstSeenHeading(in: md, installedBuild: "171"), "1.0 (171) · 2026-12-08")
    }
    func test_installedNewerThanEverySectionCutsNothingUseful() {
        XCTAssertNil(cut("999"), "截在第一节之前 → 空 → 用原文")
    }
    func test_installedOlderThanEverySectionKeepsEverythingIncludingTheLink() {
        XCTAssertNil(cut("100"))
    }
    func test_nonNumericBuildEmptyDescriptionAndMissingHeadingFallBack() {
        XCTAssertNil(cut("abc"))
        XCTAssertNil(cut("172", ""))
        XCTAssertNil(cut("172", md, "完全不同的文字"), "渲染文本里定位不到标题")
        XCTAssertNil(cut("", md))
    }
    func test_headingsWithoutABuildNumberAreSkipped() {
        let d = "## Intro\n\n## 1.0 (5)\n- x\n\n## 1.0 (4)\n- y"
        XCTAssertEqual(ReleaseNotesFilter.firstSeenHeading(in: d, installedBuild: "4"), "1.0 (4)")
    }
}
