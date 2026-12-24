//
//  ChartComboEditorView.swift
//  Kline
//
//  「标的组合」配置弹窗（全屏模态页）：
//  组合名称 + 联动视图数量（2/3/4）+ 每个视图选择的标的与周期。
//  保存到 ChartComboStore，供「自选 → 标的组合」列表点击进入联动多图。
//

import SwiftUI

struct ChartComboEditorView: View {
    let editing: ChartCombo?
    var onClose: () -> Void

    @State private var nameText: String
    @State private var viewCount: Int
    @State private var drafts: [ComboViewDraft]
    @State private var errorText: String? = nil
    /// 当前正在选标的的视图下标（nil = 未打开搜索选择页）
    @State private var pickingIndex: Int? = nil
    @State private var pickerSearchText: String = ""
    @FocusState private var pickerSearchFocused: Bool

    private struct ComboViewDraft {
        var meta: MetaItem?
        var period: KlinePeriod
    }

    init(editing: ChartCombo?, onClose: @escaping () -> Void) {
        self.editing = editing
        self.onClose = onClose
        if let combo = editing {
            let sorted = combo.views.sorted { $0.index < $1.index }
            let n = max(2, min(4, sorted.count))
            var initial: [ComboViewDraft] = []
            for i in 0..<n {
                if i < sorted.count {
                    let v = sorted[i]
                    let meta = MetaItem(id: v.metaID, file: "", code: v.code,
                                        name: v.name, type: v.type, firstDate: nil, lastDate: nil)
                    initial.append(ComboViewDraft(meta: meta, period: v.period))
                } else {
                    let period = KlinePeriod.allCases[min(i, KlinePeriod.allCases.count - 1)]
                    initial.append(ComboViewDraft(meta: nil, period: period))
                }
            }
            _nameText = State(initialValue: combo.name)
            _viewCount = State(initialValue: n)
            _drafts = State(initialValue: initial)
        } else {
            let global = LinkedViewStore.shared
            let n = max(2, min(4, global.periods.count))
            var initial: [ComboViewDraft] = []
            for i in 0..<n {
                let period: KlinePeriod
                if global.periods.indices.contains(i) {
                    period = global.periods[i]
                } else {
                    period = KlinePeriod.allCases[min(i, KlinePeriod.allCases.count - 1)]
                }
                initial.append(ComboViewDraft(meta: nil, period: period))
            }
            _nameText = State(initialValue: "")
            _viewCount = State(initialValue: n)
            _drafts = State(initialValue: initial)
        }
    }

    private var isEditing: Bool { editing != nil }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        nameCard
                        countCard
                        SettingsSectionTitle("联动多图视图配置", horizontalPadding: 4, topPadding: 2)
                        ForEach(drafts.indices, id: \.self) { idx in
                            viewCard(index: idx)
                        }
                        Text("保存后点击该组合即可进入联动多图；在副图区域左右滑动可切换上一个 / 下一个组合。")
                            .font(.system(size: 11))
                            .foregroundColor(AppColors.textTertiary)
                            .padding(.horizontal, 4)
                        if let errorText {
                            Text(errorText)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(AppColors.statusError)
                                .padding(.horizontal, 4)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
            }
            .background(AppColors.pageBackground.ignoresSafeArea())

