//
//  AccountSummaryView.swift
//  Kline
//
//  通用账户汇总展示：总资产 / 当日盈亏 / 持仓占比 + 持仓列表。
//  只接收已格式化好的展示模型；响应式窄宽度下指标纵排。
//

import SwiftUI

// MARK: - 展示模型

struct AccountSummaryMetricModel {
    let label: String
    let value: String
    let extra: String?
    let valueColor: Color
}

struct AccountPositionRowModel: Identifiable {
    let id: String
    let name: String
    let code: String
    let priceText: String
    let profitText: String
    let profitPctText: String
    let profitColor: Color
    let profitPctColor: Color
}

struct AccountSummaryViewModel {
    let totalAssetsText: String
    let dayProfitMetric: AccountSummaryMetricModel
    let positionPctMetric: AccountSummaryMetricModel
    let positions: [AccountPositionRowModel]
    let emptyText: String
}

// MARK: - 账户汇总视图

struct AccountSummaryView: View {
    let model: AccountSummaryViewModel
    let compact: Bool
    let onTap: () -> Void

    @CompactWidthValue private var isCompactWidth
    private var effectiveCompact: Bool { compact || isCompactWidth }

    var body: some View {
        VStack(alignment: .leading, spacing: effectiveCompact ? 8 : 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("总资产")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                Text(model.totalAssetsText)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
            }

            if isCompactWidth {
                VStack(alignment: .leading, spacing: 8) {
                    metric(model.dayProfitMetric)
                    metric(model.positionPctMetric)
                }
            } else {
                HStack(alignment: .top, spacing: 14) {
                    metric(model.dayProfitMetric)
                    metric(model.positionPctMetric)
                }
            }

            if model.positions.isEmpty {
                Text(model.emptyText)
                    .font(.system(size: 13))
                    .foregroundColor(AppColors.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: compact ? 44 : 48, alignment: .leading)
            } else {
                VStack(spacing: 0) {
                    ForEach(model.positions) { position in
                        positionRow(position)
                    }
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { onTap() }
    }

    private func metric(_ metric: AccountSummaryMetricModel) -> some View {
        MetricCell(label: metric.label,
                   value: metric.value,
                   extra: metric.extra,
                   labelFontSize: 11,
                   valueFontSize: 14,
                   valueWeight: .semibold,
                   valueColor: metric.valueColor,
                   extraFontSize: 11,
                   extraColor: metric.valueColor,
                   spacing: 2)
    }

    private func positionRow(_ position: AccountPositionRowModel) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(position.name)
                    .font(.system(size: 14))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Text(position.code)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(position.priceText)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)

            VStack(alignment: .trailing, spacing: 2) {
                Text(position.profitText)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(position.profitColor)
                    .lineLimit(1)
                Text(position.profitPctText)
                    .font(.system(size: 11))
                    .foregroundColor(position.profitPctColor)
                    .lineLimit(1)
            }
        }
        .frame(height: compact ? 40 : 48)
        .padding(.vertical, compact ? 2 : 0)
    }
}
