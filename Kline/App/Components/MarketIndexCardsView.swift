//
//  MarketIndexCardsView.swift
//  Kline
//
//  通用指数卡片视图：首卡（标准 / 图表 / 不展示）+ 其余按列数排紧凑卡。
//  只接收 MarketIndexQuote 展示模型，不读写数据层。
//

import SwiftUI

struct MarketIndexCardsView: View {
    /// 首卡形态
    enum LeadStyle {
        case standard
        case chart
        case none
    }

    let quotes: [MarketIndexQuote]
    var columnCount: Int = 2
    var lead: LeadStyle = .standard
    let emptyText: String
    let onSelect: (MarketIndexQuote) -> Void

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 12),
              count: min(max(columnCount, 2), 6))
    }

    var body: some View {
        if quotes.isEmpty {
            Text(emptyText)
                .font(.system(size: 13))
                .foregroundColor(AppColors.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 96, alignment: .leading)
        } else {
            VStack(spacing: 12) {
                if lead != .none, let first = quotes.first {
                    MarketIndexCard(quote: first,
                                    style: lead == .chart ? .chart : .standard,
                                    onTap: { quote in onSelect(quote) })
                }
                let gridItems = lead == .none ? quotes : Array(quotes.dropFirst())
                if !gridItems.isEmpty {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(gridItems) { quote in
                            MarketIndexCard(quote: quote,
                                            style: .compact,
                                            showsFooter: false,
                                            onTap: { tapped in onSelect(tapped) })
                        }
                    }
                }
            }
        }
    }
}
