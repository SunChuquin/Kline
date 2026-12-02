//
//  SelectionPopover.swift
//  Kline
//
//  统一单选弹窗组件（深色金融终端风格）。
//  供 K 线设置（行情周期 / 联动视图数量 / K 线类型）与个人中心布局方案等
//  所有「从固定候选里选一个」的场景共用，避免各页面各自定义弹窗样式。
//

import SwiftUI
import UIKit

/// 弹窗内的附加操作行（如「重置为默认配置」）。
/// 与普通选项不同：不参与单选、不显示 checkmark，点击执行后关闭弹窗。
struct SelectionPopoverAction: Identifiable {
    let id = UUID()
    let title: String
    var isDestructive: Bool = false
    let action: () -> Void
}

/// 统一单选弹窗（含遮罩 + 居中卡片）。
///
/// 视觉规范（对齐 App 深色金融终端风格）：
/// - 背景 `AppColors.cardBackground`，描边 `AppColors.separator`，圆角 15，柔和阴影；
/// - 主文字 `textPrimary`，副标题 `textSecondary`，强调/选中 `accent`；
/// - 宽度按内容自适应并夹在 [280, 340]，高度随选项数量收缩，超过屏幕 60% 时内部滚动；
/// - 选中状态统一为右侧蓝色 checkmark；
/// - 底部「完成」按钮可选（`showsDoneButton`）。
///
/// 交互：选择**即时生效**（调用 `onSelect`）但不自动关闭；点「完成」或遮罩关闭。
struct SelectionPopover<Item: Hashable & Identifiable>: View {
    /// 可选标题（为空则不显示标题区）
    var title: String? = nil
    let items: [Item]
    let selection: Item
    let titleFor: (Item) -> String
    /// 可选的副标题（返回 nil 视为普通单行选项）
    var subtitleFor: ((Item) -> String?)? = nil
    /// 附加操作行（出现在选项之后）
    var footerActions: [SelectionPopoverAction] = []
    /// 是否显示底部「完成」按钮
    var showsDoneButton: Bool = true
    /// 选中回调（即时生效，不关闭弹窗）
    let onSelect: (Item) -> Void
    /// 请求关闭（点完成 / 点遮罩）
    let onClose: () -> Void

    // MARK: 尺寸规范
    private let minWidth: CGFloat = 280
    private let maxWidth: CGFloat = 340
    private let hPadding: CGFloat = 16
    private let maxHeightRatio: CGFloat = 0.6
    private let rowHeightNormal: CGFloat = 56
    private let rowHeightWithSubtitle: CGFloat = 68
    private let doneButtonHeight: CGFloat = 52

    var body: some View {
        ZStack {
            // 遮罩：点击空白关闭
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture { close() }

            VStack(spacing: 0) {
                if let title {
                    Text(title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(AppColors.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, hPadding)
                        .padding(.top, 16)
                        .padding(.bottom, 10)
                    divider
                }

                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(items) { item in
                            optionRow(item)
                            divider
                        }
                        ForEach(footerActions) { action in
                            footerRow(action)
                            divider
                        }
                    }
                }
                .frame(maxHeight: maxContentHeight)

                if showsDoneButton {
                    Button { close() } label: {
                        Text("完成")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(AppColors.accent)
                            .frame(maxWidth: .infinity)
                            .frame(height: doneButtonHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(width: panelWidth)
            .background(AppColors.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(AppColors.separator, lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
        }
        .transition(.opacity)
    }

    // MARK: - 行构建

    private var divider: some View {
        Rectangle()
            .fill(AppColors.separator)
            .frame(height: 0.5)
            .padding(.leading, hPadding)
    }

    @ViewBuilder
    private func optionRow(_ item: Item) -> some View {
        let subtitle = subtitleFor?(item)
        Button {
            onSelect(item)
        } label: {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(titleFor(item))
                        .font(.system(size: 16))
                        .foregroundColor(AppColors.textPrimary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(2)
                    if let subtitle {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundColor(AppColors.textSecondary)
                            .multilineTextAlignment(.leading)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 8)
                if selection == item {
                    Image(systemName: "checkmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(AppColors.accent)
                }
            }
            .padding(.horizontal, hPadding)
            .frame(minHeight: subtitle == nil ? rowHeightNormal : rowHeightWithSubtitle)
            .background(selection == item ? AppColors.selectedBackground : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func footerRow(_ action: SelectionPopoverAction) -> some View {
        Button {
            action.action()
            close()
        } label: {
            Text(action.title)
                .font(.system(size: 16, weight: action.isDestructive ? .semibold : .regular))
                .foregroundColor(action.isDestructive ? AppColors.marketDown : AppColors.textPrimary)
                .frame(maxWidth: .infinity)
                .frame(height: rowHeightNormal)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 自适应尺寸

    /// 按最宽文本估算，夹在 [minWidth, maxWidth]
    private var panelWidth: CGFloat {
        let titleFont = UIFont.systemFont(ofSize: 16)
        let subFont = UIFont.systemFont(ofSize: 12)
        var maxText: CGFloat = 0
        if let title {
            maxText = max(maxText, (title as NSString).size(withAttributes: [.font: titleFont]).width)
        }
        for item in items {
            maxText = max(maxText, (titleFor(item) as NSString).size(withAttributes: [.font: titleFont]).width)
            if let sub = subtitleFor?(item) {
                maxText = max(maxText, (sub as NSString).size(withAttributes: [.font: subFont]).width)
            }
        }
        for action in footerActions {
            maxText = max(maxText, (action.title as NSString).size(withAttributes: [.font: titleFont]).width)
        }
        // 左右内边距 + 右侧 checkmark 预留
        let needed = maxText + hPadding * 2 + 24
        return min(max(needed, minWidth), maxWidth)
    }

    /// 内容区最大高度：屏幕可用高度 60% 减去标题/完成按钮占用
    private var maxContentHeight: CGFloat {
        let budget = UIScreen.main.bounds.height * maxHeightRatio
        let reserved = (showsDoneButton ? doneButtonHeight : 0) + (title == nil ? 0 : 48)
        return max(120, budget - reserved - 8)
    }

    private func close() {
        withAnimation(.easeOut(duration: 0.15)) { onClose() }
    }
}
