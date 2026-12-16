//
//  HomeWidgetModels.swift
//  Kline
//
//  首页控件的数据适配层：把首页业务模型 / 行情行转换为 App/Components 通用 UI 组件的展示模型。
//  通用 UI 组件本身不依赖 HomeEntryKind、MarketRow、HomeBreadth 等首页数据。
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
    /// 行情涨跌方向 → 通用趋势方向
    var trendDirection: TrendDirection {
        MarketQuoteDirection.from(changePct: number(.changePct).map { Decimal($0) })
    }

    /// 趋势行展示模型（自选块 / 涨幅榜列表 / 涨幅榜 chips 共用）
    func trendRowModel() -> TrendRowModel {
        let meta = self.meta
        return TrendRowModel(id: String(meta.id),
                             title: meta.name,
                             subtitle: meta.displayCode,
                             valueText: text(.latestPrice),
                             deltaText: text(.changePct),
                             direction: trendDirection,
                             sparkline: recentCloses)
    }

    /// 概览条指标项展示模型
    func overviewItem() -> OverviewItem {
        let meta = self.meta
        return OverviewItem(id: String(meta.id),
                            title: meta.name,
                            valueText: text(.latestPrice),
                            deltaText: text(.changePct),
                            direction: trendDirection)
    }
}
