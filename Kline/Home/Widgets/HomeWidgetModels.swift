//
//  HomeWidgetModels.swift
//  Kline
//
//  首页控件的数据适配层：把首页业务模型 / 行情行转换为 App/Components 通用 UI 组件的展示模型。
//  UI 组件本身不依赖 HomeEntryKind、MarketRow、HomeBreadth 等首页数据。
//

import SwiftUI

// MARK: - 快捷入口

extension HomeEntryKind {
    var quickEntryItem: QuickEntryItem {
        QuickEntryItem(id: rawValue,
                       icon: icon,
                       title: title,
                       subtitle: subtitle,
                       tint: tint,
                       accessibilityIdentifier: "home.entry.\(rawValue)")
    }
}

// MARK: - 行情行 → 通用展示模型

extension MarketRow {
    var direction: MarketQuoteDirection {
        MarketQuoteDirection.from(changePct: number(.changePct).map { Decimal($0) })
    }

    /// 行情行展示模型（自选块 / 涨幅榜列表 / 涨幅榜 chips 共用）
    func quoteRowModel() -> QuoteRowModel {
        let meta = self.meta
        return QuoteRowModel(id: String(meta.id),
                             name: meta.name,
                             code: meta.displayCode,
                             priceText: text(.latestPrice),
                             pctText: text(.changePct),
                             direction: direction,
                             sparkline: recentCloses)
    }

    /// 大盘概览条指数项展示模型
    func indexOverviewItem() -> MarketIndexOverviewItem {
        let meta = self.meta
        return MarketIndexOverviewItem(id: String(meta.id),
                                       name: meta.name,
                                       priceText: text(.latestPrice),
                                       pctText: text(.changePct),
                                       direction: direction)
    }
}

// MARK: - 涨跌家数

extension HomeBreadth {
    var breadthModel: MarketBreadthModel {
        MarketBreadthModel(up: up, flat: flat, down: down, limitUp: limitUp, limitDown: limitDown)
    }
}
