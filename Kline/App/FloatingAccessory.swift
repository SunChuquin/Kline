//
//  FloatingAccessory.swift
//  Kline
//
//  快捷交易面板（FloatingAccessoryPanel）：由 K 线详情页工具栏「快捷交易」入口打开，
//  样式与内容沿用原悬浮按钮承载的底部面板（A / B / C 三套布局 + 训练态面板）。
//  原小悬浮按钮已移除；大悬浮按钮（FloatingAccessoryWheel）与共用几何见
//  FloatingAccessoryWheel.swift / FloatingAccessoryShared.swift。
//

import SwiftUI
import Combine

// MARK: - 快捷交易面板布局

/// 快捷交易面板覆盖高度偏好：图表上报「主图底边到屏幕底边」的高度（= 全部副图区域），
/// 多图取最大值，主图放大 / 无副图上报 -1（面板回退默认高度）。
struct QuickPanelSubchartHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = -1
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let v = nextValue()
        if v > value { value = v }
    }
}

/// 快捷交易面板布局共享状态：仅承载低频几何值（图表面板高度、屏幕旋转时变化），
/// 由 KlineDetailView 上报、FloatingAccessoryPanel 读取（只观察它、不牵动根视图）。
@MainActor
final class QuickPanelLayout: ObservableObject {
    static let shared = QuickPanelLayout()
    /// 主图底边到屏幕底边的高度（= 所有副图区域高度）；nil = 未测量 / 主图放大
    @Published private(set) var subchartHeight: CGFloat?

    private init() {}

    func setSubchartHeight(_ value: CGFloat?) {
        if let old = subchartHeight, let new = value, abs(old - new) < 0.5 { return }
        if subchartHeight == nil && value == nil { return }
        subchartHeight = value
    }
}

// MARK: - 底部面板

/// 悬浮按钮点开的快捷交易工作台：贴底面板（只圆顶部两角，底边直达物理屏幕底边），
/// 顶部标题栏（图标 + 标题 + 纯图标关闭按钮）+ 内容区（交易/持仓/委托 + 底部固定确认区）。
/// 训练态切换为训练下单面板；正常态走 QuickPanelBView 工作台。
struct FloatingAccessoryPanel: View {
    let onClose: () -> Void

    /// 训练态：面板整体切到训练下单面板，标题与内容随之变化
    @ObservedObject private var training = TrainingSessionController.shared
    /// 正常态快捷交易控制条固定高度（三行内容一次性完整展示、无需滚动；持仓/委托在自身区域滚动）
    private let compactControlHeight: CGFloat = 190
    /// 训练态与正常态共用同一高度（顶部仅保留一体化导航，交易页不滚动，持仓/委托内部滚动）
    private let trainingControlHeight: CGFloat = 190

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                if training.isActive {
                    // 训练态与快捷交易共用同一套极简控制条布局（标题/导航/三行交易区内置）
                    QuickTrainingPanelView(onClose: onClose)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    QuickPanelBView(onClose: onClose)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: geo.size.width,
                   height: min(training.isActive ? trainingControlHeight : compactControlHeight,
                               geo.size.height),
                   alignment: .top)
            .background(AppColors.cardBackground)
            // 只圆顶部两角：底边贴紧物理屏幕底边
            .clipShape(TopRoundedCornerRect(radius: 16))
            // ⚠️ 固定高度面板直接加 .ignoresSafeArea 无效：容器内默认居中放置，
            // 面板只下移半个 inset、底部仍留灰缝。必须用贪婪 frame(alignment:.bottom)
            // 把面板钉在容器底边（与 bottomSheet 同一处理）
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .ignoresSafeArea(edges: .bottom)
        }
        // 不加全屏遮罩/点外关闭：上方主图保持可见并可继续点击十字光标、左右拖动；
        // 关闭走顶部导航栏的关闭按钮。
        .onDisappear {
            QuickTradePricePicker.shared.cancel()
        }
    }

    /// 关闭统一走淡出动画（同时退出图表选价，避免遗留选价光标）
    private func close() {
        if QuickTradePricePicker.shared.isPicking { QuickTradePricePicker.shared.cancel() }
        withAnimation(.easeOut(duration: 0.15)) { onClose() }
    }
}

