//
//  HomeMarketOverviewStrip.swift
//  Kline
//
//  大盘概览条（首页数据适配层）：映射指数行 / 涨跌家数 → 通用展示模型，
//  交给 MarketOverviewStripView 渲染。
//

import SwiftUI

struct HomeMarketOverviewStrip: View {
    let rows: [MarketRow]
    let breadth: HomeBreadth?
    let compact: Bool

    /// 直接观察行缓存：bars 陆续到位时本块自行刷新
    @ObservedObject private var rowCache = MarketRowCache.shared
    /// 数据库加载态：区分「还在加载」与「加载完但没有该类数据」
    @ObservedObject private var db = DatabaseManager.shared

    private var hasMainBoardMetas: Bool {
        db.metaList.contains { $0.type == "沪深主板" }
    }

    var body: some View {
        let items = rows.map { $0.indexOverviewItem() }
        let emptyText = db.isLoaded ? "暂无指数数据" : "指数加载中"
        let breadthEmptyText = db.isLoaded && !hasMainBoardMetas ? "暂无涨跌数据" : "加载中"
        MarketOverviewStripView(items: items,
                                breadth: breadth?.breadthModel,
                                compact: compact,
                                emptyText: emptyText,
                                breadthEmptyText: breadthEmptyText) { item in
            guard let row = rows.first(where: { String($0.meta.id) == item.id }) else { return }
            DetailRouter.shared.open(row.meta, in: rows.map { $0.meta })
        }
    }
}
