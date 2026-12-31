//
//  KlineData.swift
//  Kline
//
//  Created by 孙楚昆 on 2026/8/5.
//

import Foundation

struct MetaItem: Identifiable, Hashable {
    let id: Int
    let file: String
    let code: String
    let name: String
    let type: String
    let firstDate: Int?
    let lastDate: Int?

    var displayCode: String {
        return code.replacingOccurrences(of: "SH", with: "").replacingOccurrences(of: "SZ", with: "")
    }

    var formattedFirstDate: String {
        guard let firstDate = firstDate else { return "-" }
        return String(firstDate)
    }

    var formattedLastDate: String {
        guard let lastDate = lastDate else { return "-" }
        return String(lastDate)
    }
}

/// nonisolated：纯值类型，需在后台线程（数据库读取 / 指标求值）与主线程共用，
/// 其自动派生的 Equatable/Hashable 也必须可在非隔离上下文使用。
nonisolated struct KlineItem: Identifiable, Hashable {
    let id = UUID()
    let date: Int
    let open: Double
    let high: Double
    let low: Double
    let close: Double
    let volume: Double
    let turnover: Double

    var isUp: Bool {
        return close >= open
    }

    var changePercent: Double {
        guard open > 0 else { return 0 }
        return (close - open) / open * 100
    }

    var formattedDate: String {
        let dateStr = String(date)
        let year = String(dateStr.prefix(4))
        let month = String(dateStr.dropFirst(4).prefix(2))
        let day = String(dateStr.dropFirst(6))
        return "\(year)-\(month)-\(day)"
    }

    /// 形如 "2026/07/06/一" 的带星期日期
    var formattedDateWithWeekday: String {
        Self.formatDateWithWeekday(date)
    }

    /// 按 YYYYMMDD 整数格式化为 "YYYY/MM/DD/周X"（供联动复盘光标标签显示 asOf 日期等非条目自身日期场景复用）
    static func formatDateWithWeekday(_ date: Int) -> String {
        let dateStr = String(date)
        let y = Int(dateStr.prefix(4)) ?? 0
        let m = Int(dateStr.dropFirst(4).prefix(2)) ?? 0
        let d = Int(dateStr.dropFirst(6)) ?? 0
        var comps = DateComponents()
        comps.year = y
        comps.month = m
        comps.day = d
        if let dt = Calendar.current.date(from: comps) {
            let weekday = Calendar.current.component(.weekday, from: dt) // 1=周日 ... 7=周六
            let names = ["日", "一", "二", "三", "四", "五", "六"]
            let wd = names[max(0, (weekday - 1) % 7)]
            return String(format: "%04d/%02d/%02d/%@", y, m, d, wd)
        }
        return "\(y)/\(m)/\(d)"
    }

    var formattedVolume: String {
        if volume >= 100000000 {
            return String(format: "%.2f亿", volume / 100000000)
        } else if volume >= 10000 {
            return String(format: "%.2f万", volume / 10000)
        } else {
            return String(format: "%.0f", volume)
        }
    }

    var formattedTurnover: String {
        if turnover >= 100000000 {
            return String(format: "%.2f亿", turnover / 100000000)
        } else if turnover >= 10000 {
            return String(format: "%.2f万", turnover / 10000)
        } else {
            return String(format: "%.0f", turnover)
        }
    }
}

/// 旧持久化 metaID 重锚索引：主库重建会导致 meta.id 重排，按 code(+name) 解析到当前库 id。
/// 兼容 "600519.SH" / "SH600519" / 6 位纯数字；同码多候选时用 name 消歧，仍无法消歧时优先沪深主板股票。
struct MetaIDReanchorIndex {
    private let byFile: [String: Int]
    private let byDigits: [String: [MetaItem]]

    init(_ list: [MetaItem]) {
        var files: [String: Int] = [:]
        var digits: [String: [MetaItem]] = [:]
        files.reserveCapacity(list.count)
        for m in list {
            files[m.file.uppercased()] = m.id
            let d = m.code.filter { $0.isNumber }
            if !d.isEmpty { digits[d, default: []].append(m) }
        }
        byFile = files
        byDigits = digits
    }

    func resolveID(code: String, name: String?) -> Int? {
        let upper = code.trimmingCharacters(in: .whitespaces).uppercased()
        guard !upper.isEmpty else { return nil }
        // "600519.SH" → SH#600519
        if upper.contains(".") {
            let parts = upper.split(separator: ".").map(String.init)
            if parts.count == 2, let id = byFile["\(parts[1])#\(parts[0])"] { return id }
        }
        // "SH600519" / "SZ000001"
        if upper.hasPrefix("SH") || upper.hasPrefix("SZ") {
            if let id = byFile["\(upper.prefix(2))#\(upper.dropFirst(2))"] { return id }
        }
        // 纯数字（或其它带后缀）：按 code 数字匹配
        let d = upper.filter { $0.isNumber }
        guard !d.isEmpty, let candidates = byDigits[d] else { return nil }
        if candidates.count == 1 { return candidates[0].id }
        if let name = name, !name.isEmpty,
           let hit = candidates.first(where: { $0.name == name }) { return hit.id }
        return candidates.first(where: { $0.type == "沪深主板" })?.id
    }
}

