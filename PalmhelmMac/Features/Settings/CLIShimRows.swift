import SwiftUI

// #140：设置里的「终端命令」。安装 ~/.local/bin/ph（开发版 phd），让终端里 `ph claude` 连到这份 App 的 Bridge。
// 状态每次打开设置页和数据目录/二进制路径变化时重新读取；变化后显示「需要重新安装」，不自动重写。
struct CLIShimRows: View {
    @Environment(EngineSettings.self) private var settings
    @State private var status: CLIShim.Status = .absent
    @State private var note: String?

    private let bundleId = Bundle.main.bundleIdentifier ?? ""
    private var cmd: String { CLIShim.name(bundleId: bundleId) }
    private var url: URL { CLIShim.installURL(bundleId: bundleId, home: NSHomeDirectory()) }
    private var expected: String? {
        guard let binary = settings.resolvedBinary else { return nil }
        return try? CLIShim.script(binary: binary, dataDir: settings.dataDir, bundleId: bundleId)
    }

    var body: some View {
        Section("终端命令") {
            if let expected {
                HStack {
                    Text(statusText)
                    Spacer()
                    switch status {
                    case .absent: Button("安装") { act { try CLIShim.install(at: url, expected: expected, bundleId: bundleId) } }
                    case .stale:
                        Button("重新安装") { act { try CLIShim.install(at: url, expected: expected, bundleId: bundleId) } }
                        Button("移除") { act { try CLIShim.uninstall(at: url, expected: expected, bundleId: bundleId) } }
                    case .installed: Button("移除") { act { try CLIShim.uninstall(at: url, expected: expected, bundleId: bundleId) } }
                    case .foreign: EmptyView()
                    }
                }
                if status == .installed { Text(verbatim: "\(cmd) claude").font(.system(.callout, design: .monospaced)).textSelection(.enabled) }
                if let note { Text(note).font(.caption).foregroundStyle(PalmhelmTheme.bad) }
                Text("安装后，在终端里用 \(cmd) claude 或 \(cmd) codex 启动的会话，可以在 Palmhelm 里查看、处理审批和发送消息。").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
                Text("如果终端提示找不到命令，把 ~/.local/bin 加入 PATH：echo 'export PATH=\"$HOME/.local/bin:$PATH\"' >> ~/.zshrc").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText).textSelection(.enabled)
            } else {
                Text("找不到 Bridge 二进制，无法安装终端命令。").foregroundStyle(PalmhelmTheme.secondaryText)
            }
        }
        .task(id: settings.dataDir + "|" + settings.binaryPath) { refresh() }
    }

    private var statusText: LocalizedStringKey {
        switch status {
        case .absent: "未安装"
        case .installed: "已安装"
        case .stale: "需要重新安装（App 位置、数据目录或 Bridge 路径有变化）"
        case .foreign: "已有同名文件，未改动"
        }
    }

    private func refresh() {
        if let expected { status = CLIShim.status(at: url, expected: expected, bundleId: bundleId) }
    }

    private func act(_ op: () throws -> Void) {
        do { try op(); note = nil } catch { note = String(localized: "操作没有成功：\(error.localizedDescription)") }
        refresh()
    }
}
