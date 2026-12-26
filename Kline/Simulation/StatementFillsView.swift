//
//  StatementFillsView.swift
//  Kline
//
//  模拟页「交割单」管理页：展示手动填写 / 导入的历史成交记录，
//  支持手动新增、编辑、删除；通达信/同花顺导入入口先占位（点击提示暂未开放）。
//  交割单独立于模拟交易状态，只用于「当前持仓 / 历史持仓」与 K 线买卖点。
//

import SwiftUI

struct StatementFillsView: View {
    var onClose: () -> Void

    @ObservedObject private var store = StatementStore.shared
    @ObservedObject private var sim = SimStore.shared
    @State private var editorRequest: StatementEditorRequest? = nil
    @State private var showImportUnavailable = false
    @State private var pendingDelete: StatementFill? = nil

    private struct StatementEditorRequest: Identifiable {
        let id = UUID()
        let editing: StatementFill?
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if store.visibleFills.isEmpty {
                emptyState
            } else {
                listContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppColors.pageBackground.ignoresSafeArea())
        .fullScreenCover(item: $editorRequest) { req in
            StatementFillEditorView(editing: req.editing,
                                    initialAccountID: defaultAccountID,
                                    onClose: { editorRequest = nil })
        }
        .alert("导入交割单", isPresented: $showImportUnavailable) {
            Button("知道了", role: .cancel) { }
        } message: {
            Text("通达信 / 同花顺交割单导入暂未开放。")
        }
        .confirmationDialog("确认删除这条交割单？", isPresented: deleteDialogBinding,
                            titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let fill = pendingDelete { store.delete(id: fill.id) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            if let fill = pendingDelete {
                Text("\(fill.name) \(fill.direction.title) \(SimFormat.shares(fill.qty)) 股，删除后当前/历史持仓与 K 线买卖点会同步更新。")
            }
        }
    }

    private var defaultAccountID: UUID? {
        if let id = sim.queryAccountID, sim.activeAccounts.contains(where: { $0.id == id }) {
            return id
        }
        return sim.activeAccounts.first?.id
    }

    private var deleteDialogBinding: Binding<Bool> {
        Binding(get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } })
    }

    // MARK: - 顶部导航

    private var header: some View {
        ZStack {
            Text("交割单")
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
            HStack(spacing: 4) {
                Button(action: onClose) {
                    HStack(spacing: 2) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 15, weight: .semibold))
                        Text("返回")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .foregroundColor(AppColors.accent)
                    .padding(.horizontal, 8)
                    .frame(height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("statement.close")
                Spacer(minLength: 8)
                ToolbarIconButton(icon: "square.and.arrow.down",
                                  label: "导入交割单",
                                  style: .accent,
                                  accessibilityIdentifier: "statement.import") {
                    showImportUnavailable = true
                }
                ToolbarIconButton(icon: "plus",
                                  label: "手动填写交割单",
                                  style: .accent,
                                  accessibilityIdentifier: "statement.add") {
                    editorRequest = StatementEditorRequest(editing: nil)
                }
            }
            .padding(.horizontal, 8)
        }
        .frame(height: 52)
        .background(AppColors.pageBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5)
        }
    }

    // MARK: - 列表

    private var listContent: some View {
        let rows = store.visibleFillsSorted
        let buyCount = rows.filter { $0.direction == .buy }.count
        let sellCount = rows.count - buyCount
        return ScrollView {
            LazyVStack(spacing: 10) {
                summaryBanner(total: rows.count, buy: buyCount, sell: sellCount)
                ForEach(rows) { fill in
                    row(fill)
                }
                footerHint
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    private func summaryBanner(total: Int, buy: Int, sell: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppColors.accent)
            Text("共 \(total) 笔 · 买入 \(buy) · 卖出 \(sell)")
                .font(.system(size: 12))
                .foregroundColor(AppColors.textSecondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(AppColors.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(AppColors.separator, lineWidth: 0.5))
    }

    private var footerHint: some View {
        Text("交割单独立于模拟交易，不会改动模拟账户资金与委托；与模拟成交合并用于当前持仓、历史持仓和 K 线买卖点。")
            .font(.system(size: 11))
            .foregroundColor(AppColors.textTertiary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.top, 2)
    }

    private func row(_ fill: StatementFill) -> some View {
        HStack(alignment: .center, spacing: 6) {
            Button {
                editorRequest = StatementEditorRequest(editing: fill)
            } label: {
                rowContent(fill)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("statement.row.\(fill.id.uuidString)")

            Button {
                pendingDelete = fill
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(AppColors.textTertiary)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("删除交割单")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(AppColors.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppColors.separator, lineWidth: 0.5))
    }

    private func rowContent(_ fill: StatementFill) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                SimDirectionTag(direction: fill.direction)
                Text(fill.name)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
                Text(fill.code)
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(StatementFormat.price(fill.price))
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .foregroundColor(fill.direction.isBuy ? AppColors.marketUp : AppColors.marketDown)
                    .lineLimit(1)
            }
            HStack(spacing: 8) {
                Text(StatementFormat.date(fill.tradedAt))
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textSecondary)
                Text(sim.accountName(id: fill.accountID))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(AppColors.textSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(RoundedRectangle(cornerRadius: 4).fill(AppColors.cardHoverBackground))
                    .lineLimit(1)
                Text("\(SimFormat.shares(fill.qty)) 股")
                    .font(.system(size: 11))
                    .foregroundColor(AppColors.textPrimary)
                Spacer(minLength: 4)
                Text(SimFormat.amount(fill.amount))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(AppColors.textPrimary)
                    .lineLimit(1)
            }
            HStack(spacing: 8) {
                Text("费用 \(SimFormat.amount(fill.fee))")
                    .font(.system(size: 10.5))
                    .foregroundColor(AppColors.textTertiary)
                Text("来源 \(fill.source.title)")
                    .font(.system(size: 10.5))
                    .foregroundColor(AppColors.textTertiary)
                Spacer(minLength: 0)
                Text("点击编辑")
                    .font(.system(size: 10.5))
                    .foregroundColor(AppColors.textTertiary)
            }
        }
        .contentShape(Rectangle())
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 42, weight: .light))
                .foregroundColor(AppColors.textTertiary.opacity(0.75))
            Text("暂无交割单记录")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
            Text("点右上角「＋」手动填写；导入通达信 / 同花顺交割单功能即将开放。\n记录用于维护当前持仓 / 历史持仓与 K 线买卖点。")
                .font(.system(size: 12))
                .foregroundColor(AppColors.textSecondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.horizontal, 32)
            HStack(spacing: 10) {
                OutlineActionButton(title: "导入交割单", icon: "square.and.arrow.down") {
                    showImportUnavailable = true
                }
                OutlineActionButton(title: "手动填写", icon: "plus") {
                    editorRequest = StatementEditorRequest(editing: nil)
                }
            }
            .padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 空态按钮（描边胶囊）

private struct OutlineActionButton: View {
    let title: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                Text(title).font(.system(size: 13, weight: .semibold))
            }
            .foregroundColor(AppColors.accent)
            .padding(.horizontal, 14)
            .frame(height: 34)
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(AppColors.accent.opacity(0.7), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
