//
//  FeaturedCardGrid.swift
//  Kline
//
//  通用「首卡 + 网格」布局：可选顶部大卡 + 其余条目按列数排网格；空数据时显示空态文案。
//  条目模型与卡片视图由调用方通过泛型与 ViewBuilder 注入，不依赖具体业务。
//

import SwiftUI

struct FeaturedCardGrid<Item: Identifiable, Featured: View, Compact: View>: View {
    let items: [Item]
    var columnCount: Int = 2
    var showsLeadCard: Bool = true
    let emptyText: String
    private let leadContent: (Item) -> Featured
    private let compactContent: (Item) -> Compact

    init(items: [Item],
         columnCount: Int = 2,
         showsLeadCard: Bool = true,
         emptyText: String,
         @ViewBuilder leadContent: @escaping (Item) -> Featured,
         @ViewBuilder compactContent: @escaping (Item) -> Compact) {
        self.items = items
        self.columnCount = columnCount
        self.showsLeadCard = showsLeadCard
        self.emptyText = emptyText
        self.leadContent = leadContent
        self.compactContent = compactContent
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 12),
              count: max(columnCount, 1))
    }

    var body: some View {
        if items.isEmpty {
            Text(emptyText)
                .font(.system(size: 13))
                .foregroundColor(AppColors.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 96, alignment: .leading)
        } else {
            VStack(spacing: 12) {
                if showsLeadCard, let first = items.first {
                    leadContent(first)
                }
                let gridItems = showsLeadCard ? Array(items.dropFirst()) : items
                if !gridItems.isEmpty {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(gridItems) { item in
                            compactContent(item)
                        }
                    }
                }
            }
        }
    }
}
