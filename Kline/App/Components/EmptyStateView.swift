//
//  EmptyStateView.swift
//  Kline
//
//  通用空态 / 加载态视图：支持全屏空态、搜索中、卡片内空态、行内提示四种形态。
//  覆盖行情/自选、搜索页、条件单、公式中心、通用布局控件等场景。
//

import SwiftUI

struct EmptyStateView: View {
    enum Style {
        /// 全屏居中空态（图标 46 + 标题 + 可选副标题/动作）
        case fullScreen
        /// 搜索页空态（可选转圈 + 灰色文案，顶部 50pt 留白）
        case search
        /// 卡片内空态（带卡片背景与内边距）
        case card
        /// 行内紧凑提示（图标 + 单行文字）
        case inline
        /// 居中灰字提示块（空数据 / 不可下单提示）
        case hint
    }

    let icon: String?
    let title: String
    var subtitle: String? = nil
    var style: Style = .fullScreen
    var iconSize: CGFloat? = nil
    var iconColor: Color? = nil
    var titleFontSize: CGFloat? = nil
    var titleColor: Color? = nil
    var subtitleFontSize: CGFloat? = nil
    var subtitleColor: Color? = nil
    var spacing: CGFloat? = nil
    var topPadding: CGFloat? = nil
    var showsSpinner: Bool = false
    var actionTitle: String? = nil
    var actionIcon: String? = nil
    /// true = 强调色填充按钮（自选公式空态）；false = 描边按钮（条件单空态）
    var actionFilled: Bool = false
    var actionAccessibilityIdentifier: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        switch style {
        case .fullScreen:
            fullScreenBody
        case .search:
            searchBody
        case .card:
            cardBody
        case .inline:
            inlineBody
        case .hint:
            hintBody
        }
    }

    private var fullScreenBody: some View {
        VStack(spacing: spacing ?? 14) {
            if showsSpinner {
                ProgressView()
                    .padding()
            }
            if let icon = icon {
                Image(systemName: icon)
                    .font(.system(size: iconSize ?? 46))
                    .foregroundColor(iconColor ?? AppColors.textTertiary)
            }
            Text(title)
                .font(.system(size: titleFontSize ?? 15))
                .foregroundColor(titleColor ?? AppColors.textPrimary)
            if let subtitle = subtitle {
                Text(subtitle)
                    .font(.system(size: subtitleFontSize ?? 13))
                    .foregroundColor(subtitleColor ?? AppColors.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            if let actionTitle = actionTitle, let action = action {
                actionButton(title: actionTitle, action: action)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var searchBody: some View {
        VStack(spacing: spacing ?? 16) {
            if showsSpinner {
                ProgressView()
                    .padding()
            }
            if let icon = icon {
                Image(systemName: icon)
                    .font(.system(size: iconSize ?? 34))
                    .foregroundColor(iconColor ?? AppColors.textTertiary)
            }
            Text(title)
                .font(.system(size: titleFontSize ?? 17))
                .foregroundColor(titleColor ?? AppColors.textTertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 50)
    }

    private var cardBody: some View {
        VStack(spacing: spacing ?? 8) {
            if let icon = icon {
                Image(systemName: icon)
                    .font(.system(size: iconSize ?? 32))
                    .foregroundColor((iconColor ?? AppColors.textTertiary).opacity(0.5))
            }
            Text(title)
                .font(.system(size: titleFontSize ?? 15))
                .foregroundColor(titleColor ?? AppColors.textTertiary)
            if let subtitle = subtitle {
                Text(subtitle)
                    .font(.system(size: subtitleFontSize ?? 12))
                    .foregroundColor((subtitleColor ?? AppColors.textTertiary).opacity(0.8))
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 16)
        .background(AppColors.cardBackground)
        .cornerRadius(12)
    }

    private var inlineBody: some View {
        HStack(spacing: spacing ?? 6) {
            if let icon = icon {
                Image(systemName: icon)
                    .font(.system(size: iconSize ?? 13))
            }
            Text(title)
                .font(.system(size: titleFontSize ?? 12))
        }
        .foregroundColor(titleColor ?? AppColors.textSecondary)
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
    }

    private var hintBody: some View {
        Text(title)
            .font(.system(size: titleFontSize ?? 12))
            .foregroundColor(titleColor ?? AppColors.textSecondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.top, topPadding ?? 24)
            .padding(.bottom, 12)
    }

    @ViewBuilder
    private func actionButton(title: String, action: @escaping () -> Void) -> some View {
        if actionFilled {
            Button(action: action) {
                HStack(spacing: 6) {
                    if let actionIcon = actionIcon {
                        Image(systemName: actionIcon)
                    }
                    Text(title)
                        .font(.system(size: 14, weight: .medium))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(AppColors.accent)
                .foregroundColor(.white)
                .cornerRadius(10)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(actionAccessibilityIdentifier ?? "")
        } else {
            Button(action: action) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(AppColors.accent)
                    .padding(.horizontal, 14)
                    .frame(minWidth: 44, minHeight: 44)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(AppColors.accent, lineWidth: 1))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(actionAccessibilityIdentifier ?? "")
        }
    }
}
