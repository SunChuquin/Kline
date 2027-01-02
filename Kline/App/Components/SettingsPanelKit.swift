//
//  SettingsPanelKit.swift
//  Kline
//
//  通用设置面板构建块：Header / 分组标题 / 分组卡片 / 行间分隔线 / 选择行 / 开关行 /
//  跳转行 / 状态行 / 提示行 / 信息横幅 / 内容面板卡片。
//  为任意设置/表单页面提供统一视觉规格的可调 metrics 构建块。
//

import SwiftUI

// MARK: - 面板顶部 Header（左「完成」/ 中标题 / 底部分隔线）

struct SettingsPanelHeader: View {
    let title: String
    var closeTitle: String = "完成"
    var height: CGFloat = 64
    let onClose: () -> Void

    var body: some View {
        ZStack {
            Text(title)
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
                .frame(maxWidth: .infinity, alignment: .center)
            HStack {
                Button(action: onClose) {
                    Text(closeTitle)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(AppColors.accent)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
            }
            .padding(.horizontal, 22)
        }
        .frame(height: height)
        .background(AppColors.pageBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5)
        }
    }
}

// MARK: - 分组标题

struct SettingsSectionTitle: View {
    let title: String
    var fontSize: CGFloat = 13
    var fontWeight: Font.Weight = .semibold
    var color: Color = AppColors.textSecondary
    var horizontalPadding: CGFloat = 0
    var topPadding: CGFloat = 0
    var bottomPadding: CGFloat = 0

    init(_ title: String,
         fontSize: CGFloat = 13,
         fontWeight: Font.Weight = .semibold,
         color: Color = AppColors.textSecondary,
         horizontalPadding: CGFloat = 0,
         topPadding: CGFloat = 0,
         bottomPadding: CGFloat = 0) {
        self.title = title
        self.fontSize = fontSize
        self.fontWeight = fontWeight
        self.color = color
        self.horizontalPadding = horizontalPadding
        self.topPadding = topPadding
        self.bottomPadding = bottomPadding
    }

    var body: some View {
        Text(title)
            .font(.system(size: fontSize, weight: fontWeight))
            .foregroundColor(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, horizontalPadding)
            .padding(.top, topPadding)
            .padding(.bottom, bottomPadding)
    }
}

// MARK: - 分组卡片

/// 设置分组卡片：可选标题 + 卡片内容（背景 / 圆角 / 外间距可配置）。
struct SettingsGroupCard<Content: View>: View {
    var title: String? = nil
    var titleFontSize: CGFloat = 13
    var titleWeight: Font.Weight = .semibold
    var titleColor: Color = AppColors.textSecondary
    var titleSpacing: CGFloat = 6
    var cornerRadius: CGFloat = 12
    var background: Color = AppColors.cardBackground
    var outerHorizontalPadding: CGFloat = 0
    var contentHorizontalPadding: CGFloat = 0
    var spacing: CGFloat = 0
    private let content: Content

    init(title: String? = nil,
         titleFontSize: CGFloat = 13,
         titleWeight: Font.Weight = .semibold,
         titleColor: Color = AppColors.textSecondary,
         titleSpacing: CGFloat = 6,
         cornerRadius: CGFloat = 12,
         background: Color = AppColors.cardBackground,
         outerHorizontalPadding: CGFloat = 0,
         contentHorizontalPadding: CGFloat = 0,
         spacing: CGFloat = 0,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.titleFontSize = titleFontSize
        self.titleWeight = titleWeight
        self.titleColor = titleColor
        self.titleSpacing = titleSpacing
        self.cornerRadius = cornerRadius
        self.background = background
        self.outerHorizontalPadding = outerHorizontalPadding
        self.contentHorizontalPadding = contentHorizontalPadding
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: title == nil ? 0 : titleSpacing) {
            if let title = title {
                Text(title)
                    .font(.system(size: titleFontSize, weight: titleWeight))
                    .foregroundColor(titleColor)
            }
            VStack(alignment: .leading, spacing: spacing) {
                content
            }
            .padding(.horizontal, contentHorizontalPadding)
            .cardSurface(background: background, cornerRadius: cornerRadius)
        }
        .padding(.horizontal, outerHorizontalPadding)
    }
}

// MARK: - 内容面板卡片（标题 + 内边距内容卡）

/// 内容面板卡片：标题 13pt semibold + 圆角卡片，内容自带内边距。
struct ContentPanelCard<Content: View>: View {
    let title: String
    var contentSpacing: CGFloat = 10
    var contentPadding: CGFloat = 12
    var cornerRadius: CGFloat = 12
    private let content: Content

