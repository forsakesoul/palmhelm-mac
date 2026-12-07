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

extension View {
    /// 窗口 / sheet 内容层：纸感下把未指定样式的按钮统一成 Kit 纸感次键；显式 .plain / .link / .borderless / palmhelmProminent 等按就近原则不受影响。
    /// 其余家族回落系统默认样式。挂在内容层而非窗口根，工具栏按钮保持系统样式。
    func palmhelmDefaultButtons() -> some View { buttonStyle(PalmhelmDefaultButtonStyle()) }

    /// 默认动作键 / 破坏性动作键：纸感用强调色实心键；其余家族不加修饰（保持系统默认键像素）。
    @ViewBuilder func palmhelmPaperPrimary() -> some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        if tokens.components != nil {
            buttonStyle(PalmhelmPaperButtonStyle(role: .primary, tokens: tokens))
        } else {
            self
        }
    }
}

/// 始终挂在内容层上，分支只落在单个按钮的 makeBody 里：主题切换不改变子树结构，不会重建窗口状态（O1-077 M1）。
/// 非纸感回落为系统默认按钮样式（不再继承外层样式，这是唯一的语义差异，已在截图与单元中核对）。
private struct PalmhelmDefaultButtonStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        if tokens.components != nil {
            Button(role: configuration.role, action: configuration.trigger) { configuration.label }
                .buttonStyle(PalmhelmPaperButtonStyle(role: .secondary, tokens: tokens))
        } else {
            Button(role: configuration.role, action: configuration.trigger) { configuration.label }
                .buttonStyle(.automatic)
        }
    }
}
