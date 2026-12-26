//
//  StatementFillEditorView.swift
//  Kline
//
//  手动填写 / 编辑交割单表单页（模拟页「交割单」内二级全屏页）：
//  账户 / 证券代码（自动匹配名称）/ 方向 / 成交日期 / 成交价格 / 成交数量 / 手续费。
//  金额与费用采用 Decimal 计算 + 银行家舍入，校验失败不写任何数据。
//

import SwiftUI

struct StatementFillEditorView: View {
    let editing: StatementFill?
    let preferredAccountID: UUID?
    var onClose: () -> Void

    @ObservedObject private var store = StatementStore.shared
    @ObservedObject private var sim = SimStore.shared
    @ObservedObject private var db = DatabaseManager.shared

    @State private var accountID: UUID?
    @State private var codeText: String
    @State private var direction: SimOrderDirection
    @State private var tradedAt: Date
    @State private var priceText: String
    @State private var qtyText: String
    @State private var feeText: String
    @State private var errorText: String? = nil
    @State private var showAccountPicker = false

    init(editing: StatementFill?, initialAccountID: UUID?, onClose: @escaping () -> Void) {
        self.editing = editing
        self.preferredAccountID = initialAccountID
        self.onClose = onClose
        if let fill = editing {
            _accountID = State(initialValue: fill.accountID)
            _codeText = State(initialValue: fill.code)
            _direction = State(initialValue: fill.direction)
            _tradedAt = State(initialValue: fill.tradedAt)
            _priceText = State(initialValue: StatementFormat.inputNumber(fill.price))
            _qtyText = State(initialValue: "\(fill.qty)")
            _feeText = State(initialValue: StatementFormat.inputNumber(fill.fee))
        } else {
            _accountID = State(initialValue: initialAccountID)
            _codeText = State(initialValue: "")
            _direction = State(initialValue: .buy)
            _tradedAt = State(initialValue: Date())
            _priceText = State(initialValue: "")
            _qtyText = State(initialValue: "100")
            _feeText = State(initialValue: "0")
        }
    }

    private var isEditing: Bool { editing != nil }

    private struct AccountOption: Identifiable, Hashable {
        let id: UUID
        let name: String
        let archived: Bool
    }

    private var accountOptions: [AccountOption] {
        var options = sim.visibleAccounts
            .filter { !$0.isArchived }
            .map { AccountOption(id: $0.id, name: $0.name, archived: false) }
        // 编辑归档账户的历史记录时保留该账户选项，避免回显丢失
        if let id = accountID, !options.contains(where: { $0.id == id }),
           let acc = sim.account(id: id) {
            options.append(AccountOption(id: acc.id, name: acc.name, archived: acc.isArchived))
        }
        return options
    }

    private var selectedAccountOption: AccountOption? {
        accountOptions.first { $0.id == accountID }
    }

