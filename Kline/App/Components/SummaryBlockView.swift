//
//  SummaryBlockView.swift
//  Kline
//
//  通用汇总展示块：主数值 + 一组指标格 + 一组详情行（标题/副标题/主值/双行明细）。
//  只接收展示模型；响应式窄宽度下指标格纵向排列。
//

import SwiftUI

// MARK: - 展示模型

struct SummaryMetricModel {
    let label: String
    let valueText: String
    let extraText: String?
    let valueColor: Color
}

struct SummaryRowModel: Identifiable {
    let id: String
    let title: String
    let subtitle: String
    let valueText: String
    let detailText: String
    let detailSecondaryText: String
    let detailColor: Color
    let detailSecondaryColor: Color
}

struct SummaryBlockModel {
    let primaryLabel: String
    let primaryValueText: String
    let metrics: [SummaryMetricModel]
    let rows: [SummaryRowModel]
    let emptyText: String
}

// MARK: - 汇总展示块

struct SummaryBlockView: View {
    let model: SummaryBlockModel
    let compact: Bool
    let onTap: () -> Void

    @CompactWidthValue private var isCompactWidth
    private var effectiveCompact: Bool { compact || isCompactWidth }

    var body: some View {
        VStack(alignment: .leading, spacing: effectiveCompact ? 8 : 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.primaryLabel)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                Text(model.primaryValueText)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
            }

            if isCompactWidth {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(model.metrics.indices, id: \.self) { index in
                        metric(model.metrics[index])
                    }
                }
            } else {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(model.metrics.indices, id: \.self) { index in
                        metric(model.metrics[index])
                    }
                }
            }

            if model.rows.isEmpty {
                Text(model.emptyText)
                    .font(.system(size: 13))
                    .foregroundColor(AppColors.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: compact ? 44 : 48, alignment: .leading)
            } else {
                VStack(spacing: 0) {
                    ForEach(model.rows) { row in
                        detailRow(row)
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
    }

    private func metric(_ metric: SummaryMetricModel) -> some View {
        MetricCell(label: metric.label,
                   value: metric.valueText,
                   extra: metric.extraText,
                   labelFontSize: 11,
                   valueFontSize: 14,
                   valueWeight: .semibold,
                   valueColor: metric.valueColor,
                   extraFontSize: 11,
                   extraColor: metric.valueColor,
                   spacing: 2)
    }

    private func detailRow(_ row: SummaryRowModel) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title)
                    .font(.system(size: 14))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Text(row.subtitle)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(row.valueText)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)

            VStack(alignment: .trailing, spacing: 2) {
                Text(row.detailText)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(row.detailColor)
                    .lineLimit(1)
                Text(row.detailSecondaryText)
                    .font(.system(size: 11))
                    .foregroundColor(row.detailSecondaryColor)
                    .lineLimit(1)
            }
        }
        .frame(height: compact ? 40 : 48)
        .padding(.vertical, compact ? 2 : 0)
    }
}
