//
//  ChartTypes.swift
//  Kline
//
//  图表共享类型：显示枚举、指标线/画布曲线模型、副图模型与选择记忆、序列工具、缺口信息。
//  从 KlineChartView.swift 拆分而来（纯类型移动，同 module 内引用不变）。
//

import SwiftUI
import Combine

/// 主图显示类型
enum ChartStyle: String, CaseIterable, Identifiable {
    case bare  = "空心K线"   // 红K空心，绿K实心
    case solid = "实心K线"
    case close = "收盘线"
    case ohlc  = "美国线"
    var id: String { rawValue }
}

/// 公式编辑器针对的目标图表
enum EditorTarget {
    case main, sub
}

/// 副图槽位（第1/第2/第3个副图）
enum SubSlot: Hashable {
    case top, bottom, third
}

/// 指标柱状曲线颜色规则
enum BarColorMode: Equatable {
    case fixed       // 使用曲线自身颜色
    case sign        // 按柱值正负着色（MACD）
    case candle      // 按对应K线涨跌着色（量柱）
}

// MARK: - 通用指标线

// MARK: - 通用指标线

struct IndicatorLine: Equatable {
    let name: String
    var values: [Double]
    let color: Color
    let style: TDXLineStyle
    let lineWidth: Double
    let hideValue: Bool
    var barColor: BarColorMode = .fixed
    /// 逐点着色（SAR 红/绿圆点）；nil 时用 color 统一着色
    var markerColors: [Color]? = nil
    /// STICKLINE 第二端价格（与 values 配对），nil 表示普通折线
    var values2: [Double]? = nil
    /// STICKLINE 线宽（K 线宽度单位，0 = 零宽细线）
    var stickWidth: Double = 0
    /// 断线语义：NaN 处断开折线（仅缠论通道行）
    var breakOnNaN: Bool = false
    /// 抽样时必须保留的 bar 下标
    var keyIndices: [Int]? = nil
    /// 缠论通道种类（CHANBI/CHANBIZG/...；普通指标行 nil）：结构 dump 定位用
    var chanKind: String? = nil
}

struct CanvasCurve: Equatable {
    var color: Color
    var values: [Double]
    var style: TDXLineStyle
    var lineWidth: Double
    var barColor: BarColorMode = .fixed
    var markerColors: [Color]? = nil
    /// STICKLINE 第二端价格（已按可见区间切片），nil 表示普通折线
    var values2: [Double]? = nil
    var stickWidth: Double = 0
    var breakOnNaN: Bool = false
    /// 已转换为可见区间局部下标的抽样关键 bar
    var keyIndices: [Int]? = nil
    /// 缠论通道种类（CHANBIZG/CHANBIZD/CHANSEGZG/CHANSEGZD 为中枢轨道行，绘制时越界钳边；普通行 nil）
    var chanKind: String? = nil
}

// MARK: - 副图模型

// MARK: - 副图模型

final class SubChartModel: ObservableObject {
    @Published var kind: String = "VOL"
    @Published var activeCustomID: UUID? = nil
    @Published var titleName: String = "VOL"
    @Published var curves: [IndicatorLine] = [] {
        didSet {
            // 诊断：任何把「非空」副图曲线清成空的写操作都打印调用栈，定位变空根因
            if !oldValue.isEmpty && curves.isEmpty {
                klineDebug("[KlineDebug] ⚠️副图清空 \(kind) 旧=\(oldValue.count)->新=0 | 栈:\(Thread.callStackSymbols.prefix(10).joined(separator:" | "))")
            }
        }
    }
    /// 副图曲线提交版本（含曲线为空但已确认归属当前数据的提交）：供外层判断首屏图表内容是否就绪
    @Published var curvesRevision = 0
    @Published var color: Color = Color(hex: "0050FF")!

    /// 当前 curves 所属数据身份（标的-周期-根数-首尾日期）：单图共享副图模型在切卡/切标的后
    /// 会残留上一个标的的曲线，recomputeSub 据此判断曲线是否属于当前数据，避免把旧曲线当作已算结果复用
    var curvesOwner: String = ""

    var isCustom: Bool { activeCustomID != nil }
}

/// 单个副图槽位的一次选择记忆（指标类型 + 所属自定义指标 id）
struct SubChartSelection: Codable, Equatable {
    var kind: String
    var customID: UUID?
}

/// 从一次副图选择构建独立实例（仅配置；titleName/color 由 recomputeSub 按指标重算补齐；双联动隔离用）
func subModel(from s: SubChartSelection) -> SubChartModel {
    let m = SubChartModel()
    m.kind = s.kind
    m.activeCustomID = s.customID
    return m
}

/// 仅缓存排序后的 K 线数据；指标一律用静态方法按需(可见配置)计算，不再整表预计算未用指标。
struct ChartSeries {
    let sorted: [KlineItem]
    /// OHLCV 列投影：建一次随序列共享（KlineChartView 会因父视图重算被反复 init，
    /// 每次重新 map 全量数组在训练日推进/整页重绘时是明显的白耗）
    let closes, highs, lows, opens, volumes, turnovers: [Double]

    init(data: [KlineItem]) {
        let s = Array(data.reversed())
        self.sorted = s
        self.closes = s.map(\.close)
        self.highs = s.map(\.high)
        self.lows = s.map(\.low)
        self.opens = s.map(\.open)
        self.volumes = s.map(\.volume)
        self.turnovers = s.map(\.turnover)
    }

    /// 滑动均值：跳过 NaN/无效点，只有窗口内全部为有效值时输出，避免首个 NaN 永久污染滚动和。
    static func ma(values: [Double], period: Int) -> [Double] {
        var result = Array(repeating: Double.nan, count: values.count)
        guard period > 0 else { return result }
        var sum = 0.0
        var valid = 0
        for i in 0..<values.count {
            let v = values[i]
            if v.isFinite { sum += v; valid += 1 }
            let outIdx = i - period
            if outIdx >= 0, values[outIdx].isFinite { sum -= values[outIdx]; valid -= 1 }
            if valid >= period { result[i] = sum / Double(period) }
        }
        return result
    }
}

/// 跳空缺口（预计算一次，绘制时按可见区间过滤）
struct GapInfo: Equatable {
    /// 缺口形成位置（startIdx-1 与 startIdx 两根K线之间）
    let startIdx: Int
    let top: Double
    let bottom: Double
    let isUp: Bool
    /// 回补位置（该索引的K线价格触及缺口区间；nil = 未回补，一直显示）
    let filledIdx: Int?
}
