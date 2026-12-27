//
//  MarketChartAccountControl.swift
//  Kline
//
//  行情页工具条「K 线买卖点账户」入口与单选弹窗：
//  可选择「不看账户 / 全部账户 / 具体账户」，选择持久化并驱动 K 线主图买卖点。
//

import SwiftUI
import Combine

/// 工具条入口按钮（统一 IconButton；非「不看账户」时高亮）
struct MarketChartAccountButton: View {
    @ObservedObject private var store = MarketChartAccountStore.shared

    var body: some View {
        ToolbarIconButton(icon: "person.crop.circle",
                          label: "K线买卖点账户",
                          style: .normal,
                          isActive: store.selection != .off,
                          linkStyle: true,
                          accessibilityIdentifier: "market.chartAccount.entry") {
            MarketChartAccountRouter.shared.requestOpen()
        }
    }
}

/// 轻量路由：工具条按钮在更深层级，通过它请求页面弹出账户单选弹窗
@MainActor
final class MarketChartAccountRouter: ObservableObject {
    static let shared = MarketChartAccountRouter()
    @Published var isPickerPresented = false

    func requestOpen() { isPickerPresented = true }
    func close() {
        if isPickerPresented { isPickerPresented = false }
    }
}

/// 账户单选弹窗（统一 SelectionPopover）：不看账户 / 全部账户 / 各账户
struct MarketChartAccountPickerOverlay: View {
    @ObservedObject private var store = MarketChartAccountStore.shared
    @ObservedObject private var sim = SimStore.shared
    let onClose: () -> Void

    private enum Choice: Hashable, Identifiable {
        case off
        case all
        case account(UUID)

        var id: String {
            switch self {
            case .off: return "off"
            case .all: return "all"
            case .account(let id): return id.uuidString
            }
        }
    }

    private var choices: [Choice] {
        // 已归档（冻结）账户只在账户管理页查看，不出现在正常买卖点账户筛选中
        [.off, .all] + sim.activeAccounts.map { .account($0.id) }
    }

    private var selectedChoice: Choice {
        switch store.selection {
        case .off:
            return .off
        case .all:
            return .all
        case .account(let id):
            return sim.account(id: id) != nil ? .account(id) : .off
        }
    }

    var body: some View {
        SelectionPopover(
            title: "K线买卖点账户",
            items: choices,
            selection: selectedChoice,
            titleFor: { title(for: $0) },
            subtitleFor: { subtitle(for: $0) },
            showsDoneButton: true,
            onSelect: { choice in
                switch choice {
                case .off: store.select(.off)
                case .all: store.select(.all)
                case .account(let id): store.select(.account(id))
                }
            },
            onClose: onClose
        )
    }

    private func title(for choice: Choice) -> String {
        switch choice {
        case .off:
            return "不看账户"
        case .all:
            return "全部账户"
        case .account(let id):
            guard let acc = sim.account(id: id) else { return "未知账户" }
            return acc.isArchived ? "\(acc.name)（已归档）" : acc.name
        }
    }

    private func subtitle(for choice: Choice) -> String? {
        switch choice {
        case .off:
            return "K 线不显示买卖点"
        case .all:
            return "合并显示全部账户的模拟成交与交割单"
        case .account:
            return "显示该账户的模拟成交与交割单买卖点"
        }
    }
}
