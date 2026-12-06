import SwiftUI

struct UpdateSettingsRows: View {
    let updates: AppUpdater

    var body: some View {
        VStack(spacing: 8) {
            Toggle("自动检查更新", isOn: Binding(get: { updates.automaticallyChecksForUpdates }, set: { updates.setAutomaticallyChecks($0) }))
                .disabled(!updates.isAvailable)
            Toggle("自动下载并安装更新", isOn: Binding(get: { updates.automaticallyDownloadsUpdates }, set: { updates.setAutomaticallyDownloads($0) }))
                .disabled(!updates.isAvailable || !updates.automaticallyChecksForUpdates)
            Button("检查更新…") { updates.checkForUpdates() }
                .disabled(!updates.canCheckForUpdates)
            Text(updates.isAvailable ? "更新从 GitHub 下载，经签名校验；自动下载的更新会在退出 Palmhelm 后安装，下次打开即为新版。" : "开发构建不检查更新。")
                .font(.caption).foregroundStyle(PalmhelmTheme.secondaryText).multilineTextAlignment(.center)
        }
        .frame(maxWidth: 420)
    }
}
