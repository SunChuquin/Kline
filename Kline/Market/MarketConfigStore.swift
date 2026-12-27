//
//  MarketConfigStore.swift
//  Kline
//
//  Created by AI on 2026/09/01.
//
//  行情/自选页面表单的展示配置（字段显隐、列顺序、列宽、排序规则）。
//  按"页面ID"维度独立保存（行情Tab、自选Tab各自一份；自选Tab不同分组可共享）。
//  持久化到 Documents/Market/market_columns.json
//

import Foundation
import SwiftUI
import Combine

/// 可独立配置表头的页面 ID（不同页面不共用）
enum MarketConfigPage: String, Codable, CaseIterable {
    case marketBoard    // 行情页面（沪深主板/指数）
    case favorites      // 自选页面
}

/// 单列配置
struct MarketColumnPref: Codable, Hashable, Identifiable {
    var field: MarketField
    var visible: Bool
    /// 若用户手动拖改过列宽，则覆盖默认宽度；nil 表示使用 defaultWidth
    var widthOverride: CGFloat?
    /// 该字段在表头设置里配置的筛选分段 label 列表（空 = 不筛选）。可多字段同时生效（AND），同字段多档取 OR
    var filterLabels: [String]
    var id: String { field.rawValue }

    init(field: MarketField, visible: Bool, widthOverride: CGFloat? = nil, filterLabels: [String] = []) {
        self.field = field
        self.visible = visible
        self.widthOverride = widthOverride
        self.filterLabels = filterLabels
    }

    /// 兼容旧版持久化数据：filterLabels 字段缺失时回退为空数组，避免解码失败导致整份配置被重置
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        field = try c.decode(MarketField.self, forKey: .field)
        visible = try c.decode(Bool.self, forKey: .visible)
        widthOverride = try c.decodeIfPresent(CGFloat.self, forKey: .widthOverride)
        filterLabels = try c.decodeIfPresent([String].self, forKey: .filterLabels) ?? []
    }
}

/// 某页面的完整配置
struct MarketPageConfig: Codable {
    /// 当前列顺序（含所有字段，显隐一起保存，避免新增字段时丢失）
    var columns: [MarketColumnPref]
    /// 当前排序规则（可选；nil 表示默认顺序，即列表源顺序）
    var sortRule: MarketSortRule?
    /// 冻结前 N 个渲染列（1~3）：第 1 列恒冻结；第 2/3 列可配置。默认 3
    var frozenCount: Int

    init(columns: [MarketColumnPref], sortRule: MarketSortRule?, frozenCount: Int = 3) {
        self.columns = columns
        self.sortRule = sortRule
        self.frozenCount = frozenCount
    }

    enum CodingKeys: String, CodingKey {
        case columns
        case sortRule
        case frozenCount
    }

    /// 兼容旧版持久化数据：frozenCount 字段缺失时回退为默认 3，
    /// 避免解码失败导致整份配置被重置
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        columns = try c.decode([MarketColumnPref].self, forKey: .columns)
        sortRule = try c.decodeIfPresent(MarketSortRule.self, forKey: .sortRule)
        frozenCount = try c.decodeIfPresent(Int.self, forKey: .frozenCount) ?? 3
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(columns, forKey: .columns)
        try c.encodeIfPresent(sortRule, forKey: .sortRule)
        try c.encode(frozenCount, forKey: .frozenCount)
    }
}

@MainActor
final class MarketConfigStore: ObservableObject {
    static let shared = MarketConfigStore()

    @Published private var configs: [MarketConfigPage: MarketPageConfig] = [:]

    private let fm = FileManager.default

    private init() {
        if !loadFromDisk() {
            // 首次启动：为每个页面写默认值
            resetAll()
        }
    }

    // MARK: - 持久化

