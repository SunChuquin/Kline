//
//  HomeMarketIndexCards.swift
//  Kline
//
//  首页 JSON 布局控件：指数卡片（home.marketIndexCards）的数据适配层。
//  把 MarketRow 映射为 MarketIndexQuote，并交给通用 FeaturedCardGrid 渲染。
//

import SwiftUI

// MARK: - 行情行 → 卡片模型

extension MarketIndexQuote {

    /// 由行情行映射为卡片模型：展示文本全部取自行内已渲染值（与行情表口径完全一致）
    init(row: MarketRow) {
        let meta = row.meta
        self.init(
            id: String(meta.id),
            name: meta.name,
            code: meta.code,
            market: Self.marketLabel(for: meta.code),
            status: nil,
            priceText: row.text(.latestPrice),
            changeText: row.text(.change),
            pctText: row.text(.changePct),
            direction: row.trendDirection,
            sparkline: row.recentCloses,
            highText: Self.displayText(row.text(.high)),
            lowText: Self.displayText(row.text(.low)),
            turnoverText: Self.displayText(row.text(.turnover)),
            updatedText: nil
        )
    }

    /// 市场标记：由代码前缀推导（SH → SSE / SZ → SZSE / BJ → BSE），未知前缀不显示
    private static func marketLabel(for code: String) -> String? {
        let upper = code.uppercased()
        if upper.hasPrefix("SH") { return "SSE" }
        if upper.hasPrefix("SZ") { return "SZSE" }
        if upper.hasPrefix("BJ") { return "BSE" }
        return nil
    }

    /// 行情行无值时渲染为 "-"：卡片底部统计对占位符改为「不展示」
    private static func displayText(_ text: String) -> String? {
        text == "-" ? nil : text
    }
}

// MARK: - 指数卡片控件

/// 首页指数卡片首卡形态（首页业务枚举）
enum HomeIndexCardsLeadStyle {
    case standard
    case chart
    case none
}

struct HomeMarketIndexCards: View {
    typealias LeadStyle = HomeIndexCardsLeadStyle

    /// 指数行（HomePageModel.indexRows）
    let rows: [MarketRow]
    /// 其余指数的每行列数（2~6）
    var columnCount: Int = 2
    /// 首卡形态
    var lead: LeadStyle = .standard
    /// 点击卡片：打开该指数 K 线详情
    let onOpen: (MetaItem, [MetaItem]) -> Void

    /// 行缓存：字段/走势陆续到位时刷新
    @ObservedObject private var rowCache = MarketRowCache.shared
    /// 数据库加载态：区分「加载中」与「加载完但没有指数数据」
    @ObservedObject private var db = DatabaseManager.shared

    var body: some View {
        let quotes = rows.map { MarketIndexQuote(row: $0) }
        let emptyText = db.isLoaded ? "暂无指数数据" : "指数加载中"
        let context = rows.map { $0.meta }
        let columns = min(max(columnCount, 2), 6)
        FeaturedCardGrid(items: quotes,
                         columnCount: columns,
                         showsLeadCard: lead != .none,
                         emptyText: emptyText,
                         leadContent: { quote in
            MarketIndexCard(quote: quote,
                            style: lead == .chart ? .chart : .standard,
                            onTap: { _ in openDetail(for: quote, context: context) })
        },
                         compactContent: { quote in
            MarketIndexCard(quote: quote,
                            style: .compact,
                            showsFooter: false,
                            onTap: { _ in openDetail(for: quote, context: context) })
        })
    }

    private func openDetail(for quote: MarketIndexQuote, context: [MetaItem]) {
        guard let row = rows.first(where: { String($0.meta.id) == quote.id }) else { return }
        onOpen(row.meta, context)
    }
}
