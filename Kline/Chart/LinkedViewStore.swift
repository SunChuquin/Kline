//
//  LinkedViewStore.swift
//  Kline
//
//  联动视图配置（全局只存一套，不按标的区分）：
//  - 持久化「视图数量 + 每个视图选择的周期」到沙盒 Documents/LinkedViews.json；
//    每格的标的/名称/代码/类型不持久化，运行时统一跟随当前打开的标的。
//  - 首次无文件时默认 2 个视图：日线 + 周线。
//  - 各视图的可见 K 线数不再在此按标的记忆，改由 K 线设置中按周期配置
//    （ChartConfigStore.visibleCount(for:)）。
//
//  Created by 孙楚昆 on 2026/8/31.
//

import Foundation
import SwiftUI
import Combine

/// 联动视图数量（2 / 3 / 4）
enum LinkedViewCount: Int, CaseIterable, Identifiable, Codable {
    case two = 2
    case three = 3
    case four = 4

    var id: Int { rawValue }

    var label: String { "\(rawValue) 个视图" }
}

/// 单个联动视图的配置：该视图显示的 (标的, 周期)。
/// 标的/名称/代码/类型由当前主标的实时填充，不写入持久化文件；持久化只记 index + period。
struct LinkedViewConfig: Codable, Identifiable, Hashable {
    /// 视图下标（0-based），用于稳定标识
    var index: Int
    var metaID: Int
    var name: String
    var code: String
    var type: String
    var period: KlinePeriod

    var id: Int { index }

    /// 便捷展示代码（与 MetaItem.displayCode 一致）
    var displayCode: String {
        code.replacingOccurrences(of: "SH", with: "").replacingOccurrences(of: "SZ", with: "")
    }
}

/// Tile 数据的全局缓存键（进程内共享）。
/// 负责把「某 owner 下第 N 格视图的 (metaID, period) 查询结果」挂到共享存储上，
/// 不再依赖单个 LinkedKlineTile 实例的 @State。当 SwiftUI 因 .id 变化销毁旧 tile、
/// 创建新 tile 时，新实例 onAppear 能直接拿到旧实例写入的正确结果，彻底避免
/// 「旧实例 self.view 仍是旧快照 → 视图上下文漂移守卫误丢正确数据 → 新实例再查
/// 但被 Xcode 旧 onChange 缓存的旧周期 loadData 反向覆盖」的竞态链。
struct LinkedTileDataKey: Hashable {
    let ownerMetaID: Int
    let tileIndex: Int
}

/// 单格视图的共享 series 缓存 + 在途查询登记
final class LinkedTileDataSlot {
    /// 已成功写入的最新 series（nil 也表示明确"该视图无数据"）
    var series: ChartSeries?
    /// 最后一次成功写入时的目标 (metaID, period) —— 命中则 onAppear 直接复用，不再查 DB
    var loadedMetaID: Int?
    var loadedPeriod: KlinePeriod?
    /// 是否正在加载中（用于 isLoading 显示占位圈）
    var isLoading: Bool = true
    /// 在途查询目标：若命中则 onAppear 不重复发起 DB 查询
    var inFlightMetaID: Int?
    var inFlightPeriod: KlinePeriod?
    /// 在途查询发起时间（DebugLogger 诊断用）
    var inFlightStart: Date?
}

/// 联动布局持久化结构：全局唯一一套（视图数量 = periods.count，每格只存周期）
struct LinkedLayoutFile: Codable {
    var schemaVersion: Int
    var periods: [KlinePeriod]

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, periods
    }

    init(schemaVersion: Int, periods: [KlinePeriod]) {
        self.schemaVersion = schemaVersion
        self.periods = periods
    }

    /// 容错解码：旧配置里的 "日线"（已停用）等未知周期条目直接丢弃，不阻断整份配置读取
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decode(Int.self, forKey: .schemaVersion)) ?? 1
        let raw = (try? c.decode([String].self, forKey: .periods)) ?? []
        periods = raw.compactMap { KlinePeriod(rawValue: $0) }
    }
}

