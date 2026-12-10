import SwiftUI
import AppKit
import PalmhelmKit

/// 外观偏好（设置 › 外观）：跟随系统 / 浅色 / 深色。按本机保存。
enum PalmhelmAppearance: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var label: String {
        switch self { case .system: String(localized: "跟随系统"); case .light: String(localized: "浅色"); case .dark: String(localized: "深色") }
    }
    /// 应用级外观：跟随系统时为 nil（NSApp.appearance = nil）。设在 NSApp 上，主 / 搜索 / 配对 / 设置窗口、弹层和菜单栏都一并生效，不需要重建任何视图。
    var nsAppearance: NSAppearance? {
        switch self { case .system: nil; case .light: NSAppearance(named: .aqua); case .dark: NSAppearance(named: .darkAqua) }
    }
}

/// 主题家族与外观的可观察存储：视图读取它们时自动依赖更新，切换即时生效；不重建窗口 / 引擎 / Session，也不重跑 AppBoot。
@MainActor
@Observable
final class PalmhelmThemeStore {
    static let shared = PalmhelmThemeStore()
    static let familyKey = "palmhelm.themeFamily"
    static let appearanceKey = "palmhelm.appearance"
    private let defaults: UserDefaults
    /// 应用外观的落点：生产里是 NSApp.appearance，测试可替换。
    var applyAppearance: (NSAppearance?) -> Void = { NSApp?.appearance = $0 }

    /// 程序坞图标的落点：纸感换成纸感图标，其余家族设为 nil 恢复安装包图标。只换运行期的程序坞；Finder、启动台、通知仍是安装包图标。
    var applyDockIcon: (PalmhelmThemeFamily) -> Void = { NSApp?.applicationIconImage = $0 == .paper ? NSImage(named: "PaperDockIcon") : nil }

    var family: PalmhelmThemeFamily {
        didSet {
            defaults.set(family.rawValue, forKey: Self.familyKey)
            applyDockIcon(family)
        }
    }
    var appearance: PalmhelmAppearance {
        didSet {
            defaults.set(appearance.rawValue, forKey: Self.appearanceKey)
            applyAppearance(appearance.nsAppearance)
        }
    }

    init(defaults: UserDefaults = AppDefaults.standard) {
        self.defaults = defaults
        family = defaults.string(forKey: Self.familyKey).flatMap(PalmhelmThemeFamily.init(rawValue:)) ?? .standard
        appearance = defaults.string(forKey: Self.appearanceKey).flatMap(PalmhelmAppearance.init(rawValue:)) ?? .system
    }

    var tokens: PalmhelmThemeTokens { PalmhelmThemeTokens.tokens(family) }
}

