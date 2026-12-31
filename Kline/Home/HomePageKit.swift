//
//  HomePageKit.swift
//  Kline
//
//  首页共享骨架：本文件只保留入口清单与浮层（HomeEntryKind / HomeOverlayTarget / HomeOverlays /
//  homeOverlays(...)）；标题栏、横滑入口行、快捷入口卡片、搜索模式视图等控件已拆到 Widgets/ 下。
//  设计要点：
//  - 入口文案 / 图标 / 语义色统一由 HomeEntryKind 提供，三档共用同一份清单，各档只做组合；
//  - 入口与底部导航栏重复的三项（自选 / 行情 / 模拟）已按用户反馈剔除，只留首页独有的入口；
//  - 入口控件只接收闭包（onTap / onProfile），不持任何状态、不发命令，
//    状态与跳转（搜索 / 公式分段 / 条件单 / 个人中心）统一由容器 HomeView 注入；
//  - 颜色全部走语义色（AppColors.pageBackground / AppColors.cardBackground / AppColors.textPrimary / AppColors.textSecondary），
//    深色模式自动适配；可点击元素命中区均 ≥ 44pt，且高度固定（点击与切档不抖动）。
//

import SwiftUI

// MARK: - 入口清单（三档共用同一份数据）

/// 首页入口类型：名称 / 说明 / 图标 / 语义色 / 公式分段。
/// 只收首页独有入口（自选 / 行情 / 模拟与底部导航栏重复，已剔除）。
enum HomeEntryKind: String, CaseIterable, Identifiable {
    case search
    case tech
    case picker
    case strategy
    case condOrder
    case profile
    /// 触发记录（条件单触发历史，AlertRecordView）
    case alertRecords
    /// 单人训练（TrainingSetupSheet）
    case training
    /// 周线单图双盲训练（固定周线单图，隐藏标的名称/代码与时间轴）
    case blindWeekly
    /// 月线单图双盲训练（固定月线单图，隐藏标的名称/代码与时间轴）
    case blindMonthly
    /// 季线单图双盲训练（固定季线单图，隐藏标的名称/代码与时间轴）
    case blindQuarterly
    /// 联动双盲训练（沿用联动多图布局，隐藏标的名称/代码与时间轴；保留旧 rawValue 兼容已保存布局）
    case blindTraining
    /// 布局编辑器（PageLayoutEditorView）
    case layoutEditor
    /// 联机同步（局域网设备间同步，LANSyncView）
    case lanSync
    /// Python 引擎实验室（PythonEngineLabView，调试页）
    case pythonLab

    var id: String { rawValue }

    /// 入口名称
    var title: String {
        switch self {
        case .search: return "搜索标的"
        case .tech: return "技术指标"
        case .picker: return "选股指标"
        case .strategy: return "交易策略"
        case .condOrder: return "条件单"
        case .profile: return "个人中心"
        case .alertRecords: return "触发记录"
        case .training: return "单人训练"
        case .blindWeekly: return "周线双盲"
        case .blindMonthly: return "月线双盲"
        case .blindQuarterly: return "季线双盲"
        case .blindTraining: return "联动双盲"
        case .layoutEditor: return "布局编辑"
        case .lanSync: return "联机同步"
        case .pythonLab: return "引擎实验室"
        }
    }

    /// 入口说明（横滑 chip 的副标题）
    var subtitle: String {
        switch self {
        case .search: return "按名称 / 代码检索"
        case .tech: return "主图叠加与副图指标"
        case .picker: return "全市场跑选股"
        case .strategy: return "策略与历史回测"
        case .condOrder: return "监控与触发下单"
        case .profile: return "主题与页面布局"
        case .alertRecords: return "条件单触发历史"
        case .training: return "逐根复盘历史行情"
        case .blindWeekly: return "周线单图 · 隐藏标的与时间轴"
        case .blindMonthly: return "月线单图 · 隐藏标的与时间轴"
        case .blindQuarterly: return "季线单图 · 隐藏标的与时间轴"
        case .blindTraining: return "联动多图 · 隐藏标的与时间轴"
        case .layoutEditor: return "自定义四档页面布局"
        case .lanSync: return "局域网设备间同步"
        case .pythonLab: return "Python 引擎下载与调试"
        }
    }

