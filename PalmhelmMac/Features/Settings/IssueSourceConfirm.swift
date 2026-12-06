import SwiftUI

// M3 §3：添加与移除 GitHub 来源的确认。设置页与派发 sheet 共用，只维护一套文案与写入路径。
// 用户必须显式点击确认；关闭确认视图等于放弃，零写入。确认运行期间按钮禁用（busy）。

struct IssueSourceAddConfirm: View {
    let repo: String
    let busy: Bool
    let onConfirm: () async -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("允许读取 \(repo)？").font(.headline)
            Text("这台 Mac 上的 gh 会只读读取这个仓库的 Issue 标题和正文。所有已配对、有读取权限的设备（包括只读设备）都能看到它。随时可以在设置里移除。")
                .font(.callout).foregroundStyle(PalmhelmTheme.secondaryText)
            HStack {
                Button("取消", role: .cancel, action: onCancel)
                Spacer()
                Button("允许读取") { Task { await onConfirm() } }
                    .palmhelmButtonStyle(.primary)
                    .disabled(busy)
            }
        }
        .padding(20)
        .frame(minWidth: 360, alignment: .leading)
    }
}

struct IssueSourceRemoveConfirm: View {
    let repo: String
    let busy: Bool
    let onConfirm: () async -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("移除 \(repo)？").font(.headline)
            Text("移除后不再读取这个仓库；已经派发出去的任务和正文不会被撤回或删除。")
                .font(.callout).foregroundStyle(PalmhelmTheme.secondaryText)
            HStack {
                Button("取消", role: .cancel, action: onCancel)
                Spacer()
                Button("移除", role: .destructive) { Task { await onConfirm() } }
                    .disabled(busy)
            }
        }
        .padding(20)
        .frame(minWidth: 360, alignment: .leading)
    }
}