enum KlinePeriod: String, CaseIterable, Identifiable, Codable {
    case weekly = "周线"
    case monthly = "月线"
    case quarterly = "季线"
    case yearly = "年线"

    var id: String { rawValue }

    /// 周期粒度等级：数字越大周期越大（周<月<季<年）。
    /// 用于联动光标「更大周期源 → 更小周期目标」时，在更小周期视图上用双竖轴框出来源范围。
    var granularityRank: Int {
        switch self {
        case .weekly: return 1
        case .monthly: return 2
        case .quarterly: return 3
        case .yearly: return 4
        }
    }

    /// 该周期某一根K线（date，YYYYMMDD 整数）覆盖的时间范围。
    /// 返回 (start, end) 也是 YYYYMMDD 整数，含首尾当天：
    /// 周线=周一~周日；月/季/年=对应整月/整季/整年。
    /// 用于联动光标在更小周期视图上用两根竖轴框出来源K线范围内的所有K线。
    ///
    /// 性能：原实现每次调用都新建 Gregorian Calendar 并做日期/DateComponents 换算，
    /// 联动复盘二分、合成 K 线、范围框每帧会调用数十次；改为纯整数公历算法（UTC 口径一致）。
    static func periodDateRange(_ period: KlinePeriod, date: Int) -> (Int, Int) {
        let (y, m, d) = toYMD(date)
        switch period {
        case .weekly:
            // 固定周一为一周起点；1970-01-01 为周四 → 周一偏移 3 天
            let days = daysFromCivil(y, m, d)
            let mondayOffset = ((days + 3) % 7 + 7) % 7
            let monday = civilFromDays(days - mondayOffset)
            let sunday = civilFromDays(days - mondayOffset + 6)
            return (fromYMD(monday.y, monday.m, monday.d), fromYMD(sunday.y, sunday.m, sunday.d))
        case .monthly:
            return (fromYMD(y, m, 1), fromYMD(y, m, daysInMonth(y, m)))
        case .quarterly:
            let qm = ((m - 1) / 3) * 3 + 1
            let em = qm + 2
            return (fromYMD(y, qm, 1), fromYMD(y, em, daysInMonth(y, em)))
        case .yearly:
            return (fromYMD(y, 1, 1), fromYMD(y, 12, 31))
        }
    }

    private static func toYMD(_ d: Int) -> (Int, Int, Int) {
        (d / 10000, (d / 100) % 100, d % 100)
    }

    private static func fromYMD(_ y: Int, _ m: Int, _ d: Int) -> Int {
        y * 10000 + m * 100 + d
    }

    private static func daysInMonth(_ y: Int, _ m: Int) -> Int {
        switch m {
        case 2:
            let leap = (y % 4 == 0) && (y % 100 != 0 || y % 400 == 0)
            return leap ? 29 : 28
        case 4, 6, 9, 11:
            return 30
        default:
            return 31
        }
    }

    /// 公历 YYYYMMDD → 自 1970-01-01 起的天数（Howard Hinnant civil/days 算法，纯整数）
    private static func daysFromCivil(_ y0: Int, _ m: Int, _ d: Int) -> Int {
        let y = m <= 2 ? y0 - 1 : y0
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146097 + doe - 719468
    }

    /// 自 1970-01-01 起的天数 → (年, 月, 日)
    private static func civilFromDays(_ z0: Int) -> (y: Int, m: Int, d: Int) {
        let z = z0 + 719468
        let era = (z >= 0 ? z : z - 146096) / 146097
        let doe = z - era * 146097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp + (mp < 10 ? 3 : -9)
        return (y: m <= 2 ? y + 1 : y, m: m, d: d)
    }

    /// 沙盒指示器目录中的周期文件夹名（与数据库周期表英文名一致）。
    /// 用于「按周期分目录」存储/加载各自独立的指标模板与参数。
    var folderName: String {
        switch self {
        case .weekly: return "weekly"
        case .monthly: return "monthly"
        case .quarterly: return "quarterly"
        case .yearly: return "yearly"
        }
    }
}

/// 图表图层显示设置（由设置面板控制，绑定传入 K 线图）
struct ChartDisplaySettings: Equatable, Codable {
    /// 图层显示：跳空缺口
    var showGap = false
    /// 图层显示：最新价线
    var showLatestPriceLine = true
    /// 图层显示：指标线不挤压K线（主图价格范围仅按K线计算，指标线不参与范围）
    var indicatorNotSqueezeKline = true
    /// 图层显示：缺口回补后消失（开启时缺口回补截止后整个隐藏；关闭时仅截止、保留形成到截止区域）
    var gapDisappearAfterFill = false
}