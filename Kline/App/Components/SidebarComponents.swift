//
//  SidebarComponents.swift
//  Kline
//
//  通用侧栏骨架与行组件：固定宽侧栏容器、侧栏分区标题、可选侧栏行、紧凑态抽屉锚点。
//  覆盖个人中心 / K 线设置 / 行情分类 / 自选分组 / 模拟账户等侧栏实现。
//

import SwiftUI

// MARK: - 固定宽侧栏容器

/// 固定宽侧栏：垂直滚动内容 + 背景色。
struct PageSidebar<Content: View>: View {
    let width: CGFloat
    var background: Color = AppColors.cardBackground
    var showsIndicators: Bool = false
    private let content: Content

    init(width: CGFloat,
         background: Color = AppColors.cardBackground,
         showsIndicators: Bool = false,
         @ViewBuilder content: () -> Content) {
        self.width = width
        self.background = background
        self.showsIndicators = showsIndicators
        self.content = content()
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: showsIndicators) {
            content
        }
        .frame(width: width)
        .background(background)
    }
}

// MARK: - 侧栏分区标题

struct SidebarSectionLabel: View {
    let text: String
    var horizontalPadding: CGFloat = 14
    var topPadding: CGFloat = 0
    var bottomPadding: CGFloat = 5
    var fontSize: CGFloat = 10.5
    var color: Color = AppColors.textSecondary

    var body: some View {
        Text(text)
            .font(.system(size: fontSize, weight: .semibold))
            .foregroundColor(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, horizontalPadding)
            .padding(.top, topPadding)
            .padding(.bottom, bottomPadding)
    }
}

// MARK: - 侧栏行

/// 侧栏可选行：图标 + 标题 + 可选尾部角标；选中态强调色文字/图标 + 选中底色。
struct SidebarRow: View {
    let icon: String
    let title: String
    let isSelected: Bool
    var badge: String? = nil
    var height: CGFloat = 44
    var horizontalPadding: CGFloat = 10
    var cornerRadius: CGFloat = 10
    var spacing: CGFloat = 10
    var iconSize: CGFloat = 16
    var iconWeight: Font.Weight = .medium
    var iconWidth: CGFloat = 22
    var fontSize: CGFloat = 14
    var unselectedWeight: Font.Weight = .regular
    var selectedWeight: Font.Weight = .semibold
    var selectedBackground: Color = AppColors.selectedBackground
    var unselectedBackground: Color = Color.clear
    var selectedTitleColor: Color = AppColors.accent
    var unselectedTitleColor: Color = AppColors.textPrimary
    var selectedIconColor: Color = AppColors.accent
    var unselectedIconColor: Color = AppColors.textSecondary
    var badgeColor: Color = AppColors.textSecondary
    var badgeFontSize: CGFloat = 11.5
    var badgeMonospaced: Bool = false
    var minimumScaleFactor: CGFloat? = nil
    var accessibilityIdentifier: String? = nil
    /// nil = 仅输出视觉行（由外层统一挂 Button / onTapGesture）
    var action: (() -> Void)? = nil

    var body: some View {
        if let action = action {
            button(action: action)
        } else {
            identifiedContent(rowContent)
        }
    }

    private func button(action: @escaping () -> Void) -> some View {
        identifiedContent(
            Button(action: action) {
                rowContent
            }
            .buttonStyle(.plain)
        )
    }

    @ViewBuilder
    private func identifiedContent<Content: View>(_ content: Content) -> some View {
        if let accessibilityIdentifier = accessibilityIdentifier {
            content.accessibilityIdentifier(accessibilityIdentifier)
        } else {
            content
        }
    }

    private var rowContent: some View {
        HStack(spacing: spacing) {
            Image(systemName: icon)
                .font(.system(size: iconSize, weight: iconWeight))
                .foregroundColor(isSelected ? selectedIconColor : unselectedIconColor)
                .frame(width: iconWidth)
            titleText
            Spacer(minLength: 0)
            if let badge = badge {
                Text(badge)
                    .font(.system(size: badgeFontSize, weight: .regular, design: badgeMonospaced ? .monospaced : .default))
                    .foregroundColor(badgeColor)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, horizontalPadding)
        .frame(height: height)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(isSelected ? selectedBackground : unselectedBackground)
        )
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var titleText: some View {
        if let scale = minimumScaleFactor {
            Text(title)
                .font(.system(size: fontSize, weight: isSelected ? selectedWeight : unselectedWeight))
                .foregroundColor(isSelected ? selectedTitleColor : unselectedTitleColor)
                .lineLimit(1)
                .minimumScaleFactor(scale)
        } else {
            Text(title)
                .font(.system(size: fontSize, weight: isSelected ? selectedWeight : unselectedWeight))
                .foregroundColor(isSelected ? selectedTitleColor : unselectedTitleColor)
                .lineLimit(1)
        }
    }
}

// MARK: - 紧凑态抽屉锚点

/// 紧凑态抽屉入口：侧栏图标 + 当前项标题 + 下拉箭头。
/// usesButton = true 时整组作为 Button；false 时用 onTapGesture（保留内部 Text 的 staticText 查询）。
struct CompactDrawerAnchor: View {
    let title: String
    var titleColor: Color = AppColors.textPrimary
    var spacing: CGFloat = 4
    var titleAccessibilityIdentifier: String? = nil
    var accessibilityIdentifier: String? = nil
    var usesButton: Bool = true
    let action: () -> Void

    var body: some View {
        Group {
            if usesButton {
                if let accessibilityIdentifier = accessibilityIdentifier {
                    Button(action: action) {
                        label
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(accessibilityIdentifier)
                } else {
                    Button(action: action) {
                        label
                    }
                    .buttonStyle(.plain)
                }
            } else {
                label
                    .contentShape(Rectangle())
                    .onTapGesture { action() }
            }
        }
        .layoutPriority(-1)
    }

    private var label: some View {
        HStack(spacing: spacing) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(AppColors.textSecondary)
            if let titleAccessibilityIdentifier = titleAccessibilityIdentifier {
                Text(title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(titleColor)
                    .lineLimit(1)
                    .accessibilityIdentifier(titleAccessibilityIdentifier)
            } else {
                Text(title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(titleColor)
                    .lineLimit(1)
            }
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(AppColors.textSecondary)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}
