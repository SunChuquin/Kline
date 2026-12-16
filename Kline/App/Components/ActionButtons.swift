//
//  ActionButtons.swift
//  Kline
//
//  通用按钮样式族：弹窗底部动作按钮、全宽主按钮、行内描边按钮、卡片式动作按钮。
//  页面只传文案 / 样式参数 / 动作，不再各自复写 padding、圆角与命中区。
//

import SwiftUI

// MARK: - 文字动作按钮（弹窗「完成 / 取消」等）

/// 弹窗底部文字动作按钮（默认「完成」样式：15pt semibold、强调色、全宽）。
struct DoneActionButton: View {
    var title: String = "完成"
    var fontSize: CGFloat = 15
    var fontWeight: Font.Weight = .semibold
    var color: Color = AppColors.accent
    /// nil = 使用上下 11pt 内边距；非 nil = 固定高度
    var height: CGFloat? = nil
    var minHeight: CGFloat? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: fontSize, weight: fontWeight))
                .foregroundColor(color)
                .frame(maxWidth: .infinity)
                .padding(.vertical, height == nil ? 11 : 0)
                .frame(height: height)
                .frame(minHeight: minHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 全宽主按钮

/// 全宽主按钮：强调色填充，禁用时切成次级文字色 + 卡片悬停底。
struct PrimaryActionButton: View {
    let title: String
    var isEnabled: Bool = true
    var height: CGFloat = 44
    var cornerRadius: CGFloat = 12
    var fontSize: CGFloat = 15
    var fontWeight: Font.Weight = .semibold
    var accessibilityIdentifier: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: fontSize, weight: fontWeight))
                .foregroundColor(isEnabled ? Color.white : AppColors.textSecondary)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .background(isEnabled ? AppColors.accent : AppColors.cardHoverBackground)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityIdentifier(accessibilityIdentifier ?? "")
    }
}

// MARK: - 行内描边小按钮

/// 行内描边小按钮（「买 / 卖 / 撤单 / 改价」等）。
struct OutlineInlineButton: View {
    let title: String
    var tint: Color = AppColors.accent
    var fontSize: CGFloat = 11
    var fontWeight: Font.Weight = .medium
    /// 宽度：nil = 按 horizontalPadding 自适应；非 nil = 固定宽
    var width: CGFloat? = nil
    var horizontalPadding: CGFloat = 8
    var height: CGFloat = 22
    var cornerRadius: CGFloat = 6
    var strokeOpacity: Double = 1
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: fontSize, weight: fontWeight))
                .foregroundColor(tint)
                .lineLimit(1)
                .padding(.horizontal, width == nil ? horizontalPadding : 0)
                .frame(width: width, height: height)
                .overlay(RoundedRectangle(cornerRadius: cornerRadius).stroke(tint.opacity(strokeOpacity), lineWidth: 1))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 卡片式动作按钮

/// 全宽卡片式动作按钮（如「＋ 新建公式」）。
struct CardActionButton: View {
    let title: String
    var icon: String? = nil
    var height: CGFloat = 44
    var fontSize: CGFloat = 15
    var fontWeight: Font.Weight = .medium
    var cornerRadius: CGFloat = 12
    var background: Color = AppColors.cardBackground
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon = icon {
                    Image(systemName: icon)
                        .font(.system(size: 14, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: fontSize, weight: fontWeight))
            }
            .foregroundColor(AppColors.accent)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .contentShape(Rectangle())
            .background(background)
            .cornerRadius(cornerRadius)
        }
        .buttonStyle(.plain)
    }
}
