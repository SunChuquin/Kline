//
//  SparklineView.swift
//  Kline
//
//  通用迷你折线视图：按归一化点位绘制无坐标轴折线，非有限值剔除，不足 2 点留白。
//

import SwiftUI

struct SparklineView: View {
    let points: [Double]
    let tint: Color
    var lineWidth: CGFloat = 1.5

    var body: some View {
        GeometryReader { geo in
            let valid = points.filter { $0.isFinite }
            let recent = Array(valid.suffix(20))
            if recent.count >= 2 {
                let mn = recent.min() ?? 0
                let mx = recent.max() ?? 0
                let span = (mx - mn) > 0 ? (mx - mn) : 1
                let w = geo.size.width
                let h = geo.size.height
                Path { path in
                    for (i, value) in recent.enumerated() {
                        let x = w * CGFloat(i) / CGFloat(recent.count - 1)
                        let y = h - 3 - CGFloat((value - mn) / span) * (h - 8)
                        if i == 0 {
                            path.move(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                }
                .stroke(tint, lineWidth: lineWidth)
            } else {
                Color.clear
            }
        }
    }
}
