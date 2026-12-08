import SwiftUI

/// 自绘分段控件（顶部「会话｜用量」与侧栏「收件箱｜空间」共用）。
/// 为什么不用原生 .segmented Picker：切换时 NSSegmentedControl 整体重绘导致抖动。这里外框与文字几何固定（每段等宽、文字不随选中变粗），
/// 只有「选中底」这一层在移动，并且动画只挂在这一层上，内容与周围布局不参与动画；减弱动态效果时选中底直接跳变。
struct PalmhelmSegmented<Value: Hashable>: View {
    let options: [(value: Value, label: String)]
    @Binding var selection: Value
    var segmentWidth: CGFloat?        // nil = 撑满父视图、等分
    var height: CGFloat = 28
    var disabledValues: Set<Value> = []  // 单段禁用：变淡、不可点、方向键不落到禁用段、读屏读「不可用」
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focused: Bool

    private var index: Int { options.firstIndex { $0.value == selection } ?? 0 }

    var body: some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        let m = tokens.components
        GeometryReader { g in
            let w = segmentWidth ?? g.size.width / CGFloat(max(options.count, 1))
            ZStack(alignment: .leading) {
                // 选中底：唯一会动的层
                SegmentedIndicator(width: w - 4, height: height)
                    .offset(x: SegmentedRules.indicatorOffset(index: index, segmentWidth: w) + 2)
                    .animation(SegmentedRules.animates(reduceMotion: reduceMotion) ? .easeOut(duration: 0.14) : nil, value: selection)
                HStack(spacing: 0) {
                    ForEach(Array(options.enumerated()), id: \.offset) { _, o in
                        let off = disabledValues.contains(o.value)
                        Button { selection = o.value } label: {
                            Text(o.label).font(.callout.weight(.medium)) // 字重固定：选中不换粗，文字几何不变
                                .lineLimit(1).minimumScaleFactor(0.85)
                                .foregroundStyle(o.value == selection ? selectedText : PalmhelmTheme.secondaryColorText)
                                .frame(width: w, height: height)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(off)
                        .accessibilityLabel(off ? String(localized: "\(o.label)，不可用") : o.label)
                        .accessibilityAddTraits(o.value == selection ? [.isButton, .isSelected] : .isButton)
                    }
                }
                // 纸感：文字上移半个落影，使选中段文字在浮起的键内上下居中；非纸感 0
                .offset(y: m.map { -$0.shadowOffset / 2 } ?? 0)
                .transaction { $0.animation = nil } // 内容层不参与动画
            }
            .frame(width: g.size.width, height: height, alignment: .leading)
            .background(PalmhelmTheme.card2, in: RoundedRectangle(cornerRadius: m?.cardRadius ?? 8, style: .continuous))
            // 键盘聚焦环：画在和外框同一个圆角矩形上（系统自带的直角焦点环已关掉）
            .overlay(SegmentedChrome(focused: focused))
            .opacity(m != nil && !isEnabled ? 0.4 : 1) // 纸感禁用整体 0.4；非纸感不变
        }
        .frame(width: segmentWidth.map { $0 * CGFloat(options.count) }, height: height)
        .focusable(true, interactions: SegmentedRules.focusInteractions) // 只在键盘导航时可聚焦：点击 / 启动不抢焦点
        .focusEffectDisabled() // 去掉系统直角焦点环
        .focused($focused)
        .onMoveCommand { dir in // 键盘：聚焦后左右方向键换段
            let delta = dir == .left ? -1 : dir == .right ? 1 : 0
            guard delta != 0 else { return }
            let target = options[SegmentedRules.moved(from: index, count: options.count, by: delta)].value
            guard !disabledValues.contains(target) else { return }
            selection = target
        }
        .accessibilityElement(children: .contain)
    }

    /// 选中文字：纸感用 primaryText（黄底上强调色对比不足）；非纸感保持 Color.primary。
    private var selectedText: AnyShapeStyle {
        PalmhelmThemeStore.shared.tokens.components == nil ? AnyShapeStyle(Color.primary) : PalmhelmThemeStore.shared.tokens.primaryText
    }
}

/// 原生 .segmented Picker 的替身：纸感走 PalmhelmSegmented，其余家族保持原 Picker 写法不变。
/// 分支放在 body 里，主题切换时才能被观察跟踪。调用方的修饰符（frame/disabled/help 等）照常作用于这个视图。
struct PalmhelmSegmentedPicker<Value: Hashable>: View {
    let title: String
    let options: [(value: Value, label: String)]
    @Binding var selection: Value
    var segmentWidth: CGFloat?

    var body: some View {
        if PalmhelmThemeStore.shared.tokens.components != nil {
            LabeledContent(title) {
                PalmhelmSegmented(options: options, selection: $selection, segmentWidth: segmentWidth)
            }
            .accessibilityLabel(title)
        } else {
            Picker(title, selection: $selection) {
                ForEach(Array(options.enumerated()), id: \.offset) { _, o in Text(o.label).tag(o.value) }
            }
            .pickerStyle(.segmented)
        }
    }
}

/// 选中底。非纸感保持原写法（6 圆角、card、轻阴影，尺寸 w × (height-4)）；纸感为 accentSoft 小圆角墨线 + 向下落影，
/// 面层高 height-4-落影，顶距 2，落影随面层偏移。分支放在小 View 的 body 里，主题切换时才能被观察跟踪。
private struct SegmentedIndicator: View {
    let width: CGFloat
    let height: CGFloat
    var body: some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        if let m = tokens.components {
            let shape = RoundedRectangle(cornerRadius: m.controlRadius, style: .continuous)
            let faceHeight = height - 4 - m.shadowOffset
            ZStack(alignment: .top) {
                shape.fill(tokens.frame).frame(width: width, height: faceHeight).offset(y: m.shadowOffset) // 落影
                shape.fill(tokens.color(\.accentSoft)).frame(width: width, height: faceHeight) // 选中面不再描边：外框只留轨道一圈墨线
            }
            .padding(.top, 2)
            .frame(width: width, height: height, alignment: .top)
        } else {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(PalmhelmTheme.card)
                .shadow(color: .black.opacity(0.12), radius: 1, y: 0.5)
                .frame(width: width, height: height - 4)
        }
    }
}

/// 外框的描边与焦点环：纸感时描边画在外框内，焦点环外扩 3，两者不重叠（A1：焦点环与内边框分开）。
/// nil 时保持原来的焦点环写法。分支放在小 View 的 body 里，主题切换时才能被观察跟踪。
private struct SegmentedChrome: View {
    let focused: Bool
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        let tokens = PalmhelmThemeStore.shared.tokens
        if let m = tokens.components {
            let r = m.cardRadius
            ZStack {
                RoundedRectangle(cornerRadius: r, style: .continuous)
                    .strokeBorder(tokens.frame, lineWidth: contrast == .increased ? m.borderWidthIncreased : m.borderWidth)
                RoundedRectangle(cornerRadius: r + 3, style: .continuous).stroke(PalmhelmTheme.accent, lineWidth: focused ? 2 : 0).padding(-3)
            }
        } else {
            RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(PalmhelmTheme.accent, lineWidth: focused ? 2 : 0)
        }
    }
}