    init(_ title: String,
         contentSpacing: CGFloat = 10,
         contentPadding: CGFloat = 12,
         cornerRadius: CGFloat = 12,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.contentSpacing = contentSpacing
        self.contentPadding = contentPadding
        self.cornerRadius = cornerRadius
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
            VStack(alignment: .leading, spacing: contentSpacing) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(contentPadding)
            .cardSurface(cornerRadius: cornerRadius)
        }
    }
}

// MARK: - 通用设置行容器

/// 设置行容器：统一左右内边距与最小行高。
struct SettingsRowContainer<Content: View>: View {
    var horizontalPadding: CGFloat = 16
    var minHeight: CGFloat = 48
    private let content: Content

    init(horizontalPadding: CGFloat = 16,
         minHeight: CGFloat = 48,
         @ViewBuilder content: () -> Content) {
        self.horizontalPadding = horizontalPadding
        self.minHeight = minHeight
        self.content = content()
    }

    var body: some View {
        content
            .padding(.horizontal, horizontalPadding)
            .frame(minHeight: minHeight)
    }
}

/// 设置控件行：左标题 + 右控件（如主题 / 布局下拉按钮）。
struct SettingsControlRow<Content: View>: View {
    let title: String
    var titleFontSize: CGFloat = 16
    var minHeight: CGFloat = 36
    private let trailing: Content

    init(title: String,
         titleFontSize: CGFloat = 16,
         minHeight: CGFloat = 36,
         @ViewBuilder trailing: () -> Content) {
        self.title = title
        self.titleFontSize = titleFontSize
        self.minHeight = minHeight
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: titleFontSize))
            Spacer(minLength: 12)
            trailing
        }
        .frame(minHeight: minHeight)
    }
}

// MARK: - 行间分隔线

struct SettingsInsetDivider: View {
    var leadingInset: CGFloat = 16
    var usesSystemDivider: Bool = false

    var body: some View {
        Group {
            if usesSystemDivider {
                Divider()
            } else {
                Rectangle()
                    .fill(AppColors.separator)
                    .frame(height: 0.5)
            }
        }
        .padding(.leading, leadingInset)
    }
}

// MARK: - 选择行

struct SettingsSelectionRow: View {
    let title: String
    let value: String
    var minHeight: CGFloat = 64
    var horizontalPadding: CGFloat = 20
    var titleFontSize: CGFloat = 17
    var valueFontSize: CGFloat = 15
    var chevronSize: CGFloat = 12
    var accessibilityIdentifier: String? = nil
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: titleFontSize))
                    .foregroundColor(AppColors.textPrimary)
                Spacer(minLength: 12)
                Text(value)
                    .font(.system(size: valueFontSize))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                Image(systemName: "chevron.right")
                    .font(.system(size: chevronSize, weight: .semibold))
                    .foregroundColor(AppColors.textTertiary)
            }
            .padding(.horizontal, horizontalPadding)
            .frame(minHeight: minHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(accessibilityIdentifier ?? "")
    }
}

// MARK: - 数字输入行

/// 数字输入行：左标题 + 右侧编辑框。点击弹出系统数字键盘，仅允许输入数字（过滤非数字字符）；
/// 输入合法值即时提交，结束编辑时钳制到允许范围并把非法/空值还原为当前配置值。
struct SettingsNumberFieldRow: View {
    let title: String
    let value: Int
    var range: ClosedRange<Int> = 1...9999
    var minHeight: CGFloat = 64
    var horizontalPadding: CGFloat = 20
    var titleFontSize: CGFloat = 17
    var accessibilityIdentifier: String? = nil
    let onCommit: (Int) -> Void

    @State private var text: String
    @FocusState private var focused: Bool

    init(title: String,
         value: Int,
         range: ClosedRange<Int> = 1...9999,
         minHeight: CGFloat = 64,
         horizontalPadding: CGFloat = 20,
         titleFontSize: CGFloat = 17,
         accessibilityIdentifier: String? = nil,
         onCommit: @escaping (Int) -> Void) {
        self.title = title
        self.value = value
        self.range = range
        self.minHeight = minHeight
        self.horizontalPadding = horizontalPadding
        self.titleFontSize = titleFontSize
        self.accessibilityIdentifier = accessibilityIdentifier
        self.onCommit = onCommit
        self._text = State(initialValue: "\(value)")
        self._focused = FocusState()
    }

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: titleFontSize))
                .foregroundColor(AppColors.textPrimary)
            Spacer(minLength: 12)
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .font(.system(size: 15, weight: .medium, design: .monospaced))
                .foregroundColor(AppColors.textPrimary)
                .frame(width: 72)
                .padding(.horizontal, 10)
                .frame(height: 36)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(AppColors.cardHoverBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(focused ? AppColors.accent : Color.clear, lineWidth: 1.2)
                )
                .focused($focused)
                .onChange(of: text) { newValue in
                    // 仅保留数字字符（0-9）
                    let filtered = String(newValue.filter { "0123456789".contains($0) })
                    if filtered != newValue {
                        text = filtered
                        return
                    }
                    // 输入到合法范围内的完整数字即时提交；中间状态（如只输入了首位）等待继续输入
                    if let n = Int(filtered), range.contains(n) {
                        onCommit(n)
                    }
                }
                .onChange(of: focused) { isFocused in
                    if !isFocused { commit() }
                }
                .onSubmit { commit() }
                .onChange(of: value) { newValue in
                    // 配置值被外部改动（非本次输入提交）时同步回显；编辑中不打断用户输入
                    if !focused { text = "\(newValue)" }
                }
                .onAppear {
                    if !focused { text = "\(value)" }
                }
                .accessibilityIdentifier(accessibilityIdentifier ?? "")
        }
        .padding(.horizontal, horizontalPadding)
        .frame(minHeight: minHeight)
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { focused = true })
    }

    /// 结束编辑：解析数字并钳制到允许范围；空值或非法内容回退为当前配置值
    private func commit() {
        if let n = Int(text) {
            let clamped = min(max(n, range.lowerBound), range.upperBound)
            onCommit(clamped)
            text = "\(clamped)"
        } else {
            text = "\(value)"
        }
    }
}

