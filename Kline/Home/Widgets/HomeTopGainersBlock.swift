//
//  HomeTopGainersBlock.swift
//  Kline
//
//  涨幅榜 Top5（首页数据适配层）：映射行情行 → 通用趋势展示模型，
//  交给 TrendCollectionBlock 渲染。
//

import SwiftUI

struct HomeTopGainersBlock: View {
    typealias Style = TrendCollectionStyle

    let rows: [MarketRow]
    let style: Style
    let compact: Bool
    let isReady: Bool
    let onOpen: (MetaItem, [MetaItem]) -> Void

    /// 直接观察行缓存：bars 陆续到位时本块自行刷新
    @ObservedObject private var rowCache = MarketRowCache.shared
    /// 数据库加载态：区分「还在加载」与「库内没有沪深主板标的」
    @ObservedObject private var db = DatabaseManager.shared

    private var hasMainBoardMetas: Bool {
        db.metaList.contains { $0.type == "沪深主板" }
    }

    var body: some View {
        let emptyText = (isReady || (db.isLoaded && !hasMainBoardMetas)) ? "暂无数据" : "数据加载中"
        let context = rows.map { $0.meta }
        TrendCollectionBlock(items: rows,
                             style: style,
                             compact: compact,
                             emptyText: emptyText,
                             rowModel: { $0.trendRowModel() },
                             onSelect: { row in onOpen(row.meta, context) })
    }
}
