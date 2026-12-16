//
//  CondOrderCard.swift
//  Kline
//
//  条件单卡片行（交易域适配层）：把条件单状态/类型/进度插槽映射到通用 SummaryActionCard。
//  通用卡片 UI 位于 App/Components/SummaryActionCard.swift。
//

import SwiftUI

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
        SummaryActionCard(
            title: name,
            subtitle: code,
            summaryText: summary,
            detailText: directiveLine,
            message: message,
            messageLineLimit: messageLineLimit,
            footerLeadingText: footerLeftText,
            actions: actions.map {
                SummaryActionCardAction(title: $0.title, tint: $0.tint, action: $0.action)
            },
            onTap: onTap,
            headerAccessories: { headerAccessories },
            leadingContent: { kindContent },
            extraContent: { progressContent }
        )
    }
}
