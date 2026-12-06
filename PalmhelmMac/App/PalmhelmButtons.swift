import SwiftUI
import PalmhelmKit

/// 主 / 次按钮。作用于视图内的 Button：清蓝等四套原样用系统的 borderedProminent / bordered（tint、controlSize、禁用都随环境）；
/// 纸感改用 Kit 的纸感按钮。不能在 PrimitiveButtonStyle 的 makeBody 里再造 Button，否则会在图更新时自我递归。
enum PalmhelmButtonRole { case primary, secondary }

extension View {
    func palmhelmButtonStyle(_ role: PalmhelmButtonRole) -> some View {
        PalmhelmThemedButton(content: self, role: role)
    }
}

private struct PalmhelmThemedButton<Content: View>: View {
    let content: Content
    let role: PalmhelmButtonRole

    var body: some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        if tokens.components != nil {
            content.buttonStyle(PalmhelmPaperButtonStyle(role: role == .primary ? .primary : .secondary, tokens: tokens))
        } else if role == .primary {
            content.buttonStyle(.borderedProminent)
        } else {
            content.buttonStyle(.bordered)
        }
    }
}