/// 联动视图配置仓库：全局单套布局（视图数量 + 各格周期），每格标的跟随当前打开标的
final class LinkedViewStore: ObservableObject {
    static let shared = LinkedViewStore()

    /// 默认 2 视图：周线 + 月线
    static let defaultPeriods: [KlinePeriod] = [.weekly, .monthly]
    private static let currentSchema = 3

    /// 全局联动布局：下标 = 视图 index，长度 = 视图数量，元素 = 该格周期
    @Published private(set) var periods: [KlinePeriod] = LinkedViewStore.defaultPeriods

    /// 进程内全局的 tile 数据槽。key = (ownerMetaID, tileIndex)。
    /// series/isLoading/inFlight 都挂在这，彻底解耦单个 SwiftUI tile 实例的生命周期。
    /// @Published 保证写入 series 时所有读到这个槽的 View 重新渲染。
    @Published private(set) var tileData: [LinkedTileDataKey: LinkedTileDataSlot] = [:]

    /// 信息行是否被拖过（key = "\(ownerMetaID)-\(tileIndex)"，值 true 表示该视图信息行被拖动、
    /// 重置按钮应高亮可点）。内存态、不落盘；重置或信息行复位时清除。
    @Published private(set) var infoRowPanned: [String: Bool] = [:]

    // MARK: - 信息行拖动状态（供重置按钮高亮判定）

    /// 标记某视图信息行被拖过（重置按钮高亮）。
    func markInfoRowPanned(owner: Int, index: Int) {
        let k = "\(owner)-\(index)"
        if infoRowPanned[k] != true { infoRowPanned[k] = true }
    }

    /// 清除某视图信息行的拖动标记（重置/复位后按钮变灰）。
    func clearInfoRowPanned(owner: Int, index: Int) {
        let k = "\(owner)-\(index)"
        if infoRowPanned[k] != nil { infoRowPanned[k] = nil }
    }

    /// 某视图信息行是否被拖过（并入重置按钮高亮判定）。
    func isInfoRowPanned(owner: Int, index: Int) -> Bool {
        infoRowPanned["\(owner)-\(index)"] == true
    }

    private let fm = FileManager.default

    // MARK: - 共享数据槽读写（线程安全：只在主线程访问）

    /// 获取/创建某格的数据槽（永远非空）。必须在主线程调用。
    func slot(ownerMetaID: Int, tileIndex: Int) -> LinkedTileDataSlot {
        let key = LinkedTileDataKey(ownerMetaID: ownerMetaID, tileIndex: tileIndex)
        if let exist = tileData[key] { return exist }
        let s = LinkedTileDataSlot()
        tileData[key] = s
        return s
    }

    /// 把某格 series 成功写入槽（同步更新 loadedMetaID/loadedPeriod，清在途标记，触发 UI 刷新）
    func commitSlot(ownerMetaID: Int, tileIndex: Int,
                    metaID: Int, period: KlinePeriod,
                    series: ChartSeries?,
                    isLoading: Bool = false) {
        let s = slot(ownerMetaID: ownerMetaID, tileIndex: tileIndex)
        s.series = series
        s.loadedMetaID = metaID
        s.loadedPeriod = period
        s.isLoading = isLoading
        // 清在途（仅当在途仍是本次提交的目标时才清，避免快速切两次时后发的 inFlight 被误清）
        if s.inFlightMetaID == metaID, s.inFlightPeriod == period {
            s.inFlightMetaID = nil
            s.inFlightPeriod = nil
            s.inFlightStart = nil
        }
        // objectWillChange 手动触发（值类型 class 引用属性变化 SwiftUI 不自动 fire）
        objectWillChange.send()
    }

    /// 登记在途查询（返回 true = 本次由调用方负责查询；返回 false = 已有相同目标在途，跳过重复查）
    @discardableResult
    func tryBeginFlight(ownerMetaID: Int, tileIndex: Int,
                        metaID: Int, period: KlinePeriod) -> Bool {
        let s = slot(ownerMetaID: ownerMetaID, tileIndex: tileIndex)
        if s.inFlightMetaID == metaID, s.inFlightPeriod == period {
            return false  // 同目标已经在飞，跳过
        }
        s.inFlightMetaID = metaID
        s.inFlightPeriod = period
        s.inFlightStart = Date()
        s.isLoading = true
        objectWillChange.send()
        return true
    }