    private var resolvedMeta: MetaItem? {
        StatementStore.resolveMeta(codeInput: codeText, allMeta: db.metaList)
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        formCard(rows: [
                            AnyView(accountRow),
                            AnyView(codeRow),
                            AnyView(directionRow),
                            AnyView(dateRow)
                        ])
                        formCard(rows: [
                            AnyView(priceRow),
                            AnyView(qtyRow),
                            AnyView(feeRow)
                        ])
                        Text("金额由成交价格 × 数量自动计算；买入记入当前持仓，卖出后清仓自动转为历史持仓。")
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

            if showAccountPicker, let selected = selectedAccountOption {
                SelectionPopover(
                    title: "选择账户",
                    items: accountOptions,
                    selection: selected,
                    titleFor: { $0.name },
                    subtitleFor: { $0.archived ? "已归档" : "交割单记入该账户" },
                    showsDoneButton: true,
                    onSelect: { option in
                        accountID = option.id
                    },
                    onClose: { showAccountPicker = false }
                )
            }
        }
        .onAppear {
            guard editing == nil else { return }
            if let id = accountID, sim.activeAccounts.contains(where: { $0.id == id }) { return }
            if let id = preferredAccountID, sim.activeAccounts.contains(where: { $0.id == id }) {
                accountID = id
            } else {
                accountID = sim.activeAccounts.first?.id
            }
        }
    }

    // MARK: - 顶部导航

    private var header: some View {
        ZStack {
            Text(isEditing ? "编辑交割单" : "手动填写交割单")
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
                .accessibilityIdentifier("statement.editor.close")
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
                .accessibilityIdentifier("statement.editor.save")
            }
            .padding(.horizontal, 8)
        }
        .frame(height: 52)
        .background(AppColors.pageBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5)
        }
    }

    // MARK: - 表单卡片

    private func formCard(rows: [AnyView]) -> some View {
        VStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { idx in
                rows[idx]
                if idx < rows.count - 1 {
                    Rectangle()
                        .fill(AppColors.separator)
                        .frame(height: 0.5)
                        .padding(.leading, 14)
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(AppColors.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(AppColors.separator, lineWidth: 0.5))
    }

    private func rowLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 14))
            .foregroundColor(AppColors.textSecondary)
            .frame(width: 70, alignment: .leading)
    }

    private func rowShell<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            content()
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 50)
    }

    private var accountRow: some View {
        Button {
            if selectedAccountOption != nil { showAccountPicker = true }
        } label: {
            rowShell {
                rowLabel("账户")
                Text(selectedAccountOption?.name ?? "请先新建账户")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(accountID == nil ? AppColors.textTertiary : AppColors.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(AppColors.textTertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("statement.editor.account")
    }

    private var codeRow: some View {
        rowShell {
            rowLabel("证券代码")
            VStack(alignment: .leading, spacing: 3) {
                TextField("如 600519 或 600519.SH", text: $codeText)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(AppColors.textPrimary)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .keyboardType(.asciiCapable)
                    .onChange(of: codeText) { _ in
                        if errorText != nil { errorText = nil }
                    }
                if let meta = resolvedMeta {
                    Text("\(meta.name) · \(meta.type)")
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.textSecondary)
                        .lineLimit(1)
                } else if !codeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text("未匹配到标的")
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.statusError)
                } else {
                    Text("输入代码后自动匹配名称")
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.textTertiary)
                }
            }
        }
        .accessibilityIdentifier("statement.editor.code")
    }

    private var directionRow: some View {
        rowShell {
            rowLabel("方向")
            TradeSegmentedRow(options: [
                TradeSegOption(id: "buy", title: "买入", tint: AppColors.marketUp,
                               selected: direction == .buy, accessibilityID: "statement.editor.dir.buy"),
                TradeSegOption(id: "sell", title: "卖出", tint: AppColors.marketDown,
                               selected: direction == .sell, accessibilityID: "statement.editor.dir.sell")
            ], height: 32) { id in
                direction = id == "sell" ? .sell : .buy
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.cardHoverBackground))
        }
    }

    private var dateRow: some View {
        rowShell {
            rowLabel("成交日期")
            Spacer(minLength: 0)
            DatePicker("", selection: $tradedAt, in: ...Date(), displayedComponents: .date)
                .labelsHidden()
                .datePickerStyle(.compact)
        }
        .accessibilityIdentifier("statement.editor.date")
    }

    private var priceRow: some View {
        rowShell {
            rowLabel("成交价格")
            TextField("0.00", text: $priceText)
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(AppColors.textPrimary)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .onChange(of: priceText) { _ in if errorText != nil { errorText = nil } }
            Text("元")
                .font(.system(size: 12))
                .foregroundColor(AppColors.textSecondary)
        }
        .accessibilityIdentifier("statement.editor.price")
    }

    private var qtyRow: some View {
        rowShell {
            rowLabel("成交数量")
            TextField("100", text: $qtyText)
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(AppColors.textPrimary)
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .onChange(of: qtyText) { _ in if errorText != nil { errorText = nil } }
            Text("股")
                .font(.system(size: 12))
                .foregroundColor(AppColors.textSecondary)
        }
        .accessibilityIdentifier("statement.editor.qty")
    }

    private var feeRow: some View {
        rowShell {
            rowLabel("手续费")
            TextField("0", text: $feeText)
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(AppColors.textPrimary)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .onChange(of: feeText) { _ in if errorText != nil { errorText = nil } }
            Text("元")
                .font(.system(size: 12))
                .foregroundColor(AppColors.textSecondary)
        }
        .accessibilityIdentifier("statement.editor.fee")
    }

    // MARK: - 保存

    private func save() {
        guard let accountID else {
            errorText = StatementError.invalidAccount.errorDescription
            return
        }
        guard let meta = resolvedMeta else {
            errorText = StatementError.invalidCode.errorDescription
            return
        }
        guard let price = parseDecimal(priceText, allowEmpty: false), price > 0 else {
            errorText = "请输入大于 0 的成交价格（最多 4 位小数）"
            return
        }
        guard fractionalDigits(priceText) <= 4 else {
            errorText = "成交价格最多支持 4 位小数"
            return
        }
        let qtyClean = qtyText.replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let qty = Int(qtyClean), qty > 0 else {
            errorText = StatementError.invalidQty.errorDescription
            return
        }
        let feeInput = feeText.trimmingCharacters(in: .whitespacesAndNewlines)
        let fee: Decimal
        if feeInput.isEmpty {
            fee = 0
        } else {
            guard let parsedFee = parseDecimal(feeInput, allowEmpty: true), parsedFee >= 0,
                  fractionalDigits(feeInput) <= 4 else {
                errorText = "手续费不能为负数，且最多支持 4 位小数"
                return
            }
            fee = parsedFee
        }
        do {
            if let editing {
                try store.updateManual(id: editing.id, accountID: accountID, meta: meta,
                                       direction: direction, price: price, qty: qty,
                                       fee: fee, tradedAt: tradedAt)
            } else {
                try store.addManual(accountID: accountID, meta: meta, direction: direction,
                                    price: price, qty: qty, fee: fee, tradedAt: tradedAt)
            }
            onClose()
        } catch let err as StatementError {
            errorText = err.errorDescription
        } catch {
            errorText = "保存失败：\(error.localizedDescription)"
        }
    }

    /// 严格解析非负十进制数（不接受科学计数法、负数、多个小数点）
    private func parseDecimal(_ raw: String, allowEmpty: Bool) -> Decimal? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: "")
        if cleaned.isEmpty {
            return allowEmpty ? 0 : nil
        }
        guard cleaned.range(of: #"^[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil else {
            return nil
        }
        return Decimal(string: cleaned, locale: Locale(identifier: "en_US_POSIX"))
    }

    private func fractionalDigits(_ raw: String) -> Int {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: "")
        guard let dot = cleaned.firstIndex(of: ".") else { return 0 }
        return cleaned.distance(from: cleaned.index(after: dot), to: cleaned.endIndex)
    }
}
