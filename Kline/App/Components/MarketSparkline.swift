//
//  MarketSparkline.swift
//  Kline
//
//  迷你走势折线：从已删除的 C 档布局迁出，供首页自选行复用。
//

import SwiftUI

/// 迷你走势：近 N 日（最多 20 根）收盘价折线，涨红跌绿；数据不足 2 个点时留白
struct MarketSparkline: View {
    let closes: [Double]
    let up: Bool

    var body: some View {
        GeometryReader { geo in
            let pts = Array(closes.suffix(20))
            if pts.count >= 2 {
                let mn = pts.min() ?? 0
                let mx = pts.max() ?? 0
                let span = (mx - mn) > 0 ? (mx - mn) : 1
                let w = geo.size.width
                let h = geo.size.height
                Path { path in
                    for (i, v) in pts.enumerated() {
                        let x = w * CGFloat(i) / CGFloat(pts.count - 1)
                        let y = h - 3 - CGFloat((v - mn) / span) * (h - 8)
                        if i == 0 {
                            path.move(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                }
                .stroke(up ? AppColors.marketUp : AppColors.marketDown, lineWidth: 1.5)
            } else {
                Color.clear
            }
        }
    }
}
