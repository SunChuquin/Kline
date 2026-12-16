//
//  DualSplitDivider.swift
//  Kline
//
//  可拖动分界线：独立持有拖动状态，拖动中只更新自身 @State，松手才通过 onCommit 提交最终位置。
//  从 KlineDetailView.swift 迁出为共享组件。
//

import SwiftUI

/// 双联动分界线：独立持有拖动状态。
/// 拖动中只更新本视图自身的 @State（只重画这条分隔线，实时跟随手指），
/// 不触碰左右 K 线图宽度，因此不影响图表手势、也不会因拖动反复重渲染重型图表；
/// 松手才通过 onCommit 把最终比例一次性写回 config（图表随之调整）。
struct DualSplitDivider: View {
    /// 左右总宽
    let totalWidth: CGFloat
    /// 当前已提交的该分隔线位置（手势开始基准）
    let committed: Double
    /// 该分隔线允许的最小/最大位置（由相邻分隔线约束，避免越界翻转）
    let minLimit: Double
    let maxLimit: Double
    /// 松手回调：把最终位置写回持久状态
    let onCommit: (Double) -> Void

    /// 分界线宽度
    private let handleWidth: CGFloat = 14
    /// 拖动中实时显示的位置（持久提交前的临时值）；非拖动时保持 committed
    @State private var dragRatio: Double?

    var body: some View {
        let shownRatio = dragRatio ?? committed
        GeometryReader { geo in
            let posY = geo.size.height / 2
            Rectangle()
                .fill(AppColors.textTertiary.opacity(0.35))
                .overlay(
                    Image(systemName: "circle.fill")
                        .font(.system(size: 5))
                        .foregroundColor(AppColors.textTertiary.opacity(0.7))
                )
                // 关键顺序：先固定手柄条 14pt 宽（高填满父）
                .frame(width: handleWidth, height: geo.size.height)
                // 命中区 = 这个 14pt × fullHeight 的手柄条本身（精确、不越界）
                .contentShape(Rectangle())
                // 手势绑定在手柄条上：每条分隔线只响应自己手柄区域的拖动
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let usable = max(totalWidth - handleWidth, 1.0)
                            let delta = Double(value.translation.width / usable)
                            dragRatio = clamp(committed + delta, minLimit, maxLimit)
                        }
                        .onEnded { value in
                            let usable = max(totalWidth - handleWidth, 1.0)
                            let delta = Double(value.translation.width / usable)
                            onCommit(clamp(committed + delta, minLimit, maxLimit))
                            dragRatio = nil
                        }
                )
                // 最后再定位：把上面那块 14pt 手柄条（带着它自己的手势）平移到对应 x
                .position(x: totalWidth * CGFloat(shownRatio), y: posY)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { min(hi, max(lo, v)) }
}
