//
//  CondOrderCard.swift
//  Kline
//
//  通用卡片行组件：名称 + 代码 + 头部插槽 + 行内操作按钮 + 类型/摘要行 + 指令行 +
//  进度插槽 + 底部左右信息。包含条件单场景所需的全部外观，但不依赖交易领域模型；
//  徽标、类型标签、进度条等由调用方通过 ViewBuilder 插槽注入。
//

import SwiftUI

// MARK: - 行内操作按钮模型

struct CondOrderCardAction {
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

struct CondOrderCard<HeaderAccessories: View, KindContent: View, ProgressContent: View>: View {
    let name: String
    let code: String
    let summary: String
    let directiveLine: String
    var message: String? = nil
    var messageLineLimit: Int = 2
    var footerLeftText: String? = nil
    var actions: [CondOrderCardAction] = []
    var onTap: (() -> Void)? = nil

    private let headerAccessories: HeaderAccessories
    private let kindContent: KindContent
    private let progressContent: ProgressContent

    init(name: String,
         code: String,
         summary: String,
         directiveLine: String,
         message: String? = nil,
         messageLineLimit: Int = 2,
         footerLeftText: String? = nil,
         actions: [CondOrderCardAction] = [],
         onTap: (() -> Void)? = nil,
         @ViewBuilder headerAccessories: () -> HeaderAccessories,
         @ViewBuilder kindContent: () -> KindContent,
         @ViewBuilder progressContent: () -> ProgressContent) {
        self.name = name
        self.code = code
        self.summary = summary
        self.directiveLine = directiveLine
        self.message = message
        self.messageLineLimit = messageLineLimit
        self.footerLeftText = footerLeftText
        self.actions = actions
        self.onTap = onTap
        self.headerAccessories = headerAccessories()
        self.kindContent = kindContent()
        self.progressContent = progressContent()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(name)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Text(code)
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
                kindContent
                Text(summary)
                    .font(.system(size: 13))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }

            Text(directiveLine)
                .font(.system(size: 12))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            progressContent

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
        if let left = footerLeftText {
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
