//
//  Chips.swift
//  Kline
//
//  通用 Chip / 状态 Tag：可选中筛选芯片与只读状态徽标。
//  条件单/模拟/快捷面板的领域标签以 StatusBadge 为视觉内核薄包装。
//

import SwiftUI

// MARK: - 可选中 Chip

struct SelectableChip: View {
    enum Style {
        /// 胶囊：选中蓝底白字，未选中中性底（训练设置）
        case capsule
        /// 圆角 8：选中蓝底白字，未选中中性底（策略公式）
        case rounded
        /// 搜索筛选：胶囊大圆角，44pt 命中区（搜索页）
        case search
        /// 紧凑：11pt 小圆角（公式编辑器）
        case compact
        /// 筛选：圆角 6 + 选中描边/浅蓝底（模拟日志模块筛选）
        case filter
    }

    let title: String
    let isSelected: Bool
    var style: Style = .capsule
    var fontSize: CGFloat? = nil
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            chipLabel
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var chipLabel: some View {
        switch style {
        case .capsule:
            Text(title)
                .font(.system(size: fontSize ?? 13, weight: isSelected ? .semibold : .regular))
                .foregroundColor(isSelected ? .white : AppColors.textPrimary)
                .padding(.horizontal, 14)
                .frame(height: 32)
                .background(isSelected ? AppColors.accent : AppColors.pageBackground)
                .clipShape(Capsule())
        case .rounded:
            Text(title)
                .font(.system(size: fontSize ?? 12.5, weight: isSelected ? .semibold : .regular))
                .foregroundColor(isSelected ? .white : AppColors.textPrimary)
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(isSelected ? AppColors.accent : Color(uiColor: .systemGray6))
                .cornerRadius(8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        case .search:
            Text(title)
                .font(.system(size: fontSize ?? 17))
                .foregroundColor(isSelected ? .white : AppColors.textPrimary)
                .padding(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                .background(isSelected ? AppColors.accent : AppColors.cardHoverBackground)
                .cornerRadius(20)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        case .compact:
            Text(title)
                .font(.system(size: fontSize ?? 11))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundColor(isSelected ? .white : AppColors.textPrimary)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(isSelected ? AppColors.accent : Color(uiColor: .systemGray6))
                .cornerRadius(6)
        case .filter:
            Text(title)
                .font(.system(size: fontSize ?? 12, weight: isSelected ? .semibold : .regular))
                .foregroundColor(isSelected ? AppColors.accent : AppColors.textSecondary)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? AppColors.accent.opacity(0.08) : AppColors.cardBackground))
                .overlay(RoundedRectangle(cornerRadius: 6)
                    .stroke(isSelected ? AppColors.accent : AppColors.separator,
                            lineWidth: isSelected ? 1 : 0.5))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
    }
}

// MARK: - 只读状态徽标

struct StatusBadge: View {
    let text: String
    var foreground: Color
    var background: Color
    var fontSize: CGFloat = 10.5
    var fontWeight: Font.Weight = .bold
    var width: CGFloat? = nil
    var height: CGFloat = 17
    var horizontalPadding: CGFloat = 0
    var cornerRadius: CGFloat = 4

    var body: some View {
        Text(text)
            .font(.system(size: fontSize, weight: fontWeight))
            .foregroundColor(foreground)
            .lineLimit(1)
            .padding(.horizontal, horizontalPadding)
            .frame(width: width, height: height)
            .background(RoundedRectangle(cornerRadius: cornerRadius).fill(background))
    }
}
