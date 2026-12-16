//
//  HomeDashboardCardGroup.swift
//  Kline
//
//  首页 JSON 布局控件：通用功能卡片组（home.dashboardGroup）的数据适配层。
//  UI 容器与子网格位于 App/Components/DashboardCardGroupKit.swift；
//  本文件负责把 HomeEntryKind / MarketRow / 自定义条目映射为通用展示模型并承接回调。
//

import SwiftUI

struct HomeDashboardCardGroup: View {

    enum ContentKind {
        case shortcuts
        case indices
        case custom
    }

    var kind: ContentKind = .shortcuts
    var title: String?
    var subtitle: String?
    /// 每行列数：0 = 自适应（按子组件最小可用宽度算），1~100 = 列数上限
    var columns: Int = 0
    /// 每页行数（1~5）
    var rowsPerPage: Int = 2
    /// 横向分页（最多 10 页，与内容类型无关）
    var paging: Bool = false
    // 快捷入口
    var entries: [HomeEntryKind] = []
    var hotEntries: Set<HomeEntryKind> = []
    var badgeText: String = "HOT"
    // 指数卡片
    var indexRows: [MarketRow] = []
    // 自定义条目
    var customItems: [DashboardCustomItem] = []
    // 交互
    var onEntry: (HomeEntryKind) -> Void = { _ in }
    var onOpenIndex: (MetaItem, [MetaItem]) -> Void = { _, _ in }

    @ObservedObject private var rowCache = MarketRowCache.shared
    @ObservedObject private var db = DatabaseManager.shared

    private var safeColumns: Int {
        min(max(columns, 0), 100)
    }

    private var safeRowsPerPage: Int {
        min(max(rowsPerPage, 1), 5)
    }

    var body: some View {
        DashboardCardGroup(title: title, subtitle: subtitle) {
            switch kind {
            case .shortcuts:
                DashboardShortcutGrid(entries: entries.map(\.quickEntryItem),
                                      hotEntries: Set(hotEntries.map(\.rawValue)),
                                      badgeText: badgeText,
                                      configuredColumns: safeColumns,
                                      rowsPerPage: safeRowsPerPage,
                                      paging: paging,
                                      onTap: { item in
                                          if let kind = HomeEntryKind(rawValue: item.id) {
                                              onEntry(kind)
                                          }
                                      })
            case .indices:
                let quotes = indexRows.map { MarketIndexQuote(row: $0) }
                let emptyText = db.isLoaded ? "暂无指数数据" : "指数加载中"
                let context = indexRows.map { $0.meta }
                DashboardCardGrid(items: quotes,
                                  emptyText: emptyText,
                                  configuredColumns: safeColumns,
                                  rowsPerPage: safeRowsPerPage,
                                  paging: paging,
                                  minItemWidth: 150,
                                  rowHeight: 156,
                                  itemSpacing: 12) { quote in
                    MarketIndexCard(quote: quote,
                                    style: .compact,
                                    showsFooter: false,
                                    onTap: { tapped in
                                        guard let row = indexRows.first(where: {
                                            String($0.meta.id) == tapped.id
                                        }) else { return }
                                        onOpenIndex(row.meta, context)
                                    })
                }
            case .custom:
                DashboardCustomList(items: customItems,
                                    configuredColumns: safeColumns,
                                    rowsPerPage: safeRowsPerPage,
                                    paging: paging)
            }
        }
    }
}
