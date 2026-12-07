import AppKit
import PalmhelmKit
import SwiftUI
import XCTest
@testable import PalmhelmMac

// #250 纸感接入的离屏截图（O1-031，默认跳过）。PALMHELM_PAPER_SHOTS=<目录> 时渲染：纸感与清蓝 × 浅色与深色。
// 全部用假数据（设备名、项目名、审批内容都是测试值），不读真实配置；截图里不应出现真实主机名、设备名或路径。
// 不在此截图：刘海（NotchIslandView 需要真实面板，留给开发版）；「确认拒绝」只渲染同一按钮样式（卡内的拒绝态是私有状态，离屏无法到达）。
@MainActor
final class PaperThemeShotTests: XCTestCase {
    private let pageKey = "palmhelm.mainPage"

    private func spin(_ s: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    private func capture(_ view: some View, size: NSSize, dark: Bool, to url: URL) throws {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = NSHostingView(rootView: view)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        spin(1.5)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }

    private func fakeSession() throws -> MacSession {
        let session = MacSession()
        session.device = try JSONDecoder().decode(DeviceInfo.self, from: Data(#"{"id":"shot-device","name":"测试设备","paused":false,"permission":"control"}"#.utf8))
        session.link = .connected
        session.setCredentialsForTest(endpoint: BridgeEndpoint(host: "127.0.0.1", port: 1), token: "t")
        let json = #"{"occupancy":"busy","targets":[{"id":"t1","projectName":"示例项目","agentName":"demo-agent","status":"working"},{"id":"t2","projectName":"另一个项目","agentName":"demo-b","status":"idle"}],"history":{"highWater":0,"items":[]}}"#
        session.stateOverride = { try JSONDecoder().decode(BridgeState.self, from: Data(json.utf8)) }
        session.selectedTarget = "t1"; session.selectedThread = "t1"
        return session
    }

    private func fakeApproval() throws -> ApprovalView {
        ApprovalView(id: "shot-approval", status: "pending", targetLabel: "示例项目", attribution: "exact", toolName: "Bash",
                     summary: "swift test --filter ThemeStoreTests", truncated: false, createdT: 0, expiresT: Int(Date().timeIntervalSince1970 * 1000) + 600_000)
    }

    func testCaptureThemeFamiliesInLightAndDark() async throws {
        guard let output = ProcessInfo.processInfo.environment["PALMHELM_PAPER_SHOTS"] else { throw XCTSkip("opt-in visual capture") }
        let dir = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = PalmhelmThemeStore.shared
        let savedFamily = store.family, savedAppearance = store.appearance
        let savedPage = UserDefaults.standard.object(forKey: pageKey)
        defer {
            store.family = savedFamily; store.appearance = savedAppearance
            if let savedPage { UserDefaults.standard.set(savedPage, forKey: pageKey) } else { UserDefaults.standard.removeObject(forKey: pageKey) }
        }
        let suite = "palmhelm.paper.shots"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = EngineSettings(defaults: defaults)
        let engine = BridgeEngine(settings: settings)
        let session = try fakeSession()
        let switcher = ConnectionModeSwitcher(settings: settings, engine: engine, session: session, notch: nil)
        switcher.bootReady = true
        session.approvals["t1"] = try fakeApproval()
        await session.refresh()
        var thread = TranscriptThread(); thread.status = .ok
        thread.items = [TranscriptItem(id: "u1", role: "user", text: "帮我看一下测试失败的原因"),
                        TranscriptItem(id: "a1", role: "assistant", text: "主题测试在纸感下失败的是颜色断言，已经定位到 Theme.swift。")]
        session.transcripts["t1"] = thread
        session.transcriptConfirmedToken = session.transcriptActivation.activate("t1")

        let devices = [HookClient.Device(id: "shot-d1", name: "测试设备 A", pairedT: 1_793_000_000_000, lastSeenT: 1_793_000_100_000, paused: false, revoked: false, permission: "control"),
                       HookClient.Device(id: "shot-d2", name: "测试设备 B", pairedT: 1_793_000_000_000, lastSeenT: nil, paused: true, revoked: false, permission: "readonly")]

        for family in [PalmhelmThemeFamily.paper, .clearBlue] {
            for dark in [false, true] {
                store.family = family
                store.appearance = dark ? .dark : .light
                let tag = "\(family.rawValue)-\(dark ? "dark" : "light")"
                func out(_ name: String) -> URL { dir.appendingPathComponent("\(tag)-\(name).png") }

                for (name, page) in [("conversation", 0), ("usage", 1)] {
                    UserDefaults.standard.set(page, forKey: pageKey)
                    let view = MainWindow().environment(session).environment(engine).environment(settings).environment(switcher).frame(width: 1100, height: 720)
                    try capture(view, size: NSSize(width: 1100, height: 720), dark: dark, to: out(name))
                }
                let settingsGeneral = SettingsView(initialPane: .connection).environment(session).environment(engine).environment(settings).environment(switcher).frame(width: 720, height: 640)
                try capture(settingsGeneral, size: NSSize(width: 720, height: 640), dark: dark, to: out("settings-connection"))
                let settingsAppearance = SettingsView(initialPane: .appearance).environment(session).environment(engine).environment(settings).environment(switcher).frame(width: 720, height: 640)
                try capture(settingsAppearance, size: NSSize(width: 720, height: 640), dark: dark, to: out("settings-appearance"))
                let pairing = PairingWindow(devicesForTesting: devices).environment(session).environment(engine).environment(settings).environment(switcher).frame(width: 840, height: 730)
                try capture(pairing, size: NSSize(width: 840, height: 730), dark: dark, to: out("pairing-fake-devices"))
                let approval = ApprovalCard(approval: try fakeApproval()).environment(session).palmhelmDefaultButtons().frame(width: 520, height: 300).padding(12)
                try capture(approval, size: NSSize(width: 544, height: 324), dark: dark, to: out("approval-card"))
                let queued = VStack(alignment: .trailing, spacing: 3) {
                    QueuedStatusView(label: "已排队 · 等待目标空闲", tone: .queued, items: [], note: nil, onWithdraw: {}, onPromote: {}, card: nil)
                    Text("示例排队消息").font(.subheadline).foregroundStyle(PalmhelmTheme.emphasis)
                        .padding(10).background(PalmhelmTheme.bubbleMe, in: RoundedRectangle(cornerRadius: 14))
                }.padding(16).frame(width: 360)
                try capture(queued, size: NSSize(width: 360, height: 130), dark: dark, to: out("queue-card"))
                let reject = HStack(spacing: 8) {
                    Button("取消") {}.buttonStyle(.plain)
                    Button("确认拒绝") {}.buttonStyle(PalmhelmProminentButtonStyle(fill: PalmhelmTheme.bad, label: Color(light: 0xFFFFFF, dark: 0x3A0B08)))
                }.padding(16).frame(width: 300)
                try capture(reject, size: NSSize(width: 300, height: 70), dark: dark, to: out("reject-button-style"))
                let remoteLink = RemoteMacLinkWindow().environment(engine).environment(settings)
                try capture(remoteLink, size: NSSize(width: 600, height: 460), dark: dark, to: out("remote-link"))
            }
        }
    }
}
