//
//  SummaryActionCard.swift
//  Kline
//
//  通用信息/操作卡片行：标题 + 副标题 + 头部自定义内容 + 行内操作按钮 +
//  前置内容/摘要行 + 说明行 + 额外内容插槽 + 底部左右信息。
//  所有业务徽标、标签、进度等由调用方通过 ViewBuilder 插槽注入。
//

import SwiftUI

// MARK: - 行内操作按钮模型

struct SummaryActionCardAction {
    let title: String
    var tint: Color = AppColors.accent
    let action: () -> Void

    init(title: String, tint: Color = AppColors.accent, action: @escaping () -> Void) {
        self.title = title
        self.tint = tint
        self.action = action
    }
}

// MARK: - 通用卡片行

struct SummaryActionCard<HeaderAccessories: View, LeadingContent: View, ExtraContent: View>: View {
    let title: String
    let subtitle: String
    let summaryText: String
    let detailText: String
    var message: String? = nil
    var messageLineLimit: Int = 2
    var footerLeadingText: String? = nil
    var actions: [SummaryActionCardAction] = []
    var onTap: (() -> Void)? = nil

    private let headerAccessories: HeaderAccessories
    private let leadingContent: LeadingContent
    private let extraContent: ExtraContent

    init(title: String,
         subtitle: String,
         summaryText: String,
         detailText: String,
         message: String? = nil,
         messageLineLimit: Int = 2,
         footerLeadingText: String? = nil,
         actions: [SummaryActionCardAction] = [],
         onTap: (() -> Void)? = nil,
         @ViewBuilder headerAccessories: () -> HeaderAccessories,
         @ViewBuilder leadingContent: () -> LeadingContent,
         @ViewBuilder extraContent: () -> ExtraContent) {
        self.title = title
        self.subtitle = subtitle
        self.summaryText = summaryText
        self.detailText = detailText
        self.message = message
        self.messageLineLimit = messageLineLimit
        self.footerLeadingText = footerLeadingText
        self.actions = actions
        self.onTap = onTap
        self.headerAccessories = headerAccessories()
        self.leadingContent = leadingContent()
        self.extraContent = extraContent()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                headerAccessories
                ForEach(actions.indices, id: \.self) { index in
                    let action = actions[index]
                    OutlineInlineButton(title: action.title,
                                        tint: action.tint,
                                        fontWeight: .medium,
                                        horizontalPadding: 8,
                                        height: 22,
                                        cornerRadius: 6,
                                        strokeOpacity: 0.6,
                                        action: action.action)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
            }

            HStack(spacing: 6) {
                leadingContent
                Text(summaryText)
                    .font(.system(size: 13))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }

            Text(detailText)
                .font(.system(size: 12))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            extraContent

            footer
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(AppColors.cardBackground))
        .contentShape(Rectangle())
        .onTapGesture { onTap?() }
    }

    @ViewBuilder
    private var footer: some View {
        if let left = footerLeadingText {
            HStack(spacing: 6) {
                Text(left)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let message = message {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.textSecondary)
                        .lineLimit(messageLineLimit)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if let message = message {
            Text(message)
                .font(.system(size: 11))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(messageLineLimit)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
