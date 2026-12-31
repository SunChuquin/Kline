//
//  HomeLayoutScaffold.swift
//  Kline
//
//  首页 B/C/D 硬编码布局共用骨架与入口动作映射：
//  HomeLayoutScaffold 统一「标题栏 + 分隔线 + 快捷入口行 + 滚动内容区」，
//  HomeEntryActions 统一三档的 perform(_:) 与 openDetail 映射。
//

import SwiftUI

// MARK: - 首页入口动作集合

struct HomeEntryActions {
    let onSelectTab: (Int) -> Void
    let onSearch: () -> Void
    let onOpenFormula: (FormulaKind) -> Void
    let onOpenCondOrder: () -> Void
    let onOpenAlertRecords: () -> Void
    let onOpenLayoutEditor: () -> Void
    let onOpenLANSync: () -> Void
    let onOpenPythonLab: () -> Void
    let onProfile: () -> Void

    /// 快捷入口动作映射（三档一致）
    func perform(_ kind: HomeEntryKind) {
        switch kind {
        case .search: onSearch()
        case .tech, .picker, .strategy:
            if let fk = kind.formulaKind { onOpenFormula(fk) }
        case .condOrder: onOpenCondOrder()
        case .profile: onProfile()
        case .alertRecords: onOpenAlertRecords()
        case .training: TrainingSetupRouter.shared.isPresented = true
        case .blindWeekly, .blindMonthly, .blindQuarterly, .blindTraining:
            // 双盲训练不走设置窗：点击入口立即随机抽取标的与起始日，直接进入对应布局的训练图表
            // 周/月/季双盲固定单图周期；联动双盲沿用联动多图布局
            let period = kind.blindFixedPeriod
            Task { @MainActor in _ = await TrainingSessionController.shared.beginBlindRandom(period: period) }
        case .layoutEditor: onOpenLayoutEditor()
        case .lanSync: onOpenLANSync()
        case .pythonLab: onOpenPythonLab()
        }
    }

    /// 打开 K 线详情（与行情 / 自选页同机制，带上当前列表作为副图切换上下文）
    func openDetail(_ meta: MetaItem, in context: [MetaItem]) {
        DetailRouter.shared.open(meta, in: context)
    }
}

// MARK: - 首页布局骨架

struct HomeLayoutScaffold<Content: View>: View {
    let onProfile: () -> Void
    let onTapEntry: (HomeEntryKind) -> Void
    private let content: Content

    init(onProfile: @escaping () -> Void,
         onTapEntry: @escaping (HomeEntryKind) -> Void,
         @ViewBuilder content: () -> Content) {
        self.onProfile = onProfile
        self.onTapEntry = onTapEntry
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            HomeHeaderBar(onProfile: onProfile)
            Divider()

            // 横滑快捷入口行（8 项 chip 合计宽度 > 1024pt，横屏下天然需要左右拖动）
            QuickEntryRow(items: HomeEntryKind.allCases.map(\.quickEntryItem)) { item in
                if let kind = HomeEntryKind(rawValue: item.id) {
                    onTapEntry(kind)
                }
            }

            ScrollView {
                VStack(spacing: 12) {
                    content
                }
                .padding(16)
            }
        }
    }
}
