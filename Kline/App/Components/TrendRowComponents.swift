//
//  TrendRowComponents.swift
//  Kline
//
//  通用趋势展示组件：趋势方向语义、趋势行（标题/副标题/数值/变化值/可选迷你走势）
//  与趋势列表块（列表行 / 横滑 chips）。只接收展示模型，不依赖具体业务数据层。
//

import SwiftUI

// MARK: - 趋势方向

enum TrendDirection: String {
    case up
    case down
    case flat
    case unavailable
}

// MARK: - 趋势配色

enum TrendPalette {
    /// 数值着色：正向 / 负向 / 中性与无值
    static func tint(for direction: TrendDirection) -> Color {
        switch direction {
        case .up: return AppColors.positive
        case .down: return AppColors.negative
        case .flat, .unavailable: return AppColors.textPrimary
        }
    }

    /// 变化值胶囊底色
    static func pill(for direction: TrendDirection) -> Color {
        switch direction {
        case .up: return AppColors.positive
        case .down: return AppColors.negative
        case .flat, .unavailable: return AppColors.textTertiary
        }
    }

    /// 迷你走势线颜色：仅明显负向用负向色，其余用正向色
    static func sparklineColor(for direction: TrendDirection) -> Color {
        direction == .down ? AppColors.negative : AppColors.positive
    }

    /// 数值强调色：负值用负向色，零与正值用正向色
    static func emphasisColor(for value: Double) -> Color {
        value < 0 ? AppColors.negative : AppColors.positive
    }
}

// MARK: - 趋势行展示模型

struct TrendRowModel: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let valueText: String
    let deltaText: String
    let direction: TrendDirection
    var sparkline: [Double] = []
}

// MARK: - 趋势行

/// 趋势行：标题 + 副标题 / 数值 / 变化值胶囊（可选迷你走势）。
/// 行高固定（常规 48 / 紧凑 40），点整行触发 onTap。
struct TrendRowView: View {
    let model: TrendRowModel
    var compact: Bool = false
    var showsSparkline: Bool = false
    let onTap: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title)
                    .font(.system(size: 14))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Text(model.subtitle)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(model.valueText)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(TrendPalette.tint(for: model.direction))
                .lineLimit(1)

            Text(model.deltaText)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(TrendPalette.pill(for: model.direction))
                .cornerRadius(6)

            if showsSparkline {
                SparklineView(points: model.sparkline,
                              tint: TrendPalette.sparklineColor(for: model.direction))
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

// MARK: - 趋势集合块

enum TrendCollectionStyle {
    case list
    case chips
}

/// 趋势集合块：列表行与横滑 chips 两种呈现，`items` 为空时显示调用方传入的空态文案。
struct TrendCollectionBlock<Item: Identifiable>: View {
    let items: [Item]
    let style: TrendCollectionStyle
    let compact: Bool
    let emptyText: String
    private let rowModel: (Item) -> TrendRowModel
    private let onSelect: (Item) -> Void

    init(items: [Item],
         style: TrendCollectionStyle,
         compact: Bool,
         emptyText: String,
         rowModel: @escaping (Item) -> TrendRowModel,
         onSelect: @escaping (Item) -> Void) {
        self.items = items
        self.style = style
        self.compact = compact
        self.emptyText = emptyText
        self.rowModel = rowModel
        self.onSelect = onSelect
    }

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
                let model = rowModel(item)
                TrendRowView(model: model, compact: effectiveCompact, showsSparkline: false) {
                    onSelect(item)
                }
            }
        }
    }

    private var chipsBody: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(items) { item in
                    chip(rowModel(item), item: item)
                }
            }
        }
    }

    private func chip(_ model: TrendRowModel, item: Item) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
            Text(model.valueText)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(TrendPalette.tint(for: model.direction))
                .lineLimit(1)
            Text(model.deltaText)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(TrendPalette.pill(for: model.direction))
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
