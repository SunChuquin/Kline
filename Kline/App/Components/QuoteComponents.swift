//
//  QuoteComponents.swift
//  Kline
//
//  通用行情展示组件：涨跌配色、行情行（名称/代码/现价/涨跌胶囊/可选迷你走势）、
//  涨幅榜块（列表行 / 横滑 chips）。只接收展示模型，不依赖数据层。
//

import SwiftUI

// MARK: - 行情配色口径

enum MarketQuotePalette {
    /// 涨跌数字着色：涨红 / 跌绿 / 平盘或无值用主色
    static func tint(for direction: MarketQuoteDirection) -> Color {
        switch direction {
        case .up: return AppColors.marketUp
        case .down: return AppColors.marketDown
        case .flat, .unavailable: return AppColors.textPrimary
        }
    }

    /// 涨跌幅胶囊底色：平盘 / 无值用系统灰（避免暗示方向）
    static func pill(for direction: MarketQuoteDirection) -> Color {
        switch direction {
        case .up: return AppColors.marketUp
        case .down: return AppColors.marketDown
        case .flat, .unavailable: return AppColors.textTertiary
        }
    }

    /// 盈亏配色（涨红跌绿）：零值按红色口径
    static func profitColor(_ value: Double) -> Color {
        value < 0 ? AppColors.marketDown : AppColors.marketUp
    }
}

// MARK: - 行情行展示模型

struct QuoteRowModel: Identifiable {
    let id: String
    let name: String
    let code: String
    let priceText: String
    let pctText: String
    let direction: MarketQuoteDirection
    var sparkline: [Double] = []
}

// MARK: - 行情行

/// 行情行：名称 + 代码 / 现价 / 涨跌幅胶囊（可选迷你走势）。
/// 行高固定（常规 48 / 紧凑 40），点整行触发 onTap。
struct QuoteRowView: View {
    let model: QuoteRowModel
    var compact: Bool = false
    var showsSparkline: Bool = false
    let onTap: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.name)
                    .font(.system(size: 14))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Text(model.code)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(model.priceText)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(MarketQuotePalette.tint(for: model.direction))
                .lineLimit(1)

            Text(model.pctText)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(MarketQuotePalette.pill(for: model.direction))
                .cornerRadius(6)

            if showsSparkline {
                MarketSparkline(closes: Array(model.sparkline.suffix(20)),
                                up: model.direction != .down)
                    .frame(width: 60, height: 24)
            }
        }
        .frame(height: compact ? 40 : 48)
        // 紧凑行 40pt：行外层上下各补 2pt（透明），命中区补足到 ≥ 44pt，视觉高度不变
        .padding(.vertical, compact ? 2 : 0)
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
    }
}

// MARK: - 涨幅榜块

/// 涨幅榜块：两种呈现（列表行 / 横滑 chips），口径同一份数据。
/// `items` 为空时显示调用方传入的空态文案。
struct QuoteRankBlock: View {
    enum Style {
        case list
        case chips
    }

    let items: [QuoteRowModel]
    let style: Style
    let compact: Bool
    let emptyText: String
    let onSelect: (QuoteRowModel) -> Void

    /// 竖屏（统一宽度判定 < 600）视觉一律紧凑
    @CompactWidthValue private var isCompactWidth
    private var effectiveCompact: Bool { compact || isCompactWidth }

    var body: some View {
        if items.isEmpty {
            Text(emptyText)
                .font(.system(size: 13))
                .foregroundColor(AppColors.textSecondary)
                .frame(maxWidth: .infinity, minHeight: effectiveCompact ? 44 : 48, alignment: .leading)
        } else {
            switch style {
            case .list:
                listBody
            case .chips:
                chipsBody
            }
        }
    }

    private var listBody: some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                QuoteRowView(model: item, compact: effectiveCompact, showsSparkline: false) {
                    onSelect(item)
                }
            }
        }
    }

    private var chipsBody: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(items) { item in
                    chip(item)
                }
            }
        }
    }

    private func chip(_ item: QuoteRowModel) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
            Text(item.priceText)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(MarketQuotePalette.tint(for: item.direction))
                .lineLimit(1)
            Text(item.pctText)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(MarketQuotePalette.pill(for: item.direction))
                .cornerRadius(6)
        }
        .padding(.horizontal, 10)
        .frame(width: 150, height: 72, alignment: .leading)
        .background(AppColors.pageBackground)
        .cornerRadius(10)
        .contentShape(Rectangle())
        .onTapGesture { onSelect(item) }
    }
}
