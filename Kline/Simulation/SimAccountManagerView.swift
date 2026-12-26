//
//  SimAccountManagerView.swift
//  Kline
//
//  模拟交易「账户管理」全屏页：
//  - 活跃账户：点行进入详情，可修改名称 / 徽标单字 / 主题色、模拟银证转账（转入/转出）、
//    设为当前账户、重置账户、冻结（归档）、注销（永久删除）；
//  - 已归档账户（冻结）：只读展示，仅支持恢复启用 / 注销账户，且都需弹窗二次确认；
//  - 归档账户不再出现在账户卡/全部汇总，也不能交易、转账或修改资料。
//

import SwiftUI

// MARK: - 二次确认动作

private enum SimAccountConfirm: Identifiable {
    case archive(SimAccount)
    case restore(SimAccount)
    case reset(SimAccount)
    case delete(SimAccount)

    var id: String {
        switch self {
        case .archive(let a): return "archive-\(a.id.uuidString)"
        case .restore(let a): return "restore-\(a.id.uuidString)"
        case .reset(let a):   return "reset-\(a.id.uuidString)"
        case .delete(let a):  return "delete-\(a.id.uuidString)"
        }
    }

    var account: SimAccount {
        switch self {
        case .archive(let a), .restore(let a), .reset(let a), .delete(let a): return a
        }
    }

    var title: String {
        switch self {
        case .archive: return "冻结账户？"
        case .restore: return "恢复启用账户？"
        case .reset:   return "重置账户？"
        case .delete:  return "注销账户？"
        }
    }

    var message: String {
        let name = account.name
        switch self {
        case .archive(let a):
            return "冻结账户「\(name)」后，将不在账户卡与全部账户汇总中显示，且不能再交易、转账或修改资料；只能在「已归档账户」中查看，并可恢复启用或注销。当前持仓与历史记录会保留。"
        case .restore:
            return "恢复启用账户「\(name)」？恢复后可正常交易、转账与修改资料。"
        case .reset(let a):
            return "重置账户「\(name)」将清空该账户的持仓、委托、成交、资金流水与条件单，可用资金恢复为初始资金 \(SimFormat.amount0(a.initialCapital)) 元。此操作不可撤销。"
        case .delete:
            return "注销账户「\(name)」将永久删除该账户及其持仓、委托、成交、资金流水、条件单、操作日志与关联交割单，删除后不可恢复。"
        }
    }

    var confirmTitle: String {
        switch self {
        case .archive: return "确认冻结"
        case .restore: return "确认恢复"
        case .reset:   return "确认重置"
        case .delete:  return "确认注销"
        }
    }

    var isDestructive: Bool {
        switch self {
        case .archive, .reset, .delete: return true
        case .restore: return false
        }
    }
}

private let simAccountColorPalette: [String] = [
    "#1E5FA8", "#B4282E", "#1F6E4F", "#7C3AED",
    "#B45309", "#0F766E", "#BE185D", "#475569"
]

// MARK: - 全屏账户管理页

struct SimAccountManagerView: View {
    var onClose: () -> Void

    @ObservedObject private var store = SimStore.shared
    @State private var detailAccountID: UUID? = nil
    @State private var pendingConfirm: SimAccountConfirm? = nil
    @State private var toast: String? = nil
    @State private var toastToken = UUID()

    private var archivedAccounts: [SimAccount] {
        store.visibleAccounts.filter { $0.isArchived }
    }

    var body: some View {
        ZStack {
            AppColors.pageBackground.ignoresSafeArea()
            if let id = detailAccountID, let account = store.account(id: id), !account.isArchived {
                SimAccountDetailView(accountID: id,
                                     initialAccount: account,
                                     onBack: { detailAccountID = nil },
                                     onFinished: { detailAccountID = nil },
                                     onToast: { showToast($0) })
            } else {
                listPage
            }
        }
        .overlay(alignment: .top) { toastView }
    }

    private var listPage: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    sectionTitle("活跃账户", count: store.activeAccounts.count, hint: "点击账户进入管理")
                    if store.activeAccounts.isEmpty {
                        emptyHint("暂无活跃账户")
                    } else {
                        VStack(spacing: 10) {
                            ForEach(store.activeAccounts) { account in
                                activeAccountRow(account)
                            }
                        }
                    }

