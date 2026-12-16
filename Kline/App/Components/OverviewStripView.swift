//
//  OverviewStripView.swift
//  Kline
//
//  通用概览条：横向可点指标项 + 可选分段摘要行。
//  响应式：窄宽度下指标项垂直堆叠为全宽行；文案与颜色由调用方传入，不依赖业务数据。
//

import SwiftUI

// MARK: - 展示模型

struct OverviewItem: Identifiable {
    let id: String
    let title: String
    let valueText: String
    let deltaText: String
    let direction: TrendDirection
}

struct OverviewSegment {
    let text: String
    let color: Color
}

// MARK: - 概览条

struct OverviewStripView: View {
    let items: [OverviewItem]
    var compact: Bool = false
    let emptyText: String
    /// 摘要行：每行由若干带色文本片段组成；nil = 显示 summaryPlaceholderText
    var summaryLines: [[OverviewSegment]]? = nil
    var summaryPlaceholderText: String = ""
    let onSelect: (OverviewItem) -> Void

    /// 统一紧凑判定：宿主注入的实测可用宽 < 600 → 指标项垂直堆叠
    @CompactWidthValue private var isCompactWidth

    private var effectiveCompact: Bool { compact || isCompactWidth }

    /// 指标区固定高度（≥ 44pt 命中区）
    private var itemAreaHeight: CGFloat { effectiveCompact ? 50 : 52 }

    var body: some View {
        VStack(alignment: .leading, spacing: effectiveCompact ? 8 : 10) {
            if items.isEmpty {
                Text(emptyText)
                    .font(.system(size: 13))
                    .foregroundColor(AppColors.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: itemAreaHeight, alignment: .leading)
            } else if isCompactWidth {
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        stackedRow(item)
                    }
                }
            } else {
                HStack(spacing: 0) {
                    ForEach(items) { item in
                        tileCell(item)
                    }
                }
            }
            summaryLine
        }
    }

    private func stackedRow(_ item: OverviewItem) -> some View {
        HStack(spacing: 10) {
            Text(item.title)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(item.valueText)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(TrendPalette.tint(for: item.direction))
                .lineLimit(1)
            Text(item.deltaText)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(TrendPalette.pill(for: item.direction))
                .cornerRadius(6)
                .lineLimit(1)
        }
        .frame(height: 44)
        .contentShape(Rectangle())
        .onTapGesture { onSelect(item) }
    }

    private func tileCell(_ item: OverviewItem) -> some View {
        MetricCell(label: item.title,
                   value: item.valueText,
                   extra: item.deltaText,
                   labelFontSize: 11,
                   valueFontSize: 15,
                   valueWeight: .semibold,
                   valueColor: TrendPalette.tint(for: item.direction),
                   extraFontSize: 12,
                   extraWeight: .regular,
                   extraColor: TrendPalette.tint(for: item.direction),
                   extraPlacement: .below,
                   spacing: compact ? 2 : 3,
                   minHeight: itemAreaHeight)
            .contentShape(Rectangle())
            .onTapGesture { onSelect(item) }
    }

    @ViewBuilder
    private var summaryLine: some View {
        if let lines = summaryLines {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(lines.indices, id: \.self) { lineIndex in
                    HStack(spacing: 6) {
                        ForEach(lines[lineIndex].indices, id: \.self) { segmentIndex in
                            let segment = lines[lineIndex][segmentIndex]
                            Text(segment.text)
                                .foregroundColor(segment.color)
                        }
                    }
                    .font(.system(size: 12))
                }
            }
        } else {
            Text(summaryPlaceholderText)
                .font(.system(size: 13))
                .foregroundColor(AppColors.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
        }
    }
}