// 语义 token：accent / 卡片色来自当前主题家族（Kit 的 token 表）；ok / warn / bad 是不随主题变的语义色（Kit PalmhelmSemanticColor）。
// 都是读 PalmhelmThemeStore 的计算属性：视图 body 里读取即建立观察，换主题即时刷新。
enum PalmhelmTheme {
    @MainActor static var accent: Color { PalmhelmThemeStore.shared.tokens.color(\.accent) }
    @MainActor static var accentSoft: Color { PalmhelmThemeStore.shared.tokens.color(\.accentSoft) }
    @MainActor static var emphasis: Color { PalmhelmThemeStore.shared.tokens.color(\.emphasis) }
    @MainActor static var onAccent: Color { PalmhelmThemeStore.shared.tokens.color(\.onAccent) }
    @MainActor static var card: Color { PalmhelmThemeStore.shared.tokens.color(\.card) }
    @MainActor static var card2: Color { PalmhelmThemeStore.shared.tokens.color(\.card2) }
    /// 窗口页底：Kit 的 pageBackground 在系统主题下回退到 windowBackgroundColor，替换后逐像素等价。
    @MainActor static var pageBackground: Color { PalmhelmThemeStore.shared.tokens.pageBackground }
    /// 原写法是层级样式 `.secondary`：系统主题保持原样，纸感走 Kit 的 secondaryText。
    @MainActor static var secondaryText: AnyShapeStyle { PalmhelmThemeStore.shared.tokens.secondaryText }
    /// 原写法是具体色 Color.secondary：系统主题保持 Color.secondary，纸感走 secondaryText。
    @MainActor static var secondaryColorText: AnyShapeStyle { PalmhelmThemeStore.shared.tokens.components == nil ? AnyShapeStyle(Color.secondary) : secondaryText }
    @MainActor static var ok: Color { PalmhelmSemanticColor.ok.color }
    @MainActor static var warn: Color { PalmhelmSemanticColor.warn.color }
    @MainActor static var bad: Color { PalmhelmSemanticColor.bad.color }
    /// 我的气泡：accentSoft 底 + emphasis 字（与主题同源）。
    @MainActor static var bubbleMe: Color { accentSoft }
    // 下面两个是阅读底色，不随家族变（角色色同理固定）。
    // nil 分支保持原常量；纸感取当前家族的 card2 / card（都比页面底深一档）。
    private static let bubbleAgentBase = Color(light: 0xEFEEE9, dark: 0x22252A) // 比窗口底色深一档，浅色模式下也看得出是一块
    private static let codeBlockBase = Color(light: 0xE3E1DA, dark: 0x2C3036)
    @MainActor static var bubbleAgent: Color { PalmhelmThemeStore.shared.tokens.components == nil ? bubbleAgentBase : PalmhelmThemeStore.shared.tokens.color(\.card2) }
    @MainActor static var codeBlock: Color { PalmhelmThemeStore.shared.tokens.components == nil ? codeBlockBase : PalmhelmThemeStore.shared.tokens.color(\.card) }
    /// 代码块描边：只纸感有，取分隔线色（与 iPhone 同一层级）。
    @MainActor static var codeBorder: Color? { PalmhelmThemeStore.shared.tokens.components == nil ? nil : PalmhelmThemeStore.shared.tokens.separator }
    @MainActor static var frame: Color { PalmhelmThemeStore.shared.tokens.frame }
    @MainActor static var separator: Color { PalmhelmThemeStore.shared.tokens.separator }
    /// 组件度量：nil 表示沿用原写法，只有纸感有值。
    @MainActor static var components: PalmhelmComponentMetrics? { PalmhelmThemeStore.shared.tokens.components }

    /// 刘海固定取深色 token（外壳黑色，不跟系统明暗）。
    @MainActor static var notchTokens: PalmhelmThemeSwatch { PalmhelmThemeTokens.tokens(PalmhelmThemeStore.shared.family).dark }
    // 刘海里的颜色：取当前家族的深色 token（固定，不随系统明暗），ok / warn / bad 取语义色的深色值。
    @MainActor static var notchAccent: Color { Color(hex: notchTokens.accent) }
    @MainActor static var notchOnAccent: Color { Color(hex: notchTokens.onAccent) }
    static var notchBad: Color { Color(hex: PalmhelmSemanticColor.bad.dark) }
    static var notchWarn: Color { Color(hex: PalmhelmSemanticColor.warn.dark) }
}

extension Color {
    init(hex v: UInt32) {
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
    init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let v = isDark ? dark : light
            return NSColor(
                red: CGFloat((v >> 16) & 0xFF) / 255,
                green: CGFloat((v >> 8) & 0xFF) / 255,
                blue: CGFloat(v & 0xFF) / 255,
                alpha: 1
            )
        })
    }
}

/// 卡片是否撑满所在的高度（#32：用量页右栏末卡与行高对齐）。默认关闭，其他页面不变。
private struct CardFillsHeightKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var cardFillsHeight: Bool { get { self[CardFillsHeightKey.self] } set { self[CardFillsHeightKey.self] = newValue } }
}