                    sectionTitle("已归档账户（冻结）", count: archivedAccounts.count,
                                 hint: "只读；仅可恢复启用或注销")
                    if archivedAccounts.isEmpty {
                        emptyHint("暂无已归档账户")
                    } else {
                        VStack(spacing: 10) {
                            ForEach(archivedAccounts) { account in
                                archivedAccountRow(account)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
        }
        .alert(pendingConfirm?.title ?? "确认操作", isPresented: Binding(
            get: { pendingConfirm != nil },
            set: { if !$0 { pendingConfirm = nil } }
        )) {
            if let confirm = pendingConfirm {
                if confirm.isDestructive {
                    Button(confirm.confirmTitle, role: .destructive) { perform(confirm) }
                } else {
                    Button(confirm.confirmTitle) { perform(confirm) }
                }
                Button("取消", role: .cancel) { pendingConfirm = nil }
            }
        } message: {
            Text(pendingConfirm?.message ?? "")
        }
    }

    private var header: some View {
        ZStack {
            Text("账户管理")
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
                .accessibilityIdentifier("sim.accountManager.close")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
        }
        .frame(height: 52)
        .background(AppColors.pageBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5)
        }
    }

    private func sectionTitle(_ title: String, count: Int, hint: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
            Text("\(count)")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(AppColors.textSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Capsule().fill(AppColors.cardHoverBackground))
            Spacer(minLength: 6)
            Text(hint)
                .font(.system(size: 11))
                .foregroundColor(AppColors.textTertiary)
                .lineLimit(1)
        }
    }

    private func emptyHint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundColor(AppColors.textTertiary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
            .background(RoundedRectangle(cornerRadius: 12).fill(AppColors.cardBackground))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(AppColors.separator, lineWidth: 0.5))
    }

    private func activeAccountRow(_ account: SimAccount) -> some View {
        let selected = store.selectedAccountID == account.id
        let summary = store.summary(accountID: account.id)
        return Button(action: { detailAccountID = account.id }) {
            HStack(spacing: 12) {
                badgeCircle(account, size: 36)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(account.name)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(AppColors.textPrimary)
                            .lineLimit(1)
                        if selected {
                            Text("当前")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(AppColors.accent)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(AppColors.accent.opacity(0.12)))
                        }
                    }
                    HStack(spacing: 10) {
                        Text("总资产 \(SimFormat.amount0(summary.totalAssets))")
                        Text("可用 \(SimFormat.amount0(summary.cash))")
                    }
                    .font(.system(size: 11.5))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(AppColors.textTertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 12).fill(AppColors.cardBackground))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(AppColors.separator, lineWidth: 0.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("sim.accountManager.active.\(account.id.uuidString)")
    }

    private func archivedAccountRow(_ account: SimAccount) -> some View {
        let summary = store.summary(accountID: account.id)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                badgeCircle(account, size: 36).opacity(0.65)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(account.name)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(AppColors.textPrimary)
                            .lineLimit(1)
                        Text("已冻结")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(AppColors.textTertiary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(AppColors.cardHoverBackground))
                    }
                    HStack(spacing: 10) {
                        Text("总资产 \(SimFormat.amount0(summary.totalAssets))")
                        Text("可用 \(SimFormat.amount0(summary.cash))")
                    }
                    .font(.system(size: 11.5))
                    .foregroundColor(AppColors.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                actionButton(title: "恢复启用", icon: "arrow.uturn.backward", destructive: false) {
                    pendingConfirm = .restore(account)
                }
                .accessibilityIdentifier("sim.accountManager.restore.\(account.id.uuidString)")
                actionButton(title: "注销账户", icon: "trash", destructive: true) {
                    pendingConfirm = .delete(account)
                }
                .accessibilityIdentifier("sim.accountManager.delete.\(account.id.uuidString)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(AppColors.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(AppColors.separator, lineWidth: 0.5))
    }

    private func badgeCircle(_ account: SimAccount, size: CGFloat) -> some View {
        Circle()
            .fill(Color(hex: account.colorHex) ?? AppColors.textTertiary)
            .frame(width: size, height: size)
            .overlay(
                Text(account.badge)
                    .font(.system(size: size * 0.42, weight: .bold))
                    .foregroundColor(.white)
            )
    }

    private func actionButton(title: String, icon: String, destructive: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 11, weight: .medium))
                Text(title).font(.system(size: 12, weight: .medium))
            }
            .foregroundColor(destructive ? AppColors.marketDown : AppColors.accent)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.pageBackground))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppColors.separator, lineWidth: 0.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func perform(_ confirm: SimAccountConfirm) {
        pendingConfirm = nil
        Task { @MainActor in
            switch confirm {
            case .restore(let account):
                await store.unarchiveAccount(id: account.id)
                showToast("已恢复启用账户「\(account.name)」")
            case .delete(let account):
                let ok = await store.deleteAccount(id: account.id)
                showToast(ok ? "已注销账户「\(account.name)」" : "注销失败，请重试")
            case .archive, .reset:
                break
            }
        }
    }

    private func showToast(_ text: String) {
        toast = text
        let token = UUID()
        toastToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [self] in
            if toastToken == token { toast = nil }
        }
    }

    @ViewBuilder
    private var toastView: some View {
        if let text = toast {
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.cardHoverBackground))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppColors.separator, lineWidth: 0.5))
                .shadow(color: Color.black.opacity(0.12), radius: 6, y: 2)
                .padding(.top, 58)
        }
    }
}

