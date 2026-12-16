//
//  BatchSelectableRow.swift
//  Kline
//
//  批量选择列表的勾选行：勾选圈 + 标题/副标题双行 + 右侧两列数值。
//

import SwiftUI

struct BatchSelectableRow: View {
    let title: String
    let subtitle: String
    let valueText: String
    let valueColor: Color
    let secondaryValueText: String
    let secondaryValueColor: Color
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
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(valueText)
                .font(.system(size: 15, design: .monospaced))
                .foregroundColor(valueColor)
                .lineLimit(1)
                .frame(width: 84, alignment: .trailing)
            Text(secondaryValueText)
                .font(.system(size: 15, design: .monospaced))
                .foregroundColor(secondaryValueColor)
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