/// 卡片内边距（默认 12；用量页通过环境改成 16，其他页面不变）。
private struct CardPaddingKey: EnvironmentKey { static let defaultValue: CGFloat = 12 }
extension EnvironmentValues {
    var cardPadding: CGFloat { get { self[CardPaddingKey.self] } set { self[CardPaddingKey.self] = newValue } }
}

struct CardStyle: ViewModifier {
    @Environment(\.cardFillsHeight) private var fillsHeight
    @Environment(\.cardPadding) private var padding
    func body(content: Content) -> some View {
        ThemedCardSurface(radius: 12, content: content
            .padding(padding)
            .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil, alignment: .topLeading))
    }
}

/// 卡片底的主题分支放在小 View 的 body 里：切换主题时 Observation 能可靠地重新求值。
/// nil 时保持原来的圆角填充写法；纸感改用 Kit 的纸感卡片。
struct ThemedCardSurface<Content: View>: View {
    var radius: CGFloat = 14
    let content: Content
    var body: some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        if tokens.components == nil {
            content.background(PalmhelmTheme.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
        } else {
            content.palmhelmPaperCard(tokens: tokens)
        }
    }
}

extension View {
    /// 列表页底与行底：不分支，nil 时等价于系统默认（automatic、清底、不改行底）。
    func palmhelmListSurface() -> some View {
        ThemedListSurface(content: self)
    }
    func palmhelmListRows() -> some View {
        ThemedListRows(content: self)
    }
}

private struct ThemedListSurface<Content: View>: View {
    let content: Content
    var body: some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        content
            .scrollContentBackground(tokens.components == nil ? .automatic : .hidden)
            .background(tokens.components == nil ? Color.clear : tokens.pageBackground)
    }
}

private struct ThemedListRows<Content: View>: View {
    let content: Content
    var body: some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        content.listRowBackground(tokens.components == nil ? nil : tokens.color(\.card))
    }
}

extension View {
    func card() -> some View { modifier(CardStyle()) }
}

extension StatusDot.Kind {
    /// Bridge 的 online：true/false 来自 60 秒内的 Herdr 快照；nil 表示没有新鲜快照，不能当离线。
    static func online(_ v: Bool?) -> Self { v == true ? .ok : v == false ? .off : .warn }
}

struct StatusDot: View {
    enum Kind { case ok, warn, bad, off }
    let kind: Kind
    var body: some View { Circle().fill(color).frame(width: 8, height: 8) }
    static func onlineLabel(_ v: Bool?) -> String { v == true ? String(localized: "在线") : v == false ? String(localized: "离线") : String(localized: "状态未知") }
    private var color: Color {
        switch kind {
        case .ok: PalmhelmTheme.ok
        case .warn: PalmhelmTheme.warn
        case .bad: PalmhelmTheme.bad
        case .off: Color.secondary.opacity(0.4)
        }
    }
}

/// 应用图标（与程序坞同一张：默认 AppIcon，纸感时是运行期换上的 PaperDockIcon）：主窗口品牌位、配对窗口、关于页共用。
struct PalmhelmAppIcon: View {
    var size: CGFloat = 22
    var body: some View {
        _ = PalmhelmThemeStore.shared.family // 建立观察：换主题后随程序坞图标重绘
        return Image(nsImage: NSApplication.shared.applicationIconImage).resizable().interpolation(.high)
            .frame(width: size, height: size).accessibilityHidden(true)
    }
}

/// 主按钮样式：accent 填充 + onAccent 字（不写死白字：深色主题 accent 是浅色，白字对比度不够）。禁用时降低不透明度。
/// 纸感转交 Kit 的纸感按钮；fill / label 有自定义色时（如「确认拒绝」的红色）保留原写法，不能丢掉红色。
struct PalmhelmProminentButtonStyle: ButtonStyle {
    var fill: Color?
    var label: Color?
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size
    @MainActor func makeBody(configuration: Configuration) -> some View {
        let small = size == .small || size == .mini
        PalmhelmProminentFace(configuration: configuration, small: small, fill: fill, label: label, enabled: enabled)
    }
}