// MARK: - 账户详情 / 编辑

private struct SimAccountDetailView: View {
    let accountID: UUID
    let onBack: () -> Void
    let onFinished: () -> Void
    let onToast: (String) -> Void

    @ObservedObject private var store = SimStore.shared

    @State private var name: String
    @State private var badge: String
    @State private var colorHex: String
    @State private var transferDirection: Int = 0   // 0 转入 / 1 转出
    @State private var transferAmountText: String = ""
    @State private var isTransferring = false
    @State private var statusMessage: String? = nil
    @State private var statusIsError = false
    @State private var pendingConfirm: SimAccountConfirm? = nil

    init(accountID: UUID, initialAccount: SimAccount,
         onBack: @escaping () -> Void,
         onFinished: @escaping () -> Void,
         onToast: @escaping (String) -> Void) {
        self.accountID = accountID
        self.onBack = onBack
        self.onFinished = onFinished
        self.onToast = onToast
        _name = State(initialValue: initialAccount.name)
        _badge = State(initialValue: initialAccount.badge)
        _colorHex = State(initialValue: initialAccount.colorHex)
    }

    private var account: SimAccount? { store.account(id: accountID) }

    private var palette: [String] {
        if simAccountColorPalette.contains(colorHex) { return simAccountColorPalette }
        return [colorHex] + simAccountColorPalette
    }

    private var profileChanged: Bool {
        guard let account else { return false }
        return name.trimmingCharacters(in: .whitespacesAndNewlines) != account.name
            || badge.trimmingCharacters(in: .whitespacesAndNewlines) != account.badge
            || colorHex.uppercased() != account.colorHex.uppercased()
    }

