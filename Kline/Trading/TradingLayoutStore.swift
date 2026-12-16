//
//  TradingLayoutStore.swift
//  Kline
//
//  交易模块布局偏好：快捷面板与模拟页统一固定为方案 B，不再支持多方案切换。
//  枚举保留为单值（B），只用于读取方案标识与展示名称；不再读写 UserDefaults。
//

import Foundation
import Combine

// MARK: - 快捷面板布局方案

/// 快捷面板布局方案（固定为 B）
enum QuickPanelLayoutStyle: String, CaseIterable, Identifiable {
    case b = "B"

    var id: String { rawValue }

    /// 设置面板中的完整方案名
    var title: String { "B · 分页式面板" }

    /// 下拉触发按钮上的短名
    var shortTitle: String { rawValue }
}

// MARK: - 模拟页布局方案

/// 模拟页布局方案（固定为 B）
enum SimulationLayoutStyle: String, CaseIterable, Identifiable {
    case b = "B"

    var id: String { rawValue }

    /// 设置面板中的完整方案名
    var title: String { "B · 账户卡片 + 模块宫格" }

    /// 下拉触发按钮上的短名
    var shortTitle: String { rawValue }
}

// MARK: - 布局偏好仓库

/// 布局偏好仓库：统一固定为方案 B，不再支持多方案切换。
final class TradingLayoutStore: ObservableObject {
    static let shared = TradingLayoutStore()

    @Published private(set) var panelLayout: QuickPanelLayoutStyle = .b
    @Published private(set) var simulationLayout: SimulationLayoutStyle = .b

    private init() {}
}
