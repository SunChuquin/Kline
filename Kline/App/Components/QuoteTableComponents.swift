//
//  QuoteTableComponents.swift
//  Kline
//
//  行情 / 自选表格主体共享组件：吸顶表头（QuoteTableHeader）与行列表
//  （QuoteTableList：ScrollView + LazyVStack + ForEach + 分隔线）。
//  行内容、横向手势与下拉刷新仍由各自页面注入，保持手势管线与 UI 测试锚点不变。
//

import SwiftUI

// MARK: - 吸顶表头

struct QuoteTableHeader: View {
    let page: MarketConfigPage
    @ObservedObject var config: MarketConfigStore
    @ObservedObject var rowCache: MarketRowCache
    var frozenCount: Int = 3
    var xOffset: CGFloat = 0
    var heightOverride: CGFloat? = nil
    var fontSizeOverride: CGFloat? = nil

    var body: some View {
        MarketTableRow(page: page,
                       mode: .header,
                       config: config,
                       rowCache: rowCache,
                       frozenCount: frozenCount,
                       xOffset: xOffset,
                       heightOverride: heightOverride,
                       fontSizeOverride: fontSizeOverride)
            .background(AppColors.pageBackground)
    }
}

// MARK: - 数据行列表

struct QuoteTableList<RowContent: View>: View {
    let rows: [MarketRow]
    var dividerLeadingInset: CGFloat = 0
    var lazyAlignment: HorizontalAlignment = .center
    private let rowContent: (MarketRow) -> RowContent

    init(rows: [MarketRow],
         dividerLeadingInset: CGFloat = 0,
         lazyAlignment: HorizontalAlignment = .center,
         @ViewBuilder rowContent: @escaping (MarketRow) -> RowContent) {
        self.rows = rows
        self.dividerLeadingInset = dividerLeadingInset
        self.lazyAlignment = lazyAlignment
        self.rowContent = rowContent
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: lazyAlignment, spacing: 0) {
                ForEach(rows) { row in
                    rowContent(row)
                    Divider().padding(.leading, dividerLeadingInset)
                }
            }
        }
    }
}
