//
//  HomeWidgetRegistry.swift
//  Kline
//
//  首页控件注册表：把 JSON 配置里的控件名映射到具体视图。
//  home.* 控件名与内置默认配置（HomeLayoutDefaults.swift）中的 name 一一对应；
//  末尾另并入页面无关的通用控件（common.*，见 CommonLayoutWidgets.swift）；
//  未注册的控件名由 PageLayoutRenderer 渲染可诊断占位（不崩溃、不静默空白）。
//

import SwiftUI

/// 首页控件注册表（控件名 → 视图构建器；构建器接收 HomeLayoutContext + WidgetParams）
struct HomeWidgetRegistry {
    static let shared = HomeWidgetRegistry()

    /// 通用引擎的控件注册表
    let registry: PageWidgetRegistry<HomeLayoutContext>

    private init() {
        var r = PageWidgetRegistry<HomeLayoutContext>()

        r.register("home.header") { ctx, _ in
            AnyView(HomeHeaderBar(onProfile: ctx.onProfile))
        }

        r.register("home.quickEntryRow") { ctx, p in
            // entries 缺省 = 全量入口；空数组 = 零高度；未知 id 过滤；去重并保持配置顺序
            let kinds: [HomeEntryKind]
            if let rawIDs = p.strings("entries") {
                var seen = Set<String>()
                kinds = rawIDs.compactMap { raw in
                    guard let kind = HomeEntryKind(rawValue: raw), seen.insert(raw).inserted else { return nil }
                    return kind
                }
            } else {
                kinds = HomeEntryKind.allCases
            }
            return AnyView(QuickEntryRow(items: kinds.map(\.quickEntryItem)) { item in
                if let kind = HomeEntryKind(rawValue: item.id) {
                    ctx.onEntry(kind)
                }
            })
        }

        r.register("home.marketOverview") { ctx, p in
            // indices 缺省 = 默认前 4；breadth 固定主板口径（概览条只展示一套涨跌家数）
            AnyView(HomeMarketOverviewStrip(rows: ctx.model.indexRows(selectedIDs: p.strings("indices")),
                                            breadth: ctx.model.breadth,
                                            compact: p.bool("compact", default: false)))
        }

        r.register("home.marketIndexCards") { ctx, p in
            // columns 2~6：首卡单独展示时其余指数按此列数排紧凑卡
            let columns = min(max(p.int("columns", default: 2), 2), 6)
            // lead：首卡形态（standard 标准卡 / chart 图表卡 / none 全部按列排紧凑卡）
            let leadRaw = p.string("lead", default: "standard")
            let lead: HomeMarketIndexCards.LeadStyle =
                leadRaw == "chart" ? .chart : (leadRaw == "none" ? .none : .standard)
            // indices 缺省 = 默认前 4；最多 6 只（与编辑器上限一致）
            let rows = ctx.model.indexRows(selectedIDs: p.strings("indices"), limit: 6)
            return AnyView(HomeMarketIndexCards(rows: rows,
                                                columnCount: columns,
                                                lead: lead,
                                                onOpen: { meta, context in
                                                    HomeWidgetRegistry.openDetail(meta, in: context)
                                                }))
        }

        r.register("home.dashboardGroup") { ctx, p in
            // content：shortcuts 快捷入口 / indices 指数卡片 / custom 自定义条目
            let contentRaw = p.string("content", default: "shortcuts")
            let kind: HomeDashboardCardGroup.ContentKind =
                contentRaw == "indices" ? .indices
                    : (contentRaw == "custom" ? .custom : .shortcuts)

            // 快捷入口：缺省 = 全部入口；显式空数组 = 空态提示（与快捷入口行同口径）
            let entries: [HomeEntryKind]
            if let rawIDs = p.strings("entries") {
                var seen = Set<String>()
                entries = rawIDs.compactMap { raw in
                    guard let kind = HomeEntryKind(rawValue: raw),
                          seen.insert(raw).inserted else { return nil }
                    return kind
                }
            } else {
                entries = HomeEntryKind.allCases
            }
            let hotEntries = Set((p.strings("hotEntries") ?? [])
                .compactMap { HomeEntryKind(rawValue: $0) })

            // 自定义条目：每行「标题|副标题|角标」（后两段可省略）
            let customItems: [DashboardCustomItem] = (p.strings("items") ?? [])
                .enumerated()
                .compactMap { index, line in
                    let parts = line.split(separator: "|", omittingEmptySubsequences: false)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                    guard let title = parts.first, !title.isEmpty else { return nil }
                    return DashboardCustomItem(
                        id: index,
                        title: title,
                        subtitle: parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil,
                        badge: parts.count > 2 && !parts[2].isEmpty ? parts[2] : nil
                    )
                }

            // columns：0 = 自适应（按子组件最小可用宽度算列数）；1~100 = 列数上限
            let columns = min(max(p.int("columns", default: 0), 0), 100)
            let rowsPerPage = min(max(p.int("rowsPerPage", default: 2), 1), 5)
            // 指数个数不限：显式选择时全量展示；未配置时仍回落默认前 4 只
            let selectedIDs = p.strings("indices")
            let explicitSelection = (selectedIDs?.isEmpty == false)
            let rows = ctx.model.indexRows(selectedIDs: selectedIDs,
                                           limit: explicitSelection ? 200 : 4)

            return AnyView(HomeDashboardCardGroup(
                kind: kind,
                title: p.optionalString("title"),
                subtitle: p.optionalString("subtitle"),
                columns: columns,
                rowsPerPage: rowsPerPage,
                paging: p.bool("paging", default: false),
                entries: entries,
                hotEntries: hotEntries,
                badgeText: p.string("badgeText", default: "HOT"),
                indexRows: rows,
                customItems: customItems,
                onEntry: { ctx.onEntry($0) },
                onOpenIndex: { meta, context in
                    HomeWidgetRegistry.openDetail(meta, in: context)
                }
            ))
        }

        r.register("home.favorites") { ctx, p in
            // group 缺省 / 失效 = 「全部」虚拟分组；limit 0 = 默认前 5（口径在模型内归一）
            let rows = ctx.model.favoriteRows(groupIDString: p.optionalString("group"),
                                              limit: p.int("limit", default: 0))
            return AnyView(HomeFavoritesBlock(rows: rows,
                                              compact: p.bool("compact", default: false),
                                              showsSparkline: p.bool("showsSparkline", default: false),
                                              onOpen: { meta, context in
                                                  HomeWidgetRegistry.openDetail(meta, in: context)
                                              },
                                              onEmptyTap: { ctx.onSelectTab(1) }))
        }

        r.register("home.simSummary") { ctx, p in
            AnyView(HomeSimSummaryBlock(model: ctx.model,
                                        accountIDString: p.optionalString("account"),
                                        compact: p.bool("compact", default: false),
                                        onTap: { ctx.onSelectTab(2) }))
        }

        r.register("home.topGainers") { ctx, p in
            let style: HomeTopGainersBlock.Style =
                p.string("style", default: "list") == "chips" ? .chips : .list
            let board = p.string("board", default: "mainBoard")
            return AnyView(HomeTopGainersBlock(rows: ctx.model.gainersRows(board: board),
                                               style: style,
                                               compact: p.bool("compact", default: false),
                                               isReady: ctx.model.gainersReady(board: board),
                                               onOpen: { meta, context in
                                                   HomeWidgetRegistry.openDetail(meta, in: context)
                                               }))
        }

        // 页面无关的通用控件（横滑卡片 / 列表卡片）：
        // 只吃 WidgetParams、不读 HomeLayoutContext，未来其它页面的注册表可直接复用同一组
        registerCommonLayoutWidgets(into: &r)

        registry = r
    }

    /// 打开 K 线详情（与各档布局视图同机制，带上当前列表作为副图切换上下文）
    private static func openDetail(_ meta: MetaItem, in context: [MetaItem]) {
        DetailRouter.shared.open(meta, in: context)
    }
}