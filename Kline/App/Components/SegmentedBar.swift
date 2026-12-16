//
//  SegmentedBar.swift
//  Kline
//
//  通用分段选择器：统一行情/自选 C 档、预警弹窗、模拟页模块、快捷面板、策略公式的
//  多处分段控件实现。TradeSegmentedRow 作为 seg3 预设保留。
//

import SwiftUI

struct SegmentedOption: Identifiable {
    let id: String
    let title: String
    /// 显式选中态（nil = 用 SegmentedBar 的 selectedID 判定）
    var selected: Bool? = nil
    /// 选中态文字色（如买卖方向）
    var tint: Color? = nil
    /// 角标数字（nil / <=0 不显示）
    var badge: Int? = nil
    var accessibilityID: String? = nil

    init(id: String,
         title: String,
         selected: Bool? = nil,
         tint: Color? = nil,
         badge: Int? = nil,
         accessibilityID: String? = nil) {
        self.id = id
        self.title = title
        self.selected = selected
        self.tint = tint
        self.badge = badge
        self.accessibilityID = accessibilityID
    }
}

struct SegmentedBar: View {
    enum Style {
        /// 实心蓝选中（36pt 视觉高，纵向 4pt 补命中区）
        case blueFill
        /// 卡片底 + 浮起白块（模拟页五模块，带角标）
        case floatingTrack
        /// 卡片底 + 浮起白块（快捷面板 B，带角标）
        case panelTrack
        /// 灰底 + 白药丸（策略公式交易指令）
        case tradePill
    }

    let options: [SegmentedOption]
    var selectedID: String = ""
    var style: Style = .blueFill
    /// blueFill 视觉高；其他样式忽略
    var height: CGFloat = 36
    /// blueFill 固定项宽；nil = 等分撑满
    var itemWidth: CGFloat? = nil
    var fontSize: CGFloat? = nil
    let onSelect: (String) -> Void

    private func isSelected(_ option: SegmentedOption) -> Bool {
        option.selected ?? (option.id == selectedID)
    }

    var body: some View {
        switch style {
        case .blueFill:
            blueFillBody
        case .floatingTrack:
            floatingTrackBody
        case .panelTrack:
            panelTrackBody
        case .tradePill:
            tradePillBody
        }
    }

    // MARK: blueFill

    private var blueFillBody: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                blueFillButton(option)
            }
        }
    }

    private func blueFillButton(_ option: SegmentedOption) -> some View {
        let selected = isSelected(option)
        return Button {
            onSelect(option.id)
        } label: {
            Text(option.title)
                .font(.system(size: fontSize ?? 12, weight: .medium))
                .foregroundColor(selected ? .white : AppColors.textSecondary)
                .frame(width: itemWidth)
                .frame(maxWidth: itemWidth == nil ? .infinity : nil)
                .frame(height: height)
                .background(RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? AppColors.accent : Color.clear))
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(option.accessibilityID ?? "")
    }

    // MARK: floatingTrack（模拟页模块）

    private var floatingTrackBody: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                floatingTrackButton(option)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.cardBackground))
    }

    private func floatingTrackButton(_ option: SegmentedOption) -> some View {
        let selected = isSelected(option)
        return Button {
            onSelect(option.id)
        } label: {
            HStack(spacing: 5) {
                Text(option.title)
                    .font(.system(size: fontSize ?? 12.5, weight: selected ? .semibold : .regular))
                    .foregroundColor(selected ? AppColors.textPrimary : AppColors.textSecondary)
                if let badge = option.badge, badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(Color.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(AppColors.marketUp))
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(selected ? AppColors.pageBackground : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 6)
                .stroke(selected ? AppColors.separator : Color.clear, lineWidth: 0.5))
            .shadow(color: selected ? Color.black.opacity(0.08) : Color.clear,
                    radius: 2, x: 0, y: 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(option.accessibilityID ?? "")
    }

    // MARK: panelTrack（快捷面板 B）

    private var panelTrackBody: some View {
        HStack(spacing: 6) {
            ForEach(options) { option in
                panelTrackButton(option)
            }
        }
        .padding(3)
        .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.cardBackground))
    }

    private func panelTrackButton(_ option: SegmentedOption) -> some View {
        let selected = isSelected(option)
        return Button {
            onSelect(option.id)
        } label: {
            HStack(spacing: 4) {
                Text(option.title)
                    .font(.system(size: fontSize ?? 12, weight: selected ? .semibold : .regular))
                    .foregroundColor(selected ? AppColors.textPrimary : AppColors.textSecondary)
                if let badge = option.badge, badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(Color.white)
                        .padding(.horizontal, 4)
                        .frame(height: 13)
                        .background(Capsule().fill(AppColors.marketUp))
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(selected ? AppColors.pageBackground : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: 6)
                .stroke(selected ? AppColors.separator : Color.clear, lineWidth: 1))
            .shadow(color: selected ? Color.black.opacity(0.06) : Color.clear,
                    radius: 2, x: 0, y: 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(option.accessibilityID ?? "")
    }

    // MARK: tradePill（策略公式交易指令）

    private var tradePillBody: some View {
        HStack(spacing: 4) {
            ForEach(options) { option in
                tradePillButton(option)
            }
        }
        .padding(3)
        .background(Color(uiColor: .systemGray6))
        .cornerRadius(8)
    }

    private func tradePillButton(_ option: SegmentedOption) -> some View {
        let selected = isSelected(option)
        return Button {
            onSelect(option.id)
        } label: {
            Text(option.title)
                .font(.system(size: fontSize ?? 13, weight: selected ? .semibold : .regular))
                .foregroundColor(selected ? (option.tint ?? AppColors.textPrimary) : AppColors.textPrimary)
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .background(selected ? AppColors.pageBackground : Color.clear)
                .cornerRadius(8)
                .shadow(color: selected ? Color.black.opacity(0.1) : Color.clear,
                        radius: 2, y: 1)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(option.accessibilityID ?? "")
    }
}