    private var fileURL: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Market", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("market_columns.json")
    }

    private func loadFromDisk() -> Bool {
        let url = fileURL
        guard fm.fileExists(atPath: url.path) else { return false }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            let box = try decoder.decode([String: MarketPageConfig].self, from: data)
            var out: [MarketConfigPage: MarketPageConfig] = [:]
            for (k, v) in box {
                if let p = MarketConfigPage(rawValue: k) { out[p] = Self.normalized(v) }
            }
            configs = out
            return !configs.isEmpty
        } catch {
            DebugLogger.shared.log("[MarketConfigStore] load failed \(error)")
            return false
        }
    }

    private func saveToDisk() {
        var box: [String: MarketPageConfig] = [:]
        for (k, v) in configs { box[k.rawValue] = v }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(box)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            DebugLogger.shared.log("[MarketConfigStore] save failed \(error)")
        }
    }

    /// 配置云同步热重载：外部覆盖 / 删除 market_columns.json 后重新读档；
    /// 文件缺失或解码失败时回退默认配置并写回沙盒（与首启行为一致）。
    func reloadFromDisk() {
        if !loadFromDisk() {
            resetAll()
        }
    }

    // MARK: - 读配置

    func config(for page: MarketConfigPage) -> MarketPageConfig {
        if let c = configs[page] { return c }
        let d = Self.defaultConfig()
        configs[page] = d
        saveToDisk()
        return d
    }

    /// 返回可见列数组（按配置顺序过滤），保证字段顺序与用户设置一致
    /// 固定列（代码/名称）不受 visible 影响，恒可见
    func visibleColumns(for page: MarketConfigPage) -> [MarketColumnPref] {
        Self.visibleColumns(in: config(for: page).columns)
    }

    /// 由一份列配置筛出可见列（固定列恒可见）：store 与设置面板的「草稿预览」共用同一规则
    static func visibleColumns(in columns: [MarketColumnPref]) -> [MarketColumnPref] {
        columns.filter { ($0.visible || $0.field.isFixedColumn) && $0.field.isConfigurable }
    }

    func sortRule(for page: MarketConfigPage) -> MarketSortRule? {
        config(for: page).sortRule
    }

    /// 某字段当前选中的筛选分段 labels（空 = 未筛选）
    func filterLabels(for field: MarketField, page: MarketConfigPage) -> [String] {
        config(for: page).columns.first(where: { $0.field == field })?.filterLabels ?? []
    }

    /// 当前页面所有生效的字段筛选（可多字段）；同字段多档取 OR，跨字段取 AND
    func activeFilters(for page: MarketConfigPage) -> [(field: MarketField, options: [MarketRangeOption])] {
        config(for: page).columns.compactMap { col in
            let labels = col.filterLabels
            guard !labels.isEmpty,
                  let opts = col.field.rangeFilterOptions else { return nil }
            let selected = opts.filter { labels.contains($0.label) }
            guard !selected.isEmpty else { return nil }
            return (col.field, selected)
        }
    }

    func width(for field: MarketField, page: MarketConfigPage) -> CGFloat {
        let c = config(for: page)
        if let col = c.columns.first(where: { $0.field == field }) {
            return col.widthOverride ?? field.defaultWidth
        }
        return field.defaultWidth
    }

    /// 冻结前 N 个渲染列（1~3），恒 >=1（最左侧列不可取消冻结）
    func frozenCount(for page: MarketConfigPage) -> Int {
        min(3, max(1, config(for: page).frozenCount))
    }

    // MARK: - 写配置

    /// 更新整个页面配置（列显隐/顺序/宽度 / 排序一次全存）
    func update(_ page: MarketConfigPage, config: MarketPageConfig) {
        configs[page] = Self.normalized(config)
        saveToDisk()
    }

    /// 固定列收敛：代码/名称恒置顶、恒可见。旧数据/面板草稿都走这里，
    /// 保证表格首列始终是（相邻合并的）代码+名称单元格，且用户无法把它们藏起来或拖走
    private static func normalized(_ cfg: MarketPageConfig) -> MarketPageConfig {
        var out = cfg
        var fixedCols: [MarketColumnPref] = []
        for f in MarketField.fixedColumns {
            var col = out.columns.first { $0.field == f } ?? MarketColumnPref(field: f, visible: true)
            col.visible = true
            fixedCols.append(col)
        }
        out.columns = fixedCols + out.columns.filter { !$0.field.isFixedColumn }
        return out
    }

    /// 设置单列显隐
    func setVisible(_ field: MarketField, visible: Bool, page: MarketConfigPage) {
        var c = self.config(for: page)
        if let idx = c.columns.firstIndex(where: { $0.field == field }) {
            c.columns[idx].visible = visible
        }
        update(page, config: c)
    }

    /// 列排序：用户在"编辑表头"里上下移动（调整 columns 数组顺序）
    func moveColumns(page: MarketConfigPage, fromOffsets: IndexSet, toOffset: Int) {
        var c = self.config(for: page)
        c.columns.move(fromOffsets: fromOffsets, toOffset: toOffset)
        update(page, config: c)
    }

    /// 覆盖列宽
    func setWidthOverride(_ field: MarketField, width: CGFloat?, page: MarketConfigPage) {
        var c = self.config(for: page)
        if let idx = c.columns.firstIndex(where: { $0.field == field }) {
            c.columns[idx].widthOverride = width
        }
        update(page, config: c)
    }

    /// 设置冻结列数（1~3 连续冻结；第 1 列恒冻结不可取消，下限 1）
    func setFrozenCount(_ n: Int, page: MarketConfigPage) {
        var c = self.config(for: page)
        c.frozenCount = min(3, max(1, n))
        update(page, config: c)
    }

    /// 设置排序规则（点击表头切换：同字段循环 asc/desc/nil；其他字段切 desc 起）
    func toggleSort(field: MarketField, page: MarketConfigPage) {
        var c = self.config(for: page)
        if let r = c.sortRule, r.field == field {
            switch r.order {
            case .descending: c.sortRule = MarketSortRule(field: field, order: .ascending)
            case .ascending:  c.sortRule = nil   // 第 3 击 = 取消排序，恢复列表原生顺序
            }
        } else {
            c.sortRule = MarketSortRule(field: field, order: .descending)
        }
        update(page, config: c)
    }

    /// 重置单页（点击"恢复默认")
    func reset(page: MarketConfigPage) {
        configs[page] = Self.defaultConfig()
        saveToDisk()
    }

    /// 重写全部（首次启动 or 全部重置）
    func resetAll() {
        for p in MarketConfigPage.allCases {
            configs[p] = Self.defaultConfig()
        }
        saveToDisk()
    }

    // MARK: - 默认值

    static func defaultConfig() -> MarketPageConfig {
        let defaultsVisible: [MarketField] = MarketField.defaultsVisible
        var cols: [MarketColumnPref] = []
        // 先按 defaultsVisible 顺序
        for f in defaultsVisible {
            cols.append(MarketColumnPref(field: f, visible: true, widthOverride: nil))
        }
        // 其他可配置字段默认隐藏，接在后面
        for f in MarketField.allCases where !defaultsVisible.contains(f) && f.isConfigurable {
            cols.append(MarketColumnPref(field: f, visible: false, widthOverride: nil))
        }
        return MarketPageConfig(columns: cols, sortRule: nil)
    }
}
