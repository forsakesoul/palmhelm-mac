import AppKit
import SwiftUI
import XCTest
import PalmhelmKit
@testable import PalmhelmMac

/// 需求来源切换（纸感）：GitHub 不可用时仍可切到手工需求，只拦截切到 GitHub 的写入（O1-077 M3）。
/// 读屏提示与截图由 PALMHELM_ISSUE_SOURCE_SHOTS=<目录> 时渲染；默认跳过。
@MainActor
final class IssueSourceSegmentPaperTests: XCTestCase {
    func testSourceRuleRefusesGitHubOnlyWhenUnavailable() {
        XCTAssertEqual(IssueSourceSelectionRule.accepted(requested: .manual, current: .github, githubEnabled: false), .manual)
        XCTAssertEqual(IssueSourceSelectionRule.accepted(requested: .github, current: .manual, githubEnabled: false), .manual)
        XCTAssertEqual(IssueSourceSelectionRule.accepted(requested: .github, current: .manual, githubEnabled: true), .github)
        XCTAssertEqual(IssueSourceSelectionRule.accepted(requested: .manual, current: .github, githubEnabled: true), .manual)
    }

    func testRenderPaperSheetWithGitHubUnavailable() throws {
        guard let dirPath = ProcessInfo.processInfo.environment["PALMHELM_ISSUE_SOURCE_SHOTS"] else { throw XCTSkip("set PALMHELM_ISSUE_SOURCE_SHOTS=<dir> to render the paper source-switch shots") }
        let prior = PalmhelmThemeStore.shared.family
        PalmhelmThemeStore.shared.family = .paper
        defer { PalmhelmThemeStore.shared.family = prior }
        let dir = URL(fileURLWithPath: dirPath, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let github = { (available: Bool) in
            available ? #""github":{"available":true,"reason":null,"createSupported":true},"sources":[{"sourceId":"0123456789abcdef","repo":"octo/handoff"}],"#
                      : #""github":{"available":false,"reason":null,"createSupported":false},"sources":[],"#
        }
        for (available, manualSelected) in [(false, false), (false, true), (true, false)] {
            let options = try JSONDecoder().decode(IssueTaskOptions.self, from: Data(("{\"createSupported\":\(available),\"dispatchEnabled\":true," + github(available) + #""targets":[{"targetId":"target:a","label":"palmhelm-mac · design","destinationVersion":"abc","reason":null}],"maxPromptUnits":8000}"#).utf8))
            for dark in [false, true] {
                let settings = EngineSettings(defaults: UserDefaults(suiteName: "palmhelm.shot.source.\(UUID().uuidString)")!)
                var draft = IssueTaskDraft()
                if manualSelected { draft.source = .manual }
                let view = IssueTaskSheet(initialOptions: options, initialDraft: draft, onViewTask: { _ in })
                    .environment(MacSession()).environment(BridgeEngine(settings: settings)).environment(settings)
                let host = NSHostingView(rootView: view.frame(width: 560, height: 420))
                host.frame = NSRect(x: 0, y: 0, width: 560, height: 420)
                let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                host.layoutSubtreeIfNeeded()
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: rep)
                let name = "issue-source-github-\(available ? "available" : "unavailable")\(manualSelected ? "-manual-selected" : "")-paper-\(dark ? "dark" : "light").png"
                try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent(name))
            }
        }
    }
}
