//
//  MarketChartAccountStore.swift
//  Kline
//
//  行情页 K 线买卖点的账户筛选状态（不看账户 / 全部账户 / 具体账户），
//  持久化到 UserDefaults（key: kline.market.chartAccountSelection），默认不看账户。
//

import Foundation
import Combine

@MainActor
final class MarketChartAccountStore: ObservableObject {
    static let shared = MarketChartAccountStore()

    private static let key = "kline.market.chartAccountSelection"

    @Published private(set) var selection: MarketChartAccountSelection

    private init() {
        selection = Self.loadSelection()
    }

    func select(_ value: MarketChartAccountSelection) {
        guard value != selection else { return }
        selection = value
        switch value {
        case .off:
            UserDefaults.standard.set("off", forKey: Self.key)
        case .all:
            UserDefaults.standard.set("all", forKey: Self.key)
        case .account(let id):
            UserDefaults.standard.set(id.uuidString, forKey: Self.key)
        }
    }

    private static func loadSelection() -> MarketChartAccountSelection {
        guard let raw = UserDefaults.standard.string(forKey: key) else { return .off }
        if raw == "off" { return .off }
        if raw == "all" { return .all }
        if let id = UUID(uuidString: raw) { return .account(id) }
        return .off
    }
}