    var body: some View {
        Group {
            if let account {
                content(account)
            } else {
                VStack(spacing: 10) {
                    Text("账户不存在或已注销")
                        .font(.system(size: 14))
                        .foregroundColor(AppColors.textSecondary)
                    Button("返回账户列表", action: onBack)
                        .foregroundColor(AppColors.accent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .alert(pendingConfirm?.title ?? "确认操作", isPresented: Binding(
            get: { pendingConfirm != nil },
            set: { if !$0 { pendingConfirm = nil } }
        )) {
            if let confirm = pendingConfirm {
                if confirm.isDestructive {
                    Button(confirm.confirmTitle, role: .destructive) { perform(confirm) }
                } else {
                    Button(confirm.confirmTitle) { perform(confirm) }
                }
                Button("取消", role: .cancel) { pendingConfirm = nil }
            }
        } message: {
            Text(pendingConfirm?.message ?? "")
        }
    }

    private func content(_ account: SimAccount) -> some View {
        let summary = store.summary(accountID: accountID)
        let selected = store.selectedAccountID == accountID
        return VStack(spacing: 0) {
            header(account)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    profileCard(account)
                    assetsCard(account, summary: summary)
                    transferCard(account)
                    lifecycleCard(account, selected: selected)
                    if let statusMessage {
                        Text(statusMessage)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(statusIsError ? AppColors.marketDown : AppColors.accent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 10).fill(AppColors.cardBackground))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(AppColors.separator, lineWidth: 0.5))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
        }
    }

    private func header(_ account: SimAccount) -> some View {
        ZStack {
            Text(account.name)
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, 70)
            HStack(spacing: 4) {
                Button(action: onBack) {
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
                .accessibilityIdentifier("sim.accountManager.detail.back")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
        }
        .frame(height: 52)
        .background(AppColors.pageBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(AppColors.separator).frame(height: 0.5)
        }
    }

    // MARK: 基础资料

    private func profileCard(_ account: SimAccount) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("基础资料")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
            HStack(spacing: 12) {
                Circle()
                    .fill(Color(hex: colorHex) ?? AppColors.textTertiary)
                    .frame(width: 44, height: 44)
                    .overlay(
                        Text(badge.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                             ? String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1))
                             : String(badge.prefix(1)))
                            .font(.system(size: 19, weight: .bold))
                            .foregroundColor(.white)
                    )
                VStack(alignment: .leading, spacing: 3) {
                    Text(account.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(AppColors.textPrimary)
                        .lineLimit(1)
                    Text("创建于 \(SimAccountDateFormatter.string(from: account.createdAt))")
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.textTertiary)
                }
                Spacer(minLength: 0)
            }

            labeledField("账户名称") {
                TextField("账户名称", text: $name)
                    .font(.system(size: 14))
                    .foregroundColor(AppColors.textPrimary)
                    .padding(.horizontal, 10)
                    .frame(height: 38)
                    .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.pageBackground))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppColors.separator, lineWidth: 0.5))
                    .accessibilityIdentifier("sim.accountManager.detail.name")
            }

            labeledField("徽标（单字）") {
                TextField("如：主", text: $badge)
                    .font(.system(size: 14))
                    .foregroundColor(AppColors.textPrimary)
                    .padding(.horizontal, 10)
                    .frame(height: 38)
                    .frame(maxWidth: 120, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.pageBackground))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppColors.separator, lineWidth: 0.5))
                    .onChange(of: badge) { newValue in
                        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed.count > 1 {
                            badge = String(trimmed.prefix(1))
                        }
                    }
                    .accessibilityIdentifier("sim.accountManager.detail.badge")
            }

            labeledField("主题色") {
                HStack(spacing: 10) {
                    ForEach(palette, id: \.self) { hex in
                        Button(action: { colorHex = hex }) {
                            Circle()
                                .fill(Color(hex: hex) ?? AppColors.textTertiary)
                                .frame(width: 28, height: 28)
                                .overlay {
                                    if hex.uppercased() == colorHex.uppercased() {
                                        Circle().stroke(AppColors.accent, lineWidth: 2)
                                            .padding(-3)
                                    }
                                }
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Button(action: saveProfile) {
                Text("保存资料")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 38)
                    .background(RoundedRectangle(cornerRadius: 9)
                        .fill(profileChanged ? AppColors.accent : AppColors.textTertiary.opacity(0.35)))
            }
            .buttonStyle(.plain)
            .disabled(!profileChanged)
            .accessibilityIdentifier("sim.accountManager.detail.save")
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(AppColors.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(AppColors.separator, lineWidth: 0.5))
    }

    private func labeledField<Content: View>(_ title: String,
                                             @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(AppColors.textSecondary)
            content()
        }
    }

    private func saveProfile() {
        Task { @MainActor in
            let ok = await store.updateAccountProfile(id: accountID, name: name,
                                                      badge: badge, colorHex: colorHex)
            guard ok else {
                statusMessage = "保存失败：账户不存在或已冻结"
                statusIsError = true
                onToast("保存失败")
                return
            }
            if let updated = store.account(id: accountID) {
                name = updated.name
                badge = updated.badge
                colorHex = updated.colorHex
            }
            statusMessage = "账户资料已保存"
            statusIsError = false
            onToast("已保存账户资料")
        }
    }

    // MARK: 资产概览

    private func assetsCard(_ account: SimAccount, summary: SimStore.SimAccountSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("资产概览")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
            assetRow("总资产", SimFormat.amount0(summary.totalAssets), sign: nil)
            assetRow("可用资金", SimFormat.amount0(summary.cash), sign: nil)
            assetRow("持仓市值", SimFormat.amount0(summary.marketValue), sign: nil)
            assetRow("本周盈亏", "\(SimFormat.signed0(summary.dayProfit))（\(SimFormat.pct(summary.dayProfitPct * 100))）",
                     sign: summary.dayProfit)
            assetRow("累计盈亏", "\(SimFormat.signed0(summary.totalProfit))（\(SimFormat.pct(summary.totalProfitPct * 100))）",
                     sign: summary.totalProfit)
            assetRow("初始资金", SimFormat.amount0(account.initialCapital), sign: nil)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(AppColors.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(AppColors.separator, lineWidth: 0.5))
    }

    private func assetRow(_ title: String, _ value: String, sign: Double?) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12))
                .foregroundColor(AppColors.textSecondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundColor(sign.map { $0 < 0 ? AppColors.marketDown : ($0 > 0 ? AppColors.marketUp : AppColors.textPrimary) } ?? AppColors.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    // MARK: 模拟银证转账

    private func transferCard(_ account: SimAccount) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("模拟银证转账")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)
            Picker("转账方向", selection: $transferDirection) {
                Text("转入（入金）").tag(0)
                Text("转出（出金）").tag(1)
            }
            .pickerStyle(.segmented)
            HStack(spacing: 8) {
                Text("金额")
                    .font(.system(size: 12))
                    .foregroundColor(AppColors.textSecondary)
                TextField("请输入金额", text: $transferAmountText)
                    .keyboardType(.decimalPad)
                    .font(.system(size: 14))
                    .foregroundColor(AppColors.textPrimary)
                    .padding(.horizontal, 10)
                    .frame(height: 38)
                    .background(RoundedRectangle(cornerRadius: 8).fill(AppColors.pageBackground))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(AppColors.separator, lineWidth: 0.5))
                    .accessibilityIdentifier("sim.accountManager.detail.transferAmount")
                Text("元")
                    .font(.system(size: 12))
                    .foregroundColor(AppColors.textSecondary)
            }
            Text(transferDirection == 0
                 ? "转入 = 模拟银证转入，增加可用资金并记录资金流水。"
                 : "转出 = 模拟银证转出，不超过可用资金 \(SimFormat.amount0(account.cash)) 元，并记录资金流水。")
                .font(.system(size: 11))
                .foregroundColor(AppColors.textTertiary)
            Button(action: submitTransfer) {
                Group {
                    if isTransferring {
                        ProgressView().progressViewStyle(CircularProgressViewStyle(tint: .white))
                    } else {
                        Text(transferDirection == 0 ? "确认转入" : "确认转出")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 38)
                .background(RoundedRectangle(cornerRadius: 9)
                    .fill(canSubmitTransfer ? AppColors.accent : AppColors.textTertiary.opacity(0.35)))
            }
            .buttonStyle(.plain)
            .disabled(!canSubmitTransfer || isTransferring)
            .accessibilityIdentifier("sim.accountManager.detail.transferSubmit")
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(AppColors.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(AppColors.separator, lineWidth: 0.5))
    }

    private var parsedTransferAmount: Double? {
        let raw = transferAmountText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: "")
        guard !raw.isEmpty,
              var decimal = Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX")),
              decimal > 0 else { return nil }
        var rounded = Decimal()
        NSDecimalRound(&rounded, &decimal, 2, .bankers)
        let value = NSDecimalNumber(decimal: rounded).doubleValue
        return value.isFinite && value > 0 ? value : nil
    }

    private var canSubmitTransfer: Bool {
        guard let amount = parsedTransferAmount else { return false }
        if transferDirection == 1 {
            guard let account else { return false }
            return amount <= account.cash + 0.000001
        }
        return true
    }

    private func submitTransfer() {
        guard let amount = parsedTransferAmount, let account else { return }
        if transferDirection == 1, amount > account.cash + 0.000001 {
            statusMessage = "转出金额不能超过可用资金"
            statusIsError = true
            return
        }
        let isDeposit = transferDirection == 0
        isTransferring = true
        Task { @MainActor in
            let ok: Bool
            if isDeposit {
                ok = await store.deposit(accountID: accountID, amount: amount)
            } else {
                ok = await store.withdraw(accountID: accountID, amount: amount)
            }
            isTransferring = false
            if ok {
                transferAmountText = ""
                statusMessage = isDeposit
                    ? "已转入 \(SimFormat.amount(amount)) 元，可用资金已更新"
                    : "已转出 \(SimFormat.amount(amount)) 元，可用资金已更新"
                statusIsError = false
                onToast(isDeposit ? "银证转入成功" : "银证转出成功")
            } else {
                statusMessage = isDeposit ? "转入失败，请检查引擎/金额后重试" : "转出失败，请检查可用资金/引擎后重试"
                statusIsError = true
            }
        }
    }

    // MARK: 生命周期

    private func lifecycleCard(_ account: SimAccount, selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("账户操作")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(AppColors.textPrimary)

            Button(action: {
                store.selectedAccountID = accountID
                statusMessage = "已设为当前账户"
                statusIsError = false
                onToast("已设为当前账户")
            }) {
                HStack(spacing: 8) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 14))
                        .foregroundColor(selected ? AppColors.accent : AppColors.textSecondary)
                    Text(selected ? "当前账户" : "设为当前账户")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(selected ? AppColors.textSecondary : AppColors.textPrimary)
                    Spacer(minLength: 0)
                }
                .frame(height: 38)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(selected)
            .accessibilityIdentifier("sim.accountManager.detail.setCurrent")

            insetDivider
            lifecycleRow(title: "冻结账户（归档）", icon: "snowflake",
                         subtitle: "归档后仅可查看、恢复启用或注销", color: AppColors.textPrimary) {
                pendingConfirm = .archive(account)
            }
            .accessibilityIdentifier("sim.accountManager.detail.archive")

            insetDivider
            lifecycleRow(title: "重置账户", icon: "arrow.counterclockwise",
                         subtitle: "清空持仓/委托/成交/流水/条件单，资金回到初始资金",
                         color: AppColors.marketDown) {
                pendingConfirm = .reset(account)
            }
            .accessibilityIdentifier("sim.accountManager.detail.reset")

            insetDivider
            lifecycleRow(title: "注销账户", icon: "trash",
                         subtitle: "永久删除账户及全部关联数据，不可恢复",
                         color: AppColors.marketDown) {
                pendingConfirm = .delete(account)
            }
            .accessibilityIdentifier("sim.accountManager.detail.delete")
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(AppColors.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(AppColors.separator, lineWidth: 0.5))
    }

    private var insetDivider: some View {
        Rectangle().fill(AppColors.separator).frame(height: 0.5)
    }

    private func lifecycleRow(title: String, icon: String, subtitle: String,
                              color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 14))
                    .foregroundColor(color)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundColor(color)
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundColor(AppColors.textTertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(AppColors.textTertiary)
            }
            .frame(minHeight: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func perform(_ confirm: SimAccountConfirm) {
        pendingConfirm = nil
        switch confirm {
        case .archive(let account):
            Task { @MainActor in
                await store.archiveAccount(id: account.id)
                onToast("已冻结账户「\(account.name)」")
                onBack()
            }
        case .reset(let account):
            Task { @MainActor in
                await store.resetAccount(id: account.id)
                statusMessage = "账户已重置，可用资金恢复为初始资金"
                statusIsError = false
                onToast("已重置账户")
            }
        case .delete(let account):
            Task { @MainActor in
                let ok = await store.deleteAccount(id: account.id)
                if ok {
                    onToast("已注销账户「\(account.name)」")
                    onFinished()
                } else {
                    statusMessage = "注销失败，请重试"
                    statusIsError = true
                }
            }
        case .restore:
            break
        }
    }
}

private enum SimAccountDateFormatter {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    static func string(from date: Date) -> String {
        formatter.string(from: date)
    }
}
