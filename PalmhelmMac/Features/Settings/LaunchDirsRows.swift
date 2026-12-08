import AppKit
import SwiftUI

// #261 S4：常用目录。列出、用系统文件夹面板添加、从列表移除（不删除文件夹）。读写都经 Bridge 的 dirs 子命令；Bridge 热读取，iPhone 新建会话时即可看到。
struct LaunchDirsRows: View {
    @Environment(EngineSettings.self) private var settings
    @State private var model = LaunchDirsModel()

    private var runner: LaunchDirsModel.Runner? {
        guard let binary = settings.resolvedBinary else { return nil }
        let dataDir = settings.dataDir, home = NSHomeDirectory()
        return { await LaunchDirsCommand.run(binary: binary, action: $0, dataDir: dataDir, home: home) }
    }

    var body: some View {
        Section("常用目录") {
            Text("在 iPhone 上新建会话时，这些目录会出现在「常用目录」组里。这里只管理列表，移除不会删除文件夹。").font(.caption).foregroundStyle(PalmhelmTheme.secondaryText)
            if let note = model.note { Text(note).font(.caption).foregroundStyle(PalmhelmTheme.bad) }
            if model.dirs.isEmpty {
                Text(model.loaded ? String(localized: "还没有常用目录") : String(localized: "正在读取…")).foregroundStyle(PalmhelmTheme.secondaryText)
            }
            ForEach(model.dirs, id: \.path) { d in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(d.path).lineLimit(1).truncationMode(.middle)
                        if d.missing { Text("目录已不存在").font(.caption).foregroundStyle(PalmhelmTheme.warn) }
                    }
                    Spacer()
                    Button { submit(.remove(d.path)) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help(Text("从常用目录移除")).accessibilityLabel(Text("移除 \(d.path)"))
                }
            }
            Button("添加目录…") { choose() }.disabled(runner == nil)
        }
        .task(id: settings.dataDir + "|" + settings.binaryPath) {
            model.reset()
            submit(.list)
        }
    }

    private func submit(_ action: LaunchDirsCommand.Action) {
        guard let runner else { return }
        model.submit(action, runner: runner)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "添加")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        submit(.add(url.standardizedFileURL.path))
    }
}