    /// 强行置某格为"加载中+清空旧 series"（用于切周期/切标入口，保证视觉立即反馈）
    func markLoading(ownerMetaID: Int, tileIndex: Int) {
        let s = slot(ownerMetaID: ownerMetaID, tileIndex: tileIndex)
        // 保留已登记的 inFlight（若有），只把 isLoading 翻为 true、series 不提前清空
        // （原因：若 series 在此被置 nil，在途成功结果写入前的几十毫秒会有白屏闪烁）
        s.isLoading = true
        objectWillChange.send()
    }

    // MARK: - 持久化（Documents/LinkedViews.json：全局单套布局）

    private var fileURL: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("LinkedViews.json")
    }

    private init() {
        loadFromDisk()
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: fileURL),
              let file = try? JSONDecoder().decode(LinkedLayoutFile.self, from: data),
              file.periods.count >= LinkedViewCount.two.rawValue,
              file.periods.count <= LinkedViewCount.four.rawValue else {
            // 无文件 / 旧格式（按标的 metaID 的字典结构）/ 有效周期不足 → 重置为默认全局布局并落盘
            periods = Self.defaultPeriods
            saveToDisk()
            return
        }
        periods = file.periods
        if file.schemaVersion < Self.currentSchema { saveToDisk() }
    }

    private func saveToDisk() {
        let file = LinkedLayoutFile(schemaVersion: Self.currentSchema, periods: periods)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(file) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    // MARK: - 读取（纯推导：标的跟随当前打开标的）

    /// 当前标的的联动视图配置：由全局 periods + 当前主标的（metaID/nameHint）实时拼装
    func configs(for metaID: Int,
                 nameHint: (name: String, code: String, type: String)? = nil) -> [LinkedViewConfig] {
        let name = nameHint?.name ?? ""
        let code = nameHint?.code ?? ""
        let type = nameHint?.type ?? ""
        return periods.enumerated().map { idx, period in
            LinkedViewConfig(index: idx, metaID: metaID,
                             name: name, code: code, type: type, period: period)
        }
    }

    // MARK: - 修改

    /// 设置联动视图数量（2/3/4）：扩容按 KlinePeriod.allCases 顺序补周期
    /// （槽位 0=周线 / 1=月线 / 2=季线 / 3=年线），缩容保留前面的视图；修改后立即落盘（全局生效）
    func setViewCount(_ count: LinkedViewCount) {
        var next = periods
        let target = count.rawValue
        if next.count < target {
            let all = KlinePeriod.allCases
            while next.count < target {
                let idx = next.count
                next.append(all.indices.contains(idx) ? all[idx] : .weekly)
            }
        } else if next.count > target {
            next = Array(next.prefix(target))
        }
        guard next != periods else { return }
        periods = next
        saveToDisk()
    }

    /// 修改某一格的周期（联动副图一滑动切周期）：全局持久化
    func setPeriod(_ period: KlinePeriod, forIndex index: Int) {
        guard periods.indices.contains(index), periods[index] != period else { return }
        var next = periods
        next[index] = period
        periods = next
        saveToDisk()
    }

    /// 重置为默认配置：默认 2 视图（周线/月线）；全局分隔线位置清空（按均分显示）
    func reset() {
        if periods != Self.defaultPeriods {
            periods = Self.defaultPeriods
            saveToDisk()
        }
        ChartConfigStore.shared.dualSplitPositions = []
    }

    // MARK: - 辅助

    /// 当前视图的标的是否可以在候选列表里按 dir 切换到上/下一个标的
    func canSwitchItem(current view: LinkedViewConfig, dir: Int) -> Bool {
        let candidates = DetailRouter.shared.navItems
        guard let cur = candidates.firstIndex(where: { $0.id == view.metaID }) else { return false }
        let t = cur + dir
        return t >= 0 && t < candidates.count
    }
}