// MARK: - 开关行

struct SettingsToggleRow: View {
    let title: String
    let subtitle: String
    @Binding var isOn: Bool
    var minHeight: CGFloat = 74
    var horizontalPadding: CGFloat = 20
    var verticalPadding: CGFloat = 14
    var titleFontSize: CGFloat = 17
    var subtitleFontSize: CGFloat = 13
    var accessibilityIdentifier: String? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: titleFontSize))
                    .foregroundColor(AppColors.textPrimary)
                Text(subtitle)
                    .font(.system(size: subtitleFontSize))
                    .foregroundColor(AppColors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Toggle("", isOn: $isOn.animation())
                .labelsHidden()
                .tint(AppColors.accent)
                .accessibilityIdentifier(accessibilityIdentifier ?? "")
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .frame(minHeight: minHeight)
    }
}

// MARK: - 跳转行

struct SettingsLinkRow: View {
    let title: String
    var identifier: String? = nil
    var minHeight: CGFloat = 48
    var horizontalPadding: CGFloat = 16
    var titleFontSize: CGFloat = 16
    var chevronSize: CGFloat = 14
    let action: () -> Void

    var body: some View {
        if let identifier = identifier {
            button.accessibilityIdentifier(identifier)
        } else {
            button
        }
    }

    private var button: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.system(size: titleFontSize))
                    .foregroundColor(AppColors.textPrimary)
                Spacer(minLength: 12)
                Image(systemName: "chevron.right")
                    .font(.system(size: chevronSize, weight: .semibold))
                    .foregroundColor(AppColors.textTertiary)
            }
            .padding(.horizontal, horizontalPadding)
            .frame(minHeight: minHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 状态行

/// 设置状态行：标题 + 右侧固定 24×24 图标位。
struct SettingsStatusRow<Icon: View>: View {
    let title: String
    var enabled: Bool = true
    var titleFontSize: CGFloat = 16
    var height: CGFloat = 48
    var horizontalPadding: CGFloat = 16
    let action: () -> Void
    private let icon: Icon

    init(title: String,
         enabled: Bool = true,
         titleFontSize: CGFloat = 16,
         height: CGFloat = 48,
         horizontalPadding: CGFloat = 16,
         action: @escaping () -> Void,
         @ViewBuilder icon: () -> Icon) {
        self.title = title
        self.enabled = enabled
        self.titleFontSize = titleFontSize
        self.height = height
        self.horizontalPadding = horizontalPadding
        self.action = action
        self.icon = icon()
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.system(size: titleFontSize))
                Spacer(minLength: 12)
                icon
                    .frame(width: 24, height: 24)
            }
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

// MARK: - 提示行 / 信息横幅

/// 表单提示行：info 图标 + 11pt 次要文字。
struct SettingsHintRow: View {
    let text: String
    var verticalPadding: CGFloat = 7

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "info.circle")
                .font(.system(size: 10))
                .foregroundColor(AppColors.textTertiary)
            Text(text)
                .font(.system(size: 11))
                .foregroundColor(AppColors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, verticalPadding)
    }
}

/// 信息横幅：纯文字 + 卡片底。
struct InfoBanner: View {
    let text: String
    var fontSize: CGFloat = 11
    var color: Color = AppColors.textTertiary
    var horizontalPadding: CGFloat = 10
    var verticalPadding: CGFloat = 8
    var cornerRadius: CGFloat = 8
    var background: Color = AppColors.cardBackground

    var body: some View {
        Text(text)
            .font(.system(size: fontSize))
            .foregroundColor(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background(background)
            .cornerRadius(cornerRadius)
    }
}