            if let idx = pickingIndex {
                symbolPickerOverlay(index: idx)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                    .zIndex(10)
            }
        }
    }

    // MARK: - 顶部导航

    private var header: some View {
        ZStack {
            Text(isEditing ? "编辑标的组合" : "新增标的组合")
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
            HStack(spacing: 8) {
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
                .accessibilityIdentifier("combo.editor.close")
                Spacer()
                Button(action: save) {
                    Text("保存")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(AppColors.accent)
                        .padding(.horizontal, 10)
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("combo.editor.save")
            }
            .padding(.horizontal, 8)
        }
        .frame(height: 52)
        .background(AppColors.pageBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5)
        }
    }

    // MARK: - 名称 / 视图数量

    private var nameCard: some View {
        HStack(spacing: 10) {
            Text("组合名称")
                .font(.system(size: 14))
                .foregroundColor(AppColors.textSecondary)
                .frame(width: 70, alignment: .leading)
            TextField("留空则按首个标的自动命名", text: $nameText)
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(AppColors.textPrimary)
                .onChange(of: nameText) { _ in if errorText != nil { errorText = nil } }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 50)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(AppColors.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppColors.separator, lineWidth: 0.5))
        .accessibilityIdentifier("combo.editor.name")
    }

    private var countCard: some View {
        HStack(spacing: 10) {
            Text("视图数量")
                .font(.system(size: 14))
                .foregroundColor(AppColors.textSecondary)
                .frame(width: 70, alignment: .leading)
            TradeSegmentedRow(options: [2, 3, 4].map { n in
                TradeSegOption(id: "\(n)", title: "\(n) 视图",
                               selected: viewCount == n,
                               accessibilityID: "combo.editor.viewCount.\(n)")
            }, height: 32) { id in
                if let n = Int(id) { setViewCount(n) }
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.cardHoverBackground))
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 50)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(AppColors.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppColors.separator, lineWidth: 0.5))
    }

    // MARK: - 单个视图配置卡片

    private func viewCard(index: Int) -> some View {
        let draft = drafts[index]
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("视图 \(index + 1)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                Spacer(minLength: 4)
                Text(draft.period.rawValue)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(AppColors.textSecondary)
            }
            .padding(.horizontal, 14)
            .frame(height: 38)

            cardDivider

            Button {
                openSymbolPicker(for: index)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(AppColors.textSecondary)
                    if let meta = draft.meta {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(meta.name)
                                .font(.system(size: 14, weight: .medium))
                                .foregroundColor(AppColors.textPrimary)
                                .lineLimit(1)
                            Text(meta.code)
                                .font(.system(size: 10.5))
                                .foregroundColor(AppColors.textSecondary)
                                .lineLimit(1)
                        }
                    } else {
                        Text("选择标的")
                            .font(.system(size: 14))
                            .foregroundColor(AppColors.textTertiary)
                    }
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(AppColors.textTertiary)
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("combo.editor.symbol.\(index)")

            cardDivider

            HStack(spacing: 10) {
                Text("周期")
                    .font(.system(size: 13))
                    .foregroundColor(AppColors.textSecondary)
                    .frame(width: 40, alignment: .leading)
                TradeSegmentedRow(options: KlinePeriod.allCases.map { p in
                    TradeSegOption(id: p.rawValue, title: p.rawValue,
                                   selected: draft.period == p,
                                   accessibilityID: "combo.editor.period.\(index).\(p.rawValue)")
                }, height: 30) { id in
                    if let p = KlinePeriod(rawValue: id) {
                        drafts[index].period = p
                    }
                }
                .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.cardHoverBackground))
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(AppColors.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppColors.separator, lineWidth: 0.5))
    }

    private var cardDivider: some View {
        Rectangle()
            .fill(AppColors.separator)
            .frame(height: 0.5)
            .padding(.leading, 14)
    }

    // MARK: - 标的搜索选择页

    private func openSymbolPicker(for index: Int) {
        pickerSearchText = ""
        withAnimation(.easeOut(duration: 0.18)) {
            pickingIndex = index
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            pickerSearchFocused = true
        }
    }

    private func closeSymbolPicker() {
        pickerSearchFocused = false
        pickerSearchText = ""
        withAnimation(.easeOut(duration: 0.18)) {
            pickingIndex = nil
        }
    }

    private func symbolPickerOverlay(index: Int) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: closeSymbolPicker) {
                    Text("取消")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(AppColors.accent)
                        .padding(.horizontal, 10)
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
                Text("视图 \(index + 1) · 选择标的")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(AppColors.textPrimary)
                Spacer()
                // 右侧对称占位，保证标题居中
                Text("取消").font(.system(size: 16, weight: .semibold)).opacity(0)
                    .padding(.horizontal, 10).frame(height: 44)
            }
            .padding(.horizontal, 8)
            .frame(height: 52)
            .background(AppColors.pageBackground)
            .overlay(alignment: .bottom) {
                Rectangle().fill(AppColors.separator).frame(height: 0.5)
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundColor(AppColors.textSecondary)
                TextField("搜索代码 / 名称", text: $pickerSearchText)
                    .font(.system(size: 14))
                    .foregroundColor(AppColors.textPrimary)
                    .focused($pickerSearchFocused)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                if !pickerSearchText.isEmpty {
                    Button {
                        pickerSearchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(AppColors.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.cardBackground))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppColors.separator, lineWidth: 0.5))
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            if pickerSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 26, weight: .light))
                        .foregroundColor(AppColors.textTertiary.opacity(0.7))
                    Text("输入代码或名称搜索全市场标的")
                        .font(.system(size: 12))
                        .foregroundColor(AppColors.textTertiary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                SearchContentView(searchText: $pickerSearchText) { meta in
                    drafts[index].meta = meta
                    if nameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        nameText = "\(meta.name)组合"
                    }
                    if errorText != nil { errorText = nil }
                    closeSymbolPicker()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(AppColors.pageBackground.ignoresSafeArea())
    }

    // MARK: - 保存

    private func setViewCount(_ n: Int) {
        let clamped = max(2, min(4, n))
        guard clamped != viewCount else { return }
        if clamped < drafts.count {
            drafts = Array(drafts.prefix(clamped))
        } else {
            let all = KlinePeriod.allCases
            while drafts.count < clamped {
                let idx = drafts.count
                let period = all.indices.contains(idx) ? all[idx] : .weekly
                drafts.append(ComboViewDraft(meta: nil, period: period))
            }
        }
        viewCount = clamped
    }

    private func save() {
        var invalidIndex: Int? = nil
        for (idx, draft) in drafts.enumerated() {
            if draft.meta == nil {
                invalidIndex = idx
                break
            }
        }
        if let idx = invalidIndex {
            errorText = "请为视图 \(idx + 1) 选择标的"
            return
        }
        let views: [LinkedViewConfig] = drafts.enumerated().compactMap { idx, draft in
            guard let meta = draft.meta else { return nil }
            return LinkedViewConfig(index: idx, metaID: meta.id,
                                    name: meta.name, code: meta.code, type: meta.type,
                                    period: draft.period)
        }
        guard !views.isEmpty else {
            errorText = "请至少配置一个视图"
            return
        }
        let name = nameText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let editing {
            _ = ChartComboStore.shared.update(id: editing.id, name: name, views: views)
        } else {
            _ = ChartComboStore.shared.add(name: name, views: views)
        }
        onClose()
    }
}
