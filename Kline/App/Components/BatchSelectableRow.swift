//
//  BatchSelectableRow.swift
//  Kline
//
//  批量编辑列表的勾选行：勾选圈 + 名称/代码双行 + 右侧现价 / 涨跌幅。
//

import SwiftUI

struct BatchSelectableRow: View {
    let name: String
    let code: String
    let priceText: String
    let priceColor: Color
    let pctText: String
    let pctColor: Color
    let isSelected: Bool
    var height: CGFloat = 52
    var accessibilityIdentifier: String? = nil
    let onTap: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 20))
                .foregroundColor(isSelected ? AppColors.accent : AppColors.textTertiary)
                .frame(width: 28, height: 44)

            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Text(code)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(priceText)
                .font(.system(size: 15, design: .monospaced))
                .foregroundColor(priceColor)
                .lineLimit(1)
                .frame(width: 84, alignment: .trailing)
            Text(pctText)
                .font(.system(size: 15, design: .monospaced))
                .foregroundColor(pctColor)
                .lineLimit(1)
                .frame(width: 84, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .frame(height: height)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .background(isSelected ? AppColors.accent.opacity(0.08) : AppColors.pageBackground)
        .onTapGesture { onTap() }
        .accessibilityIdentifier(accessibilityIdentifier ?? "")
    }
}
