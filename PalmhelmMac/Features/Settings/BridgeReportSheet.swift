import AppKit
import SwiftUI

/// 「报告问题…」：先预览将要给出的全部内容，用户自己复制或在浏览器里提交 GitHub Issue；App 不上传任何东西。
struct BridgeReportSheet: View {
    let engine: BridgeEngine
    let onClose: () -> Void
    @State private var copied = false

    private var body_: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return BridgeDiagnostics.report(.init(
            appVersion: info["CFBundleShortVersionString"] as? String ?? "-",
            build: info["CFBundleVersion"] as? String ?? "-",
            bridgeVersion: engine.portFile?.version,
            os: "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            mode: engine.settings.connectionMode == .local ? "local" : "remote",
            status: engine.displayStatus,
            reason: engine.lastFailureReason,
            port: engine.settings.port
        ), logs: engine.logs, home: NSHomeDirectory())
    }

    private var title: String { "Bridge: " + (engine.lastFailureReason ?? engine.displayStatus) }

    var body: some View {
        let text = body_
        VStack(alignment: .leading, spacing: 10) {
            Text("报告问题").font(.headline)
            Text("下面就是全部内容：已去掉用户目录、局域网地址、飞书 ID 与会话内容。在 GitHub 提交前还可以再改。").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
            ScrollView {
                Text(text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(8)
            }
            .frame(minHeight: 240)
            .background(PalmhelmTheme.card2, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                if copied { Text("已复制").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText) }
                Spacer()
                Button("关闭", action: onClose).keyboardShortcut(.cancelAction)
                Button("复制诊断信息") { copy(text) }
                Button("在 GitHub 报告…") {
                    copy(text) // 链接过长时正文只带摘要，完整内容靠剪贴板
                    NSWorkspace.shared.open(BridgeDiagnostics.issueURL(title: title, body: text))
                }
                .buttonStyle(.palmhelmProminent)
            }
        }
        .padding(16)
        .frame(width: 560)
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        copied = true
    }
}
