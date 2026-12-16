//
//  MetricComponents.swift
//  Kline
//
//  通用指标展示部件：MetricCell（标签 + 数值 + 可选补充值 / 卡片底）与
//  StatColumn（小号标签 + 数值，用于紧凑统计列）。
//

import SwiftUI

// MARK: - 指标格

struct MetricCell: View {
    enum ExtraPlacement {
        case inline
        case below
    }

    let label: String
    let value: String
    var extra: String? = nil
    var labelFontSize: CGFloat = 11
    var labelWeight: Font.Weight = .regular
    var labelColor: Color = AppColors.textSecondary
    var valueFontSize: CGFloat = 14
    var valueWeight: Font.Weight = .semibold
    var valueColor: Color = AppColors.textPrimary
    var valueDesign: Font.Design? = nil
    var extraFontSize: CGFloat = 11
    var extraWeight: Font.Weight = .regular
    var extraColor: Color? = nil
    var extraPlacement: ExtraPlacement = .inline
    var spacing: CGFloat = 2
    var horizontalSpacing: CGFloat = 4
    var expandsWidth: Bool = true
    var frameAlignment: Alignment = .leading
    var minHeight: CGFloat? = nil
    var padding: CGFloat = 0
    var background: Color? = nil
    var cornerRadius: CGFloat = 0
    var minimumScaleFactor: CGFloat? = nil
    var monospacedDigit: Bool = false
    var valueLineLimit: Int? = 1
    var fixedSize: Bool = false

    var body: some View {
        if fixedSize {
            cellContent.fixedSize()
        } else {
            cellContent
        }
    }

    private var cellContent: some View {
        VStack(alignment: .leading, spacing: spacing) {
            Text(label)
                .font(.system(size: labelFontSize, weight: labelWeight))
                .foregroundColor(labelColor)
                .lineLimit(1)

            if extraPlacement == .below, let extra = extra {
                valueText
                extraText(extra)
            } else if let extra = extra {
                HStack(spacing: horizontalSpacing) {
                    valueText
                    extraText(extra)
                }
            } else {
                valueText
            }
        }
        .frame(maxWidth: expandsWidth ? .infinity : nil, alignment: frameAlignment)
        .frame(minHeight: minHeight, alignment: frameAlignment)
        .padding(padding)
        .background(background ?? Color.clear)
        .cornerRadius(cornerRadius)
    }

    @ViewBuilder
    private var valueText: some View {
        let text = Text(value)
            .font(.system(size: valueFontSize, weight: valueWeight, design: valueDesign ?? .default))
            .foregroundColor(valueColor)
            .lineLimit(valueLineLimit)
            .minimumScaleFactor(minimumScaleFactor ?? 1)
        if monospacedDigit {
            text.monospacedDigit()
        } else {
            text
        }
    }

    private func extraText(_ extra: String) -> some View {
        Text(extra)
            .font(.system(size: extraFontSize, weight: extraWeight))
            .foregroundColor(extraColor ?? valueColor)
            .lineLimit(1)
    }
}

// MARK: - 横向指标行

struct MetricRow: View {
    let label: String
    let value: String
    var valueColor: Color = AppColors.textPrimary
    var labelFontSize: CGFloat = 10.5
    var valueFontSize: CGFloat = 14
    var valueWeight: Font.Weight = .bold
    var horizontalPadding: CGFloat = 10
    var spacing: CGFloat = 6
    var spacerMinLength: CGFloat = 8
    var height: CGFloat? = nil
    var minimumScaleFactor: CGFloat? = nil

    var body: some View {
        HStack(spacing: spacing) {
            Text(label)
                .font(.system(size: labelFontSize))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(1)
            Spacer(minLength: spacerMinLength)
            Text(value)
                .font(.system(size: valueFontSize, weight: valueWeight))
                .foregroundColor(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(minimumScaleFactor ?? 1)
        }
        .padding(.horizontal, horizontalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: height)
    }
}

// MARK: - 紧凑统计列

struct StatColumn: View {
    let label: String
    let value: String
    var labelFontSize: CGFloat = 9
    var labelColor: Color = AppColors.textSecondary
    var valueFontSize: CGFloat = 12
    var valueWeight: Font.Weight = .medium
    var valueColor: Color = AppColors.textPrimary
    var valueDesign: Font.Design? = nil
    var monospacedDigit: Bool = false
    var minimumScaleFactor: CGFloat = 1
    var spacing: CGFloat = 2
    var expandsWidth: Bool = true
    var frameAlignment: Alignment = .leading

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            Text(label)
                .font(.system(size: labelFontSize))
                .foregroundColor(labelColor)
            valueText
        }
        .frame(maxWidth: expandsWidth ? .infinity : nil, alignment: frameAlignment)
    }

    @ViewBuilder
    private var valueText: some View {
        let text = Text(value)
            .font(.system(size: valueFontSize, weight: valueWeight, design: valueDesign ?? .default))
            .foregroundColor(valueColor)
            .lineLimit(1)
            .minimumScaleFactor(minimumScaleFactor)
        if monospacedDigit {
            text.monospacedDigit()
        } else {
            text
        }
    }
}
