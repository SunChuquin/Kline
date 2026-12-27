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

    /// 当前数据截止日期（YYYYMMDD；nil = 最新）。不持久化：重启后默认最新日期
    @Published private(set) var cutoffDate: Int?
    /// 上次选中的截止日期（YYYYMMDD；会话内保留，再次开启时恢复；首次默认当年年初第一天）
    private(set) var lastDate: Int

    /// 切换按钮状态：true = 按日期截止；false = 最新日期
    var isEnabled: Bool { cutoffDate != nil }

    /// 截止口径参考日期（YYYYMMDD）：开启 = 当前截止日；关闭 = 上次选中日期
    var cutoffReferenceDate: Int { cutoffDate ?? lastDate }

    /// 后台查询线程读取的当前截止日期（线程安全；nil = 最新）
    private static let stateLock = NSLock()
    nonisolated(unsafe) private static var _currentCutoffDate: Int?
    static var currentCutoffDate: Int? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _currentCutoffDate
    }
    private static func updateCurrentCutoff(_ date: Int?) {
        stateLock.lock()
        _currentCutoffDate = date
        stateLock.unlock()
    }

    /// 当年年初第一天（YYYYMMDD，如 20260101）——首次开启时的默认日期
    static func yearStartDate(_ now: Date = Date()) -> Int {
        let year = Calendar.current.component(.year, from: now)
        return year * 10000 + 101
    }

    private init() {
        // 不持久化：启动默认关闭（最新日期），仅会话内保留用户选择
        cutoffDate = nil
        lastDate = Self.yearStartDate()
        Self.updateCurrentCutoff(nil)
    }

    /// 切换按钮：开启 = 按上次日期截止（首次为当年年初第一天）；关闭 = 最新日期
    func setEnabled(_ enabled: Bool) {
        setCutoff(enabled ? lastDate : nil)
    }

    /// 设置/清除截止日期（nil = 恢复最新），并驱动全 App 刷新（仅会话内生效，不写盘）
    func setCutoff(_ date: Int?) {
        let next = (date ?? 0) > 0 ? date : nil
        guard next != cutoffDate else { return }
        cutoffDate = next
        if let next, next != lastDate {
            lastDate = next
        }
        Self.updateCurrentCutoff(next)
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
