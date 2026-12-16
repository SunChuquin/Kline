//
//  MarketOverviewStripView.swift
//  Kline
//
//  通用大盘概览条：横向指数项 + 可选涨跌家数汇总。
//  响应式：竖屏窄宽度下指数项垂直堆叠为全宽行；数据与空态文案由调用方传入。
//

import SwiftUI

// MARK: - 展示模型

struct MarketIndexOverviewItem: Identifiable {
    let id: String
    let name: String
    let priceText: String
    let pctText: String
    let direction: MarketQuoteDirection
}

struct MarketBreadthModel {
    let up: Int
    let flat: Int
    let down: Int
    let limitUp: Int
    let limitDown: Int
}

// MARK: - 概览条

struct MarketOverviewStripView: View {
    let items: [MarketIndexOverviewItem]
    let breadth: MarketBreadthModel?
    let compact: Bool
    let emptyText: String
    let breadthEmptyText: String
    let onSelect: (MarketIndexOverviewItem) -> Void

    /// 统一紧凑判定：宿主注入的实测可用宽 < 600 → 指数行垂直堆叠
    @CompactWidthValue private var isCompactWidth

    private var effectiveCompact: Bool { compact || isCompactWidth }

    /// 指数区固定高度（≥ 44pt 命中区）
    private var indexAreaHeight: CGFloat { effectiveCompact ? 50 : 52 }

    var body: some View {
        VStack(alignment: .leading, spacing: effectiveCompact ? 8 : 10) {
            if items.isEmpty {
                Text(emptyText)
                    .font(.system(size: 13))
                    .foregroundColor(AppColors.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: indexAreaHeight, alignment: .leading)
            } else if isCompactWidth {
                // 竖屏：垂直堆叠——每指数一行全宽（名称左 / 现价+涨跌幅右）
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        stackedRow(item)
                    }
                }
            } else {
                HStack(spacing: 0) {
                    ForEach(items) { item in
                        indexCell(item)
                    }
                }
            }
            breadthLine
        }
    }

    private func stackedRow(_ item: MarketIndexOverviewItem) -> some View {
        HStack(spacing: 10) {
            Text(item.name)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(item.priceText)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(MarketQuotePalette.tint(for: item.direction))
                .lineLimit(1)
            Text(item.pctText)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(MarketQuotePalette.pill(for: item.direction))
                .cornerRadius(6)
                .lineLimit(1)
        }
        .frame(height: 44)
        .contentShape(Rectangle())
        .onTapGesture { onSelect(item) }
    }

    private func indexCell(_ item: MarketIndexOverviewItem) -> some View {
        MetricCell(label: item.name,
                   value: item.priceText,
                   extra: item.pctText,
                   labelFontSize: 11,
                   valueFontSize: 15,
                   valueWeight: .semibold,
                   valueColor: MarketQuotePalette.tint(for: item.direction),
                   extraFontSize: 12,
                   extraWeight: .regular,
                   extraColor: MarketQuotePalette.tint(for: item.direction),
                   extraPlacement: .below,
                   spacing: compact ? 2 : 3,
                   minHeight: indexAreaHeight)
            .contentShape(Rectangle())
            .onTapGesture { onSelect(item) }
    }

    @ViewBuilder
    private var breadthLine: some View {
        if let b = breadth {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("涨 \(b.up)").foregroundColor(AppColors.marketUp)
                    Text("·").foregroundColor(AppColors.textSecondary)
                    Text("平 \(b.flat)").foregroundColor(AppColors.textSecondary)
                    Text("·").foregroundColor(AppColors.textSecondary)
                    Text("跌 \(b.down)").foregroundColor(AppColors.marketDown)
                }
                .font(.system(size: 12))

                HStack(spacing: 6) {
                    Text("涨停 \(b.limitUp)").foregroundColor(AppColors.marketUp)
                    Text("/").foregroundColor(AppColors.textSecondary)
                    Text("跌停 \(b.limitDown)").foregroundColor(AppColors.marketDown)
                }
                .font(.system(size: 12))
            }
        } else {
            Text(breadthEmptyText)
                .font(.system(size: 13))
                .foregroundColor(AppColors.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
        }
    }
}