/// 读 tokens 的小 View：分支放在 body 里，主题切换时才能被 Observation 跟踪。
private struct PalmhelmProminentFace: View {
    let configuration: ButtonStyleConfiguration
    let small: Bool
    let fill: Color?
    let label: Color?
    let enabled: Bool
    var body: some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        if tokens.components != nil && fill == nil && label == nil {
            PalmhelmPaperButtonStyle(role: .primary, tokens: tokens).makeBody(configuration: configuration)
                .font(small ? .caption.weight(.semibold) : .callout.weight(.semibold))
        } else {
            configuration.label
                .font(small ? .caption.weight(.semibold) : .callout.weight(.semibold))
                .foregroundStyle(label ?? PalmhelmTheme.onAccent)
                .padding(.horizontal, small ? 10 : 14).padding(.vertical, small ? 3 : 5)
                .background(fill ?? PalmhelmTheme.accent, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
                .contentShape(Rectangle())
        }
    }
}

extension ButtonStyle where Self == PalmhelmProminentButtonStyle {
    static var palmhelmProminent: PalmhelmProminentButtonStyle { PalmhelmProminentButtonStyle() }
}

extension View {
    /// 窗口根部的页底：不分支，nil 时等价于原来没有背景（系统窗口底）。
    func palmhelmPageBackground() -> some View {
        modifier(ThemedPageBackground())
    }
}

extension View {
    /// 独立 Window（无 toolbar，ToolbarTintProbe 不生效）的标题栏与窗口底：纸感用页底，其余家族恢复系统默认。
    func palmhelmWindowChrome() -> some View {
        background(ThemedWindowChrome())
    }
}

/// 只有这个叶子视图随主题分支：切主题时在原窗口上改色，不重建内容。
private struct ThemedWindowChrome: View {
    var body: some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        WindowChromeSetter(color: tokens.components == nil ? nil : NSColor(tokens.pageBackground))
    }
}

private struct WindowChromeSetter: NSViewRepresentable {
    let color: NSColor?
    func makeNSView(context: Context) -> ChromeView { ChromeView() }
    func updateNSView(_ view: ChromeView, context: Context) { view.color = color; view.apply() }

    final class ChromeView: NSView {
        var color: NSColor?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); apply() }
        func apply() {
            guard let window else { return }
            window.titlebarAppearsTransparent = color != nil
            window.backgroundColor = color ?? .windowBackgroundColor
        }
    }
}

/// 工具栏底色：只有这个叶子视图随主题分支，切换主题时不重建窗口内容（toolbar 设置会从子视图向上生效）。
struct ToolbarTintProbe: View {
    var body: some View {
        if PalmhelmThemeStore.shared.tokens.components != nil {
            Color.clear.toolbarBackground(PalmhelmTheme.pageBackground, for: .windowToolbar)
        } else {
            Color.clear
        }
    }
}

extension View {
    /// 状态徽章（与 iPhone 同签名）：非纸感保持原写法（字体、前景、内边距、原底色胶囊）；纸感走 Kit 的状态徽章，不带调用处的字体与前景。
    func palmhelmBadge(_ tone: PalmhelmSemanticColor?, h: CGFloat, v: CGFloat, font: Font = .caption2, color: AnyShapeStyle? = nil, fill: Color? = nil) -> some View {
        PalmhelmBadgeView(content: self, tone: tone, h: h, v: v, font: font, color: color, fill: fill)
    }

    /// agent 消息卡：纸感加墨线（frame 色，圆角 cardRadius）；非纸感保持原圆角 12 与原底色，描边为 clear 且 0 宽。
    func palmhelmAgentBubble() -> some View {
        PalmhelmAgentBubbleView(content: self)
    }

