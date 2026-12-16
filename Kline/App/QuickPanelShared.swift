//
//  QuickPanelShared.swift
//  Kline
//
//  快捷面板方案 A/B/C 共享子块：账户切换菜单与 chip、交易时段指示、行情头、
//  方向胶囊、描边小按钮、居中灰字提示行。从 QuickPanelLayoutsBC.swift 提升为跨方案共用。
//

import SwiftUI
import Foundation

/// 账户切换菜单（「全部账户汇总」+ 各有效账户）
struct QuickAccountMenu<Label: View>: View {
    @ObservedObject private var store = SimStore.shared

    private let label: Label

    init(@ViewBuilder label: () -> Label) {
        self.label = label()
    }

    var body: some View {
        Menu {
            Button { store.selectedAccountID = SimStore.allAccountID } label: {
                Text("全部账户汇总")
            }
            ForEach(store.activeAccounts) { account in
                Button { store.selectedAccountID = account.id } label: {
                    Text(account.name)
                }
            }
        } label: {
            label
        }
    }
}

/// 账户 chip：当前账户名 + 下拉箭头（点开切换账户）
struct QuickAccountChip: View {
    @ObservedObject private var store = SimStore.shared

    var body: some View {
        QuickAccountMenu {
            HStack(spacing: 4) {
                Text(store.accountName(id: store.selectedAccountID))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9))
                    .foregroundColor(AppColors.textSecondary)
            }
            .contentShape(Rectangle())
        }
    }
}

/// 交易时段指示：盘中红点 + 每秒刷新的连续竞价时钟；非盘中灰点 + 待报提示
struct QuickSessionIndicator: View {
    @ObservedObject private var rules = SimTradeRulesProjection.shared

    var body: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            let open = rules.isTradingSession(at: context.date)
            HStack(spacing: 4) {
                Circle()
                    .fill(open == true ? AppColors.marketUp : AppColors.textSecondary)
                    .frame(width: 6, height: 6)
                Text(sessionText(open: open, at: context.date))
                    .font(.system(size: 10.5))
                    .foregroundColor(open == true ? AppColors.marketUp : AppColors.textSecondary)
                    .lineLimit(1)
            }
        }
    }

    /// 未就绪（`.engine` 模式引擎尚未算出）→ 显式占位，不臆断开市 / 休市
    private func sessionText(open: Bool?, at date: Date) -> String {
        guard let open = open else { return "交易时段校验中…" }
        return open ? "连续竞价 · \(SimFormat.time(date))" : "非交易时段 · 委托将待报"
    }
}

/// 行情头：名称 + 代码 + 最新价 + 涨跌幅（按涨跌色）；字号可调（B 紧凑态 / C 大字号）
struct QuickQuoteHeader: View {
    let meta: MetaItem
    var nameSize: CGFloat = 14
    var priceSize: CGFloat = 19
    var horizontalPadding: CGFloat = 16
    var height: CGFloat = 56

    @ObservedObject private var rowCache = MarketRowCache.shared

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(meta.name)
                .font(.system(size: nameSize, weight: .bold))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
            Text(meta.code)
                .font(.system(size: 11))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(rowCache.numberFor(meta.id, .latestPrice).map { SimFormat.price($0) } ?? "—")
                .font(.system(size: priceSize, weight: .bold))
                .foregroundColor(rowCache.colorFor(meta.id, .changePct))
            Text(rowCache.textFor(meta.id, .changePct))
                .font(.system(size: 11))
                .foregroundColor(rowCache.colorFor(meta.id, .changePct))
        }
        .padding(.horizontal, horizontalPadding)
        .frame(height: height)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5)
        }
    }
}

/// 方向小胶囊（买红 / 卖绿）
struct QuickDirectionTag: View {
    let direction: SimOrderDirection

    var body: some View {
        StatusBadge(text: direction.title,
                    foreground: .white,
                    background: direction.isBuy ? AppColors.marketUp : AppColors.marketDown,
                    height: 16,
                    horizontalPadding: 5,
                    cornerRadius: 4)
    }
}

/// 1pt 描边小按钮（「卖」/「撤单」/「买」等行内操作）
struct QuickOutlineButton: View {
    let title: String
    var color: Color = AppColors.accent
    var width: CGFloat = 32
    var height: CGFloat = 22
    let action: () -> Void

    var body: some View {
        OutlineInlineButton(title: title,
                            tint: color,
                            fontSize: 11,
                            fontWeight: .regular,
                            width: width,
                            height: height,
                            cornerRadius: 6,
                            action: action)
    }
}

/// 居中灰字提示（空数据 / 不可下单提示）
struct QuickHintLine: View {
    let text: String
    var topPadding: CGFloat = 24

    var body: some View {
        EmptyStateView(icon: nil, title: text, style: .hint, topPadding: topPadding)
    }
}

// MARK: - 金额压缩（面板内的大额统一按「万」展示）

/// 金额文案：≥ 1 万时压缩成两位小数的「万」，否则退回千分位整数
func qpAmountText(_ value: Double) -> String {
    if abs(value) >= 10_000 {
        return String(format: "%.2f万", value / 10_000)
    }
    return SimFormat.amount0(value)
}
