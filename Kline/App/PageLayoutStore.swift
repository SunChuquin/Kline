//
//  PageLayoutStore.swift
//  Kline
//
//  页面布局偏好：自选页 / 行情页 / 首页统一固定为方案 B，不再支持多方案切换。
//  枚举保留为单值（B），只用于读取方案标识与展示名称；不再读写 UserDefaults。
//

import Foundation
import Combine

// MARK: - 自选页布局方案

/// 自选页布局方案（固定为 B）
enum FavoritesLayoutStyle: String, CaseIterable, Identifiable {
    case b = "B"

    var id: String { rawValue }

    /// 设置面板中的完整方案名
    var title: String { "B · 分组侧栏 + 表格工作区" }

    /// 下拉触发按钮上的短名
    var shortTitle: String { rawValue }
}

// MARK: - 行情页布局方案

/// 行情页布局方案（固定为 B）
enum MarketLayoutStyle: String, CaseIterable, Identifiable {
    case b = "B"

    var id: String { rawValue }

    /// 设置面板中的完整方案名
    var title: String { "B · 分类侧栏 + 表格" }

    /// 下拉触发按钮上的短名
    var shortTitle: String { rawValue }
}

// MARK: - 首页布局方案

/// 首页布局方案（固定为 B）
enum HomeLayoutStyle: String, CaseIterable, Identifiable {
    case b = "B"

    var id: String { rawValue }

    /// 设置面板中的完整方案名
    var title: String { "B · 横滑入口 + 卡片网格（默认）" }

    /// 下拉触发按钮上的短名
    var shortTitle: String { rawValue }
}

// MARK: - 布局偏好仓库

/// 页面布局偏好仓库：统一固定为方案 B，不再支持多方案切换。
final class PageLayoutStore: ObservableObject {
    static let shared = PageLayoutStore()

    @Published private(set) var favoritesLayout: FavoritesLayoutStyle = .b
    @Published private(set) var marketLayout: MarketLayoutStyle = .b
    @Published private(set) var homeLayout: HomeLayoutStyle = .b

    private init() {}
}