    /// SF Symbol 图标名
    var icon: String {
        switch self {
        case .search: return "magnifyingglass"
        case .tech: return "function"
        case .picker: return "line.3.horizontal.decrease.circle"
        case .strategy: return "chart.xyaxis.line"
        case .condOrder: return "bell.badge"
        case .profile: return "person.circle"
        case .alertRecords: return "clock.arrow.circlepath"
        case .training: return "graduationcap"
        case .blindWeekly, .blindMonthly, .blindQuarterly, .blindTraining: return "eye.slash"
        case .layoutEditor: return "square.grid.3x3"
        case .lanSync: return "arrow.triangle.2.circlepath.circle"
        case .pythonLab: return "terminal"
        }
    }

    /// 语义色（自适应深浅色，不写死具体色值）
    var tint: Color {
        switch self {
        case .search: return AppColors.accent
        case .tech: return .purple
        case .picker: return .orange
        case .strategy: return .teal
        case .condOrder: return AppColors.statusWarning
        case .profile: return AppColors.accent
        case .alertRecords: return .pink
        case .training: return AppColors.statusSuccess
        case .blindWeekly, .blindMonthly, .blindQuarterly, .blindTraining: return AppColors.accent
        case .layoutEditor: return .indigo
        case .lanSync: return .cyan
        case .pythonLab: return .mint
        }
    }

    /// 公式类入口对应的公式管理中心分段（非公式入口为 nil）
    var formulaKind: FormulaKind? {
        switch self {
        case .tech: return .tech
        case .picker: return .picker
        case .strategy: return .strategy
        case .search, .condOrder, .profile, .alertRecords, .training,
             .blindWeekly, .blindMonthly, .blindQuarterly, .blindTraining,
             .layoutEditor, .lanSync, .pythonLab: return nil
        }
    }

    /// 双盲入口对应的固定单周期；联动双盲返回 nil（沿用联动多图布局）
    var blindFixedPeriod: KlinePeriod? {
        switch self {
        case .blindWeekly: return .weekly
        case .blindMonthly: return .monthly
        case .blindQuarterly: return .quarterly
        default: return nil
        }
    }
}

// MARK: - 浮层（单一呈现目标，三档共用）

/// 首页浮层的单一呈现目标：公式管理中心（按分段）/ 条件单管理页。
/// 用单一 target 枚举而非多个 Bool：类型上保证同时只呈现一个，切换时自然替换。
/// 注：布局编辑器不在其中——它要盖住底部导航栏，由 `ContentView` 根层用
/// `HomeLayoutEditorRouter` 呈现（见 PageLayoutEditorView.swift）。
enum HomeOverlayTarget: Identifiable, Equatable {
    case formula(FormulaKind)
    case condOrder
    case alertRecords
    case lanSync
    case pythonLab

    var id: String {
        switch self {
        case .formula(let kind): return "formula.\(kind.rawValue)"
        case .condOrder: return "condOrder"
        case .alertRecords: return "alertRecords"
        case .lanSync: return "lanSync"
        case .pythonLab: return "pythonLab"
        }
    }
}

/// 首页浮层容器：公式管理中心 / 条件单管理页都是全屏页面（铺满，无遮罩），关闭走页内「返回」。
/// 与个人中心同做法：挂在页面根视图上，避免被列表 ScrollView 裁剪。
struct HomeOverlays: ViewModifier {
    @Binding var target: HomeOverlayTarget?

    func body(content: Content) -> some View {
        content
            .overlay {
                if let t = target {
                    ZStack {
                        switch t {
                        case .formula(let kind):
                            // `.id`：切分段（技术 / 选股 / 策略）时重建页面，让初始分段真正生效
                            FormulaCenterView(initialKind: kind, onClose: { target = nil })
                                .id(t.id)
                        case .condOrder:
                            SimCondListView(accountID: nil, onClose: { target = nil })
                        case .alertRecords:
                            AlertRecordView(onClose: { target = nil })
                        case .lanSync:
                            // 联机同步：全屏页面（铺满，无遮罩），关闭走页内「返回」
                            LANSyncView(onClose: { target = nil })
                        case .pythonLab:
                            // Python 引擎实验室：全屏页面（铺满，无遮罩），关闭走页内「返回」
                            PythonEngineLabView(onClose: { target = nil })
                        }
                    }
                    .transition(.opacity)
                    .zIndex(1000)
                }
            }
    }
}

extension View {
    /// 挂载首页浮层（公式管理中心 / 条件单管理页；三档共用）
    func homeOverlays(target: Binding<HomeOverlayTarget?>) -> some View {
        modifier(HomeOverlays(target: target))
    }
}