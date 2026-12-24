//
//  StatementModels.swift
//  Kline
//
//  交割单领域模型：手动填写 / 导入的历史成交记录，独立于模拟交易状态（不改动模拟资金与委托），
//  与模拟成交合并用于「当前持仓 / 历史持仓」分组和 K 线主图买卖点。
//

import Foundation

// MARK: - 交割单来源

/// 交割单记录来源（手动填写 / 通达信导入 / 同花顺导入 / 其他导入）
enum StatementSource: String, Codable, Hashable {
    case manual
    case importedTdx
    case importedThs
    case importedOther

    var title: String {
        switch self {
        case .manual:        return "手动"
        case .importedTdx:   return "通达信"
        case .importedThs:   return "同花顺"
        case .importedOther: return "导入"
        }
    }
}

// MARK: - 交割单记录

/// 一条交割单成交记录（字段口径对齐 SimFill，但不关联委托、不改动模拟账户资金/持仓）
struct StatementFill: Identifiable, Codable, Hashable {
    var id: UUID
    var accountID: UUID
    var metaID: Int
    var code: String
    var name: String
    var direction: SimOrderDirection
    var price: Double
    var qty: Int
    /// 成交金额（price * qty，用 Decimal 计算后落库，避免二进制浮点累计误差）
    var amount: Double
    /// 费用合计（佣金 + 印花税 + 过户费，手动填写时由用户录入）
    var fee: Double
    var tradedAt: Date
    var contractNo: String
    var source: StatementSource
}

// MARK: - K 线买卖点信号

/// 主图买卖点信号（按交易日聚合）：同一天可同时有买入与卖出
struct SimTradeSignal: Equatable, Hashable {
    var hasBuy: Bool = false
    var hasSell: Bool = false

    var isEmpty: Bool { !hasBuy && !hasSell }
}

/// 行情页 K 线买卖点的账户筛选（持久化到 UserDefaults）
enum MarketChartAccountSelection: Equatable, Hashable {
    /// 不看账户：K 线不显示任何买卖点
    case off
    /// 全部账户：合并显示所有账户的模拟成交与交割单买卖点
    case all
    /// 具体账户：只显示该账户的模拟成交与交割单买卖点
    case account(UUID)
}

// MARK: - 交易日键

/// 成交日期 → YYYYMMDD 整数键（本地时区，与训练信号标记口径一致）
enum SimTradeDateKey {
    static func dayKey(_ date: Date) -> Int {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let c = cal.dateComponents([.year, .month, .day], from: date)
        return (c.year ?? 0) * 10000 + (c.month ?? 0) * 100 + (c.day ?? 0)
    }
}

// MARK: - 交割单展示格式化

enum StatementFormat {
    private static let priceFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US_POSIX")
        f.usesGroupingSeparator = true
        f.groupingSeparator = ","
        f.decimalSeparator = "."
        f.minimumFractionDigits = 2
        f.maximumFractionDigits = 4
        return f
    }()

    private static let inputFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US_POSIX")
        f.usesGroupingSeparator = false
        f.decimalSeparator = "."
        f.minimumFractionDigits = 0
        f.maximumFractionDigits = 4
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// 价格：至少 2 位、最多 4 位小数（兼容 ETF/基金等 3~4 位报价）
    static func price(_ value: Double) -> String {
        priceFormatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    /// 输入框回填：去掉多余的尾随 0（最多 4 位小数）
    static func inputNumber(_ value: Double) -> String {
        inputFormatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    static func date(_ date: Date) -> String {
        dateFormatter.string(from: date)
    }
}
