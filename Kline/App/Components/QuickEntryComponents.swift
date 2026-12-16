//
//  QuickEntryComponents.swift
//  Kline
//
//  通用快捷入口卡片与横滑入口行：纯展示组件，数据由 QuickEntryItem 传入。
//  首页快捷入口与功能卡片组快捷入口宫格共用。
//

import SwiftUI

// MARK: - 入口展示模型

struct QuickEntryItem: Identifiable {
    let id: String
    let icon: String
    let title: String
    let subtitle: String
    let tint: Color
    var accessibilityIdentifier: String? = nil
}

// MARK: - 快捷入口卡片

/// 快捷入口卡片：图标 22pt + 标题 13pt + 一行说明 11pt。
/// 固定最小宽 168 / 最小高 68（命中区 ≥ 44pt）；点击整卡生效。
struct QuickEntryChip: View {
    let item: QuickEntryItem
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                Image(systemName: item.icon)
                    .font(.system(size: 22))
                    .foregroundColor(item.tint)
                Text(item.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                Text(item.subtitle)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .frame(minWidth: 168, minHeight: 68, alignment: .leading)
            .background(AppColors.cardBackground)
            .cornerRadius(12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(item.accessibilityIdentifier ?? "")
    }
}

// MARK: - 横滑快捷入口行

/// 横滑快捷入口行：一行可左右拖动的入口卡片。
/// - `items` 为空 = 零高度占位（不保留竖向前缀间距）
struct QuickEntryRow: View {
    let items: [QuickEntryItem]
    let onTap: (QuickEntryItem) -> Void

    var body: some View {
        if items.isEmpty {
            EmptyView()
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(items) { item in
                        QuickEntryChip(item: item, action: { onTap(item) })
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
        }
    }
}
