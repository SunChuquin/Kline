//
//  FavoritesComboListBody.swift
//  Kline
//
//  自选「标的组合」虚拟分组的内容区：展示自定义联动多图组合列表，
//  点击进入对应组合的联动多图 K 线；行尾菜单支持编辑 / 删除。
//

import SwiftUI

/// 「标的组合」新建 / 编辑弹窗请求（FavoritesPageModel 持有，页面内唯一 fullScreenCover 呈现）
struct ComboEditorRequest: Identifiable {
    let id = UUID()
    let editing: ChartCombo?
}

struct FavoritesComboListBody: View {
    @ObservedObject var model: FavoritesPageModel
    @ObservedObject private var store = ChartComboStore.shared
    @State private var pendingDelete: ChartCombo? = nil

    var body: some View {
        Group {
            if store.combos.isEmpty {
                emptyState
            } else {
                listContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .fullScreenCover(item: $model.comboEditorRequest) { req in
            ChartComboEditorView(editing: req.editing,
                                 onClose: { model.comboEditorRequest = nil })
        }
        .confirmationDialog("确认删除这个标的组合？", isPresented: deleteDialogBinding,
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let combo = pendingDelete { store.delete(id: combo.id) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            if let combo = pendingDelete {
                Text("删除「\(combo.name)」后不可恢复。")
            }
        }
    }

    private var deleteDialogBinding: Binding<Bool> {
        Binding(get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } })
    }

    private var listContent: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(store.combos) { combo in
                    row(combo)
                }
                Text("点击组合进入联动多图；在副图区域左右滑动可切换上一个 / 下一个组合（不会跨分组）。")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    private func row(_ combo: ChartCombo) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Button {
                model.detailRouter.openCombo(combo, in: store.combos)
            } label: {
                rowContent(combo)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("favorites.combo.row.\(combo.id.uuidString)")

            Menu {
                Button {
                    model.openEditComboEditor(combo)
                } label: {
                    Label("编辑", systemImage: "pencil")
                }
                Button(role: .destructive) {
                    pendingDelete = combo
                } label: {
                    Label("删除", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(AppColors.textSecondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("组合操作")
            .accessibilityIdentifier("favorites.combo.menu.\(combo.id.uuidString)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(AppColors.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppColors.separator, lineWidth: 0.5))
    }

    private func rowContent(_ combo: ChartCombo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(AppColors.accent)
                Text(combo.name)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(combo.views.count) 视图")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(AppColors.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(AppColors.cardHoverBackground))
            }
            Text(combo.viewSummary)
                .font(.system(size: 11.5))
                .foregroundColor(AppColors.textSecondary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Text("点击进入联动多图")
                .font(.system(size: 10.5))
                .foregroundColor(AppColors.textTertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var emptyState: some View {
        MarketEmptyStateView(icon: "square.grid.2x2",
                             message: "暂无标的组合",
                             subtitle: "点击右上角 + 新增组合，配置联动多图各视图的标的与周期")
    }
}
