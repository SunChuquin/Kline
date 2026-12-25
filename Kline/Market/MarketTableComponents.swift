//
//  MarketTableComponents.swift
//  Kline
//
//  行情 / 自选表格主体共享组件：吸顶表头（QuoteTableHeader）与行列表
//  （QuoteTableList：ScrollView + LazyVStack + ForEach + 分隔线）。
//  行内容、横向手势与下拉刷新仍由各自页面注入，保持手势管线与 UI 测试锚点不变。
//

import SwiftUI

// MARK: - 表格缓存加载进度条

/// 行情 / 自选表格缓存加载进度条：按「行缓存已就绪 / 总行数」推进，
/// 全部加载完成后短暂显示 100% 再隐藏（由页面模型控制 cacheProgress 何时置 nil）。
struct TableCacheProgressBar: View {
    let progress: Double
    var label: String = "加载中"

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(AppColors.textSecondary)
            ProgressView(value: min(max(progress, 0), 1))
                .progressViewStyle(.linear)
                .tint(AppColors.accent)
            Text("\(Int((progress * 100).rounded()))%")
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(AppColors.textSecondary)
                .frame(minWidth: 34, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(AppColors.pageBackground)
        .accessibilityIdentifier("table.cacheProgress")
    }
}

/// 表头进度条宿主：显示行缓存预取进度（全市场指标预热已移除，不再合并预热进度）。
struct TableProgressBarHost: View {
    let rowProgress: Double?

    var body: some View {
        if let progress = rowProgress {
            TableCacheProgressBar(progress: progress)
        }
    }
}

// MARK: - 吸顶表头

struct QuoteTableHeader: View {
    let page: MarketConfigPage
    @ObservedObject var config: MarketConfigStore
    @ObservedObject var rowCache: MarketRowCache
    var frozenCount: Int = 3
    var xOffset: CGFloat = 0

    var body: some View {
        MarketTableRow(page: page,
                       mode: .header,
                       config: config,
                       rowCache: rowCache,
                       frozenCount: frozenCount,
                       xOffset: xOffset)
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
