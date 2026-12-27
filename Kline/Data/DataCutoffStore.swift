//
//  DataCutoffStore.swift
//  Kline
//
//  全局数据截止日期（YYYYMMDD；nil = 最新）：
//  选择后隐藏该日期之后的未来数据——行情表格、标的图表、公式/回测取数、模拟账户状态与交割单均按此日期截断；
//  清除后恢复显示最新数据。
//

import Foundation
import Combine

final class DataCutoffStore: ObservableObject {
    static let shared = DataCutoffStore()
    static let key = "kline.data.cutoffDate"
    /// 上次选中的截止日期（切换按钮关闭后再次开启时恢复；首次默认当年年初第一天）
    static let lastKey = "kline.data.cutoffLastDate"

    /// 当前数据截止日期（YYYYMMDD；nil = 最新）
    @Published private(set) var cutoffDate: Int?
    /// 上次选中的截止日期（YYYYMMDD；切换按钮开启时使用）
    private(set) var lastDate: Int

    /// 切换按钮状态：true = 按日期截止；false = 最新日期
    var isEnabled: Bool { cutoffDate != nil }

    /// 截止口径参考日期（YYYYMMDD）：开启 = 当前截止日；关闭 = 上次选中日期。
    /// 关闭时仍按该日期预缓存 cutoff 口径，开启切换时直接复用（无需重新取数/计算）
    var cutoffReferenceDate: Int { cutoffDate ?? lastDate }

    /// 线程安全读取（供后台数据库查询线程使用）
    static var currentCutoffDate: Int? {
        let v = UserDefaults.standard.integer(forKey: key)
        return v > 0 ? v : nil
    }

    /// 当年年初第一天（YYYYMMDD，如 20260101）——切换按钮首次开启时的默认日期
    static func yearStartDate(_ now: Date = Date()) -> Int {
        let year = Calendar.current.component(.year, from: now)
        return year * 10000 + 101
    }

    private init() {
        let v = UserDefaults.standard.integer(forKey: Self.key)
        let current = v > 0 ? v : nil
        cutoffDate = current
        let storedLast = UserDefaults.standard.integer(forKey: Self.lastKey)
        if storedLast > 0 {
            lastDate = storedLast
        } else {
            // 兼容历史直接写入的 cutoffDate：作为上次日期继承；否则默认当年年初第一天
            let fallback = current ?? Self.yearStartDate()
            lastDate = fallback
            UserDefaults.standard.set(fallback, forKey: Self.lastKey)
        }
    }

    /// 切换按钮：开启 = 按上次日期截止（首次为当年年初第一天）；关闭 = 最新日期
    func setEnabled(_ enabled: Bool) {
        setCutoff(enabled ? lastDate : nil)
    }

    /// 设置/清除截止日期（nil = 恢复最新），并驱动全 App 刷新
    func setCutoff(_ date: Int?) {
        let next = (date ?? 0) > 0 ? date : nil
        guard next != cutoffDate else { return }
        cutoffDate = next
        if let next {
            UserDefaults.standard.set(next, forKey: Self.key)
            if next != lastDate {
                lastDate = next
                UserDefaults.standard.set(next, forKey: Self.lastKey)
            }
        } else {
            UserDefaults.standard.removeObject(forKey: Self.key)
        }
        DebugLogger.shared.log("[DataCutoff] 数据截止日期 → \(next.map(String.init) ?? "最新")")
        notifyChanged()
    }

    /// 日期（YYYYMMDD）是否可见
    func isDateVisible(_ dateInt: Int) -> Bool {
        guard let cutoff = cutoffDate else { return true }
        return dateInt <= cutoff
    }

    /// 时间戳是否可见（按截止日期当天 23:59:59 为界）
    func isTimeVisible(_ date: Date) -> Bool {
        guard let cutoff = cutoffDate else { return true }
        return date <= Self.endOfDay(cutoff)
    }

    /// 当前截止日期的当天结束时刻（本地时区）；nil = 最新
    var cutoffEndOfDay: Date? {
        cutoffDate.map(Self.endOfDay)
    }

    /// YYYYMMDD → 当天 23:59:59（本地时区）
    static func endOfDay(_ yyyymmdd: Int) -> Date {
        let y = yyyymmdd / 10000
        let m = (yyyymmdd / 100) % 100
        let d = yyyymmdd % 100
        var cal = Calendar.current
        cal.timeZone = TimeZone.current
        var comps = DateComponents()
        comps.year = y
        comps.month = m
        comps.day = d
        comps.hour = 23
        comps.minute = 59
        comps.second = 59
        return cal.date(from: comps) ?? Date()
    }

    /// 日期 → YYYYMMDD（本地时区）
    static func yyyymmdd(from date: Date) -> Int {
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return (comps.year ?? 0) * 10000 + (comps.month ?? 0) * 100 + (comps.day ?? 0)
    }

    /// YYYYMMDD → 当天 00:00（本地时区）
    static func date(from yyyymmdd: Int) -> Date? {
        var comps = DateComponents()
        comps.year = yyyymmdd / 10000
        comps.month = (yyyymmdd / 100) % 100
        comps.day = yyyymmdd % 100
        return Calendar.current.date(from: comps)
    }

    /// 日期 → "yyyy-MM-dd" 文本
    static func displayText(_ yyyymmdd: Int?) -> String {
        guard let yyyymmdd else { return "最新" }
        let y = yyyymmdd / 10000
        let m = (yyyymmdd / 100) % 100
        let d = yyyymmdd % 100
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    private func notifyChanged() {
        let apply = {
            DatabaseManager.shared.notifyDataCutoffChanged()
            MarketRowCache.shared.reloadForCutoffChange()
            LinkSourceBarCache.shared.clearAll()
            AsOfValueCache.shared.clear()
            SimStore.shared.notifyCutoffChanged()
            StatementStore.shared.notifyCutoffChanged()
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }
}

extension MetaItem {
    /// 在给定数据截止日期下是否可见（nil = 最新日期，全部可见）。
    /// 首次行情日期晚于截止日 = 该标的当时尚未上市，所有周期均无数据 → 行情/自选表格隐藏，不显示整行 "-"。
    func isVisible(underCutoff cutoff: Int?) -> Bool {
        guard let cutoff, let firstDate else { return true }
        return firstDate <= cutoff
    }
}
