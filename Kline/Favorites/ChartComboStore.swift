//
//  ChartComboStore.swift
//  Kline
//
//  「标的组合」仓库：保存用户自定义的联动多图布局（每个视图各自选择标的与周期）。
//  独立落盘 Documents/ChartCombos.json，不触碰全局联动布局 LinkedViews.json。
//

import Foundation
import Combine

/// 一个标的组合：名称 + 各视图 (标的, 周期)
struct ChartCombo: Identifiable, Codable, Hashable {
    var id: UUID
    var name: String
    /// 各视图配置（index 恒为 0..<count 连续递增）
    var views: [LinkedViewConfig]
    var updatedAt: Date

    /// 用于联动 tile 数据槽的 owner 标识：避开真实 metaID（正整数），用 UUID 稳定哈希取负。
    /// 同一组合的不同视图各自持有 view.metaID，但共享同一个 owner 槽命名空间。
    var pageOwnerID: Int {
        var hash: UInt64 = 1469598103934665603
        for byte in id.uuidString.utf8 {
            hash = (hash ^ UInt64(byte)) &* 1099511628211
        }
        return -Int(hash & 0x3FFF_FFFF) - 1
    }

    /// 列表副标题：逐视图摘要，如 "周线·贵州茅台 / 月线·宁德时代"
    var viewSummary: String {
        views.map { "\($0.period.rawValue)·\($0.name)" }.joined(separator: " / ")
    }
}

private struct ChartComboRoot: Codable {
    var schemaVersion: Int
    var combos: [ChartCombo]
}

@MainActor
final class ChartComboStore: ObservableObject {
    static let shared = ChartComboStore()

    @Published private(set) var combos: [ChartCombo] = []

    private let fm = FileManager.default
    private let currentSchema = 1
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private init() {
        loadFromDisk()
    }

    private var fileURL: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("ChartCombos.json")
    }

    private func loadFromDisk() {
        guard fm.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            let root = try decoder.decode(ChartComboRoot.self, from: data)
            combos = root.combos
            DebugLogger.shared.log("[ChartComboStore] 读档完成：\(combos.count) 个标的组合")
        } catch {
            DebugLogger.shared.log("[ChartComboStore] 读档失败（按空档处理）：\(error)")
        }
    }

    private func saveToDisk() {
        let root = ChartComboRoot(schemaVersion: currentSchema, combos: combos)
        do {
            let data = try encoder.encode(root)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            DebugLogger.shared.log("[ChartComboStore] 落盘失败：\(error)")
        }
    }

    /// 配置云同步热重载：外部覆盖 / 删除 ChartCombos.json 后重新读档。
    /// 文件缺失 → 按空档处理（清空内存）；解码失败 → 保留内存现状，避免坏文件清掉用户组合。
    func reloadFromDisk() {
        guard fm.fileExists(atPath: fileURL.path) else {
            if !combos.isEmpty {
                combos = []
                DebugLogger.shared.log("[ChartComboStore] 外部删除配置，已清空标的组合")
            }
            return
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let root = try decoder.decode(ChartComboRoot.self, from: data)
            combos = root.combos
            DebugLogger.shared.log("[ChartComboStore] 热重载完成：\(combos.count) 个标的组合")
        } catch {
            DebugLogger.shared.log("[ChartComboStore] 热重载失败，保留内存现状：\(error)")
        }
    }

    private func assign(_ value: [ChartCombo]) {
        guard combos != value else { return }
        combos = value
        saveToDisk()
    }

    // MARK: - 查询

    func combo(id: UUID) -> ChartCombo? {
        combos.first { $0.id == id }
    }

    // MARK: - 新增 / 编辑 / 删除

    @discardableResult
    func add(name: String, views: [LinkedViewConfig]) -> ChartCombo {
        let normalized = normalizeViews(views)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty
            ? defaultName(for: normalized)
            : trimmed
        let combo = ChartCombo(id: UUID(), name: finalName, views: normalized, updatedAt: Date())
        assign(combos + [combo])
        return combo
    }

    @discardableResult
    func update(id: UUID, name: String, views: [LinkedViewConfig]) -> ChartCombo? {
        guard let idx = combos.firstIndex(where: { $0.id == id }) else { return nil }
        let normalized = normalizeViews(views)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = trimmed.isEmpty ? defaultName(for: normalized) : trimmed
        var arr = combos
        arr[idx].name = finalName
        arr[idx].views = normalized
        arr[idx].updatedAt = Date()
        assign(arr)
        return arr[idx]
    }

    func delete(id: UUID) {
        let next = combos.filter { $0.id != id }
        guard next.count != combos.count else { return }
        assign(next)
    }

    private func normalizeViews(_ views: [LinkedViewConfig]) -> [LinkedViewConfig] {
        views.enumerated().map { idx, v in
            var copy = v
            copy.index = idx
            return copy
        }
    }

    private func defaultName(for views: [LinkedViewConfig]) -> String {
        guard let first = views.first, !first.name.isEmpty else { return "未命名组合" }
        return "\(first.name)组合"
    }
}
