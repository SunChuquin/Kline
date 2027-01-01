//
//  QuickTradePricePicker.swift
//  Kline
//
//  快捷交易「图表选价」共享状态：连接快捷交易面板与 K 线主图十字光标。
//  - 面板点击「图表选价」→ begin(initialPrice:tick:onConfirm:)：进入选价模式；
//  - K 线主图拖动十字光标 → updatePreview(_:)：实时回传光标纵坐标对应价格（量化到最小报价单位）；
//  - 面板底部选价栏点击确认 → confirm()：把当前选价通过 onConfirm 回填委托价；
//    点击取消 / 关闭面板 → cancel()：不改动原委托价。
//

import Foundation
import Combine

@MainActor
final class QuickTradePricePicker: ObservableObject {
    static let shared = QuickTradePricePicker()

    /// 是否处于图表选价模式
    @Published private(set) var isPicking = false
    /// 当前十字光标对应的选价（已按最小报价单位量化）；nil = 尚未在任意周期图表上选中坐标
    @Published private(set) var previewPrice: Double?
    /// 当前正在提供选价价格的图表令牌（最后一个被操作的 K 线视图；不同周期各自价格轴互不混淆）
    @Published private(set) var activeChartToken: UUID?
    /// 进入选价时的初始委托价
    private(set) var initialPrice: Double = 0
    /// 最小报价单位（来自交易规则投影，确保与下单/涨跌停口径一致）
    private(set) var tick: Double = 0.01

    private var onConfirm: ((Double) -> Void)?

    private init() {}

    /// 按最小报价单位量化价格（避免浮点尾差导致回填价超出涨跌停边界或被判非合法价位）
    func quantized(_ price: Double) -> Double {
        guard price.isFinite, price > 0 else { return 0 }
        let t = max(tick, 0.0001)
        // 由 tick 推导小数位数（tick=0.01 → 2 位；tick=0.001 → 3 位）
        let decimals = max(0, min(6, Int((-log10(t)).rounded())))
        let scale = pow(10.0, Double(decimals))
        return (price * scale).rounded() / scale
    }

    /// 进入图表选价模式
    func begin(initialPrice: Double, tick: Double, onConfirm: @escaping (Double) -> Void) {
        guard !isPicking else { return }
        self.tick = tick > 0 ? tick : 0.01
        self.initialPrice = max(0, initialPrice)
        self.onConfirm = onConfirm
        self.previewPrice = nil
        self.activeChartToken = nil
        self.isPicking = true
    }

    /// 任意周期图表十字光标移动：更新选价预览，并把该图表记为当前价格来源
    /// - Parameters:
    ///   - price: 由用户实际操作图表自己的价格轴/可视范围反算出的价格
    ///   - token: 图表实例令牌（确保多图联动/多周期之间不混用坐标映射）
    func updatePreview(_ price: Double, token: UUID) {
        guard isPicking else { return }
        let q = quantized(price)
        guard q > 0 else { return }
        if activeChartToken != token { activeChartToken = token }
        if previewPrice != q { previewPrice = q }
    }

    /// 确认选价：回调最新预览价并退出选价模式
    func confirm() {
        guard isPicking else { return }
        let picked = previewPrice
        let callback = onConfirm
        reset()
        if let picked, picked > 0 { callback?(picked) }
    }

    /// 取消选价：保留进入前的委托价（不调用回调）
    func cancel() {
        guard isPicking else { return }
        reset()
    }

    private func reset() {
        isPicking = false
        previewPrice = nil
        activeChartToken = nil
        onConfirm = nil
    }
}