    /// 输入框外框：纸感加 6pt 内边距、卡底与墨线（controlRadius）；非纸感 0 内边距、clear 底、0 宽，外观不变。
    func palmhelmComposerFrame() -> some View {
        PalmhelmComposerFrameView(content: self)
    }
}

private struct PalmhelmBadgeView<Content: View>: View {
    let content: Content
    let tone: PalmhelmSemanticColor?
    let h: CGFloat
    let v: CGFloat
    let font: Font
    let color: AnyShapeStyle?
    let fill: Color?
    var body: some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        if tokens.components == nil {
            content.font(font).foregroundStyle(color ?? AnyShapeStyle(.primary))
                .padding(.horizontal, h).padding(.vertical, v)
                .background(fill ?? PalmhelmTheme.card2, in: Capsule())
        } else {
            content.palmhelmStatusBadge(tone, tokens: tokens)
        }
    }
}

private struct PalmhelmAgentBubbleView<Content: View>: View {
    let content: Content
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        let m = tokens.components
        let shape = RoundedRectangle(cornerRadius: m?.cardRadius ?? 12, style: .continuous)
        let width = m.map { contrast == .increased ? $0.borderWidthIncreased : $0.borderWidth } ?? 0
        content.background(PalmhelmTheme.bubbleAgent, in: shape)
            .overlay(shape.strokeBorder(m == nil ? Color.clear : tokens.frame, lineWidth: width))
    }
}

private struct PalmhelmComposerFrameView<Content: View>: View {
    let content: Content
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        let m = tokens.components
        let shape = RoundedRectangle(cornerRadius: m?.controlRadius ?? 0, style: .continuous)
        let width = m.map { contrast == .increased ? $0.borderWidthIncreased : $0.borderWidth } ?? 0
        content.padding(m == nil ? 0 : 6)
            .background(m == nil ? Color.clear : tokens.color(\.card), in: shape)
            .overlay(shape.strokeBorder(m == nil ? Color.clear : tokens.frame, lineWidth: width))
    }
}

private struct ThemedPageBackground: ViewModifier {
    func body(content: Content) -> some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        content.background(tokens.components == nil ? Color.clear : tokens.pageBackground)
    }
}

// MARK: - O1-072 Mac 纸感设计稿（开关、状态胶囊、气泡、分隔线、内嵌框）

extension View {
    /// 纸感开关样式；其余家族保持系统开关。
    func palmhelmToggleStyle() -> some View { toggleStyle(PalmhelmFormToggleStyle()) }

    /// 原来显式写 .switch 的地方用这个：纸感换纸感开关，其余家族仍是 .switch。
    @ViewBuilder func palmhelmSwitchStyle() -> some View {
        if PalmhelmTheme.components != nil { toggleStyle(PaperToggleStyle()) } else { toggleStyle(.switch) }
    }

    /// 会话标题区状态胶囊：纸感 controlRadius 小圆角墨线（card 底）；其余保持系统 quaternary 胶囊。
    func palmhelmHeaderPill() -> some View { PalmhelmHeaderPillView(content: self) }

    /// 我的气泡：底 bubbleMe；纸感加墨线（cardRadius）；非纸感保持调用处原圆角 radius，描边 0 宽。
    func palmhelmMeBubble(radius: CGFloat) -> some View { PalmhelmMeBubbleView(content: self, radius: radius) }

    /// 内嵌底框（命令预览、起因 / 改动、计划正文、提示条）：纸感 cardRadius + 墨线；其余保持调用处的 fill 与原圆角 radius，描边 0 宽。
    func palmhelmInsetBox(_ fill: Color, radius: CGFloat = 10) -> some View { PalmhelmInsetBoxView(content: self, fill: fill, radius: radius) }
}

