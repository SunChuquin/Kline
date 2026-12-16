//
//  SimMiniCard.swift
//  Kline
//
//  模拟页底部小卡（在途委托 / 当日成交）与行组件：
//  SimulationLayoutCView 内联版本与 SimLayoutWidgets 的两个 Widget 共用同一份实现。
//

import SwiftUI

// MARK: - 小卡容器

struct SimMiniCard<Content: View>: View {
    let title: String
    let count: Int
    var unit: String = ""
    var height: CGFloat = 110
    private let content: Content

    init(title: String,
         count: Int,
         unit: String = "",
         height: CGFloat = 110,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.count = count
        self.unit = unit
        self.height = height
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            SimMiniCardTitleRow(title: title, count: count, unit: unit)
            content
        }
        .frame(maxWidth: .infinity)
        .frame(height: height, alignment: .top)
        .background(AppColors.pageBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(AppColors.separator, lineWidth: 1))
    }
}

// MARK: - 小卡标题行

struct SimMiniCardTitleRow: View {
    let title: String
    let count: Int
    var unit: String = ""

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(AppColors.textPrimary)
            Text("\(count)\(unit)")
                .font(.system(size: 11, weight: .bold))
                .foregroundColor(AppColors.marketUp)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppColors.cardBackground)
    }
}

// MARK: - 小卡行

struct SimPendingOrderRow: View {
    let order: SimOrder
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            SimDirectionTag(direction: order.direction)
            Text(order.name)
                .font(.system(size: 11.5))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
            Text(Self.detailText(order))
                .font(.system(size: 10.5))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            SimInlineButton(title: "撤单", tint: AppColors.textSecondary, action: onCancel)
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
    }

    /// 委托摘要：「市价 500 · 部成300」
    static func detailText(_ order: SimOrder) -> String {
        let priceText = order.price.map { SimFormat.price($0) } ?? "市价"
        var text = "\(priceText) \(SimFormat.shares(order.qty))"
        if order.filledQty > 0 {
            text += " · 部成\(SimFormat.shares(order.filledQty))"
        }
        return text
    }
}

struct SimFillRow: View {
    let fill: SimFill

    var body: some View {
        HStack(spacing: 6) {
            Text(SimFormat.time(fill.tradedAt))
                .font(.system(size: 10.5))
                .foregroundColor(AppColors.textSecondary)
                .frame(width: 52, alignment: .leading)
            Text(fill.name)
                .font(.system(size: 11.5))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
            Text("\(fill.direction.isBuy ? "买" : "卖") \(SimFormat.shares(fill.qty))")
                .font(.system(size: 10.5))
                .foregroundColor(fill.direction.isBuy ? AppColors.marketUp : AppColors.marketDown)
            Spacer(minLength: 4)
            Text(SimFormat.price(fill.price))
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
        }
        .padding(.horizontal, 10)
        .frame(height: 26)
    }
}

// MARK: - 小卡空态

struct SimMiniEmptyHint: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(AppColors.textTertiary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
