//
//  CondOrderCard.swift
//  Kline
//
//  条件单卡片行：模拟条件单管理页与训练条件单管理页共用。
//  纯展示组件：名称/代码/状态/类型/摘要/指令行/进度/底部信息与操作按钮均由调用方传入。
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

struct CondOrderProgress {
    let done: Int
    let total: Int
    let triggered: Int
    var unit: String = "档"

    init(done: Int, total: Int, triggered: Int, unit: String = "档") {
        self.done = done
        self.total = total
        self.triggered = triggered
        self.unit = unit
    }
}

struct CondOrderCard: View {
    let name: String
    let code: String
    let kind: SimCondKind
    let status: SimCondStatus
    let summary: String
    let directiveLine: String
    var isAlertOnly: Bool = false
    var progress: CondOrderProgress? = nil
    var message: String? = nil
    var messageLineLimit: Int = 2
    var footerLeftText: String? = nil
    var actions: [CondOrderCardAction] = []
    var onTap: (() -> Void)? = nil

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
                if isAlertOnly { SimCondAlertBadge() }
                SimCondStatusTag(status: status)
                ForEach(actions.indices, id: \.self) { index in
                    let action = actions[index]
                    SimInlineButton(title: action.title, tint: action.tint, action: action.action)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
            }

            HStack(spacing: 6) {
                SimCondKindChip(kind: kind)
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

            if kind.repeatable, let progress = progress {
                SimCondProgressBar(done: progress.done,
                                   total: progress.total,
                                   triggered: progress.triggered,
                                   unit: progress.unit)
            }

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