/// Mac 纸感开关：整行可点；轨道与方钮随 controlSize（small / mini 为 32×18、钮 14；其余 40×24、钮 18）；
/// labelsVisibility 为 hidden 时只画轨道；禁用 0.4；减弱动态效果时不做动画。
/// 读屏用系统 .switch 的表示（避免在自定义样式里再造开关）。
struct PaperToggleStyle: ToggleStyle {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlSize) private var controlSize
    @Environment(\.labelsVisibility) private var labelsVisibility

    func makeBody(configuration: Configuration) -> some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        let m = tokens.components ?? .standard
        let width = contrast == .increased ? m.borderWidthIncreased : m.borderWidth
        let track = RoundedRectangle(cornerRadius: m.controlRadius, style: .continuous)
        let knob = RoundedRectangle(cornerRadius: m.badgeRadius, style: .continuous)
        let small = controlSize == .small || controlSize == .mini
        let trackW: CGFloat = small ? 32 : 40
        let trackH: CGFloat = small ? 18 : 24
        let knobD: CGFloat = small ? 14 : 18
        let on = configuration.isOn
        Button {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { configuration.isOn.toggle() }
        } label: {
            HStack(spacing: 12) {
                if labelsVisibility != .hidden {
                    configuration.label.frame(maxWidth: .infinity, alignment: .leading)
                }
                ZStack {
                    track.fill(on ? tokens.color(\.accent) : tokens.color(\.card2))
                        .overlay(track.strokeBorder(tokens.frame, lineWidth: width))
                    knob.fill(tokens.color(\.card))
                        .overlay(knob.strokeBorder(tokens.frame, lineWidth: width))
                        .frame(width: knobD, height: knobD)
                        .padding(.horizontal, 3)
                        .frame(width: trackW, height: trackH, alignment: on ? .trailing : .leading)
                }
                .frame(width: trackW, height: trackH)
                .fixedSize()
            }
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch) }
    }
}

private struct PalmhelmHeaderPillView<Content: View>: View {
    let content: Content
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        if let m = PalmhelmThemeStore.shared.tokens.components {
            let shape = RoundedRectangle(cornerRadius: m.controlRadius, style: .continuous)
            content.background(PalmhelmTheme.card, in: shape)
                .overlay(shape.strokeBorder(PalmhelmTheme.frame, lineWidth: contrast == .increased ? m.borderWidthIncreased : m.borderWidth))
        } else {
            content.background(.quaternary.opacity(0.6), in: Capsule())
        }
    }
}

private struct PalmhelmMeBubbleView<Content: View>: View {
    let content: Content
    let radius: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        let m = tokens.components
        let shape = RoundedRectangle(cornerRadius: m?.cardRadius ?? radius, style: .continuous)
        let width = m.map { contrast == .increased ? $0.borderWidthIncreased : $0.borderWidth } ?? 0
        content.background(PalmhelmTheme.bubbleMe, in: shape)
            .overlay(shape.strokeBorder(m == nil ? Color.clear : tokens.frame, lineWidth: width))
    }
}

private struct PalmhelmInsetBoxView<Content: View>: View {
    let content: Content
    let fill: Color
    let radius: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        let m = tokens.components
        let box = RoundedRectangle(cornerRadius: m?.cardRadius ?? radius)
        content.background(fill, in: box)
            .overlay(box.strokeBorder(m == nil ? Color.clear : tokens.frame, lineWidth: m.map { contrast == .increased ? $0.borderWidthIncreased : $0.borderWidth } ?? 0))
    }
}

/// 纸感墨线分隔线（替换 Divider）：纸感为 frame 色矩形（增强对比度加粗）；其余保持系统 Divider。
struct PaperDivider: View {
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        if let m = tokens.components {
            Rectangle().fill(tokens.frame).frame(height: contrast == .increased ? m.borderWidthIncreased : m.borderWidth)
        } else {
            Divider()
        }
    }
}


/// Form 内开关的统一入口：分支只在 makeBody 内，主题切换不改变子树结构（O1-077 M1）。非纸感回落为 .automatic，与原先 Form 默认一致。
private struct PalmhelmFormToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        if tokens.components != nil {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(PaperToggleStyle())
        } else {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.automatic)
        }
    }
}
