//
//  FavoritesStore.swift
//  Kline
//
//  Created by AI on 2026/09/01.
//
//  自选与分组的持久化：
//  - 支持「自定义分组」：用户手动增删、拖动排序
//  - 支持「指标公式自动分组」：用户编写通达信公式，打开分组时根据公式
//    最新一期输出值是否 > 0 动态组成分组（结果可手动刷新）
//  - schema 3：分组内固顶（pinnedMetaIDs，纯显示层）+ 全局备注（notes，key = String(metaID)）
//  - schema 5：磁盘绑定键从 metaID 改为 file（如 "SH#600000"）——meta_id 在主库全量重建时
//    会整体重排（2026-10-05 事故：自选/分组/置顶/备注全部失联），而 file 全库唯一且跨库稳定。
//    内存模型仍用 metaID（UI 全以 metaID 为身份），翻译收敛在 loadFromDisk / saveToDisk 边界
//  - 所有配置写入 Documents/Favorites/favorites.json，启动时自动加载
//

import Foundation
import SwiftUI
import Combine

// MARK: - 分组类型

enum FavoritesGroupKind: String, Codable, Hashable {
    case manual     // 自定义：手动增删
    case formula    // 公式自动：公式选股结果
}

struct FavoritesGroup: Identifiable, Codable, Hashable {
    var id: UUID
    var name: String
    var kind: FavoritesGroupKind
    /// manual 分组：组内标的 metaID 有序列表（用户拖放顺序）
    var manualMetaIDs: [Int]
    /// formula 分组：通达信公式文本（保存用户原始输入，区分大小写转大写交给引擎）
    /// 旧档遗留的内嵌文本；新档只存 `formulaID` 引用（二者互斥）
    var formula: String?
    /// formula 分组：选股公式库条目 id，与内嵌 `formula` 互斥
    var formulaID: String?
    /// formula 分组最近一次刷新缓存的命中 metaID（便于表格先显示，用户点刷新再重算）
    var cachedMatches: [Int]?
    /// formula 分组上次刷新时间
    var updatedAt: Date?
    /// 是否显示在自选 Tab（用户可"隐藏"某分组）
    var isHidden: Bool
    /// schema 3：分组内固顶的 metaID（数组顺序 = 固顶顺序，可多只；纯显示层，
    /// 与 `cachedMatches` 无关，公式分组刷新选股后固顶保持）。
    /// 必须是可选：本结构没有自定义 `init(from:)`，非可选新增字段会让旧档 decode 失败 → 整档丢
    var pinnedMetaIDs: [Int]? = nil

    static func manual(name: String) -> FavoritesGroup {
        FavoritesGroup(id: UUID(), name: name, kind: .manual,
                       manualMetaIDs: [], formula: nil, formulaID: nil,
                       cachedMatches: nil, updatedAt: nil, isHidden: false)
    }

    static func formula(name: String, formula: String) -> FavoritesGroup {
        FavoritesGroup(id: UUID(), name: name, kind: .formula,
                       manualMetaIDs: [], formula: formula, formulaID: nil,
                       cachedMatches: nil, updatedAt: nil, isHidden: false)
    }

    /// 引用式构造：只存选股公式库条目 id（新档使用）
    static func formula(name: String, formulaID: String?) -> FavoritesGroup {
        FavoritesGroup(id: UUID(), name: name, kind: .formula,
                       manualMetaIDs: [], formula: nil, formulaID: formulaID,
                       cachedMatches: nil, updatedAt: nil, isHidden: false)
    }
}

// MARK: - 根配置（对应 JSON 文件结构）

private struct FavoritesRoot: Codable {
    var groups: [FavoritesGroup]
    var selectedGroupID: UUID?
    var schemaVersion: Int
    /// schema 3：全局备注，key = `String(metaID)`，顺序无关；nil / 缺字段 = 无备注。
    /// 禁止改成 `[Int: String]`：Swift 对非 String key 的字典会被 `JSONEncoder` 编码成交替数组
    var notes: [String: String]? = nil
    /// schema 4：行情页全局固顶标的（与分组内固顶 FavoritesGroup.pinnedMetaIDs 互为独立）。
    /// Set → [Int] 用 sorted() 保持 JSON 稳定顺序，读回时再转 Set。
    var globalPinnedMetaIDs: [Int]? = nil
}

// MARK: - schema 5 磁盘结构（绑定键 = file）

/// schema 5 分组磁盘结构：`manualFiles` / `pinnedFiles` 以 file 为键（跨主库重建稳定）。
/// `cachedMatches` 是公式命中的派生缓存，v5 起不再持久化（App 打开分组时自动重算）。
private struct FavoritesGroupV5: Codable {
    var id: UUID
    var name: String
    var kind: FavoritesGroupKind
    var isHidden: Bool
    /// manual 分组：组内标的 file 有序列表（保持用户拖放顺序）
    var manualFiles: [String]
    /// 分组内固顶的 file（数组顺序 = 固顶顺序）
    var pinnedFiles: [String]?
    /// 旧档遗留的内嵌公式文本（仅迁移用）
    var formula: String?
    /// 选股公式库条目 id
    var formulaID: String?
    var updatedAt: Date?
}

private struct FavoritesRootV5: Codable {
    var groups: [FavoritesGroupV5]
    var selectedGroupID: UUID?
    var schemaVersion: Int
    /// 全局备注，key = file
    var notesByFile: [String: String]? = nil
    /// 行情页全局固顶标的 file（sorted 保持 JSON 稳定顺序）
    var globalPinnedFiles: [String]? = nil
}

// MARK: - Store

@MainActor
final class FavoritesStore: ObservableObject {
    static let shared = FavoritesStore()

    /// 分组列表（已按 group.index 排序）
    @Published var groups: [FavoritesGroup] = []

    /// 当前选中的分组
    @Published var selectedGroupID: UUID?

    /// schema 3：全局备注（同一标的在手动分组 / 公式分组 /「全部」/ 行情页内容一致）。
    /// key = `String(metaID)`；空 / 不存在的 key = 无备注（空串一律按删除处理，不存空串）
    @Published private(set) var notes: [String: String] = [:]

    /// 全局固定的标的ID集合（用于行情页面置顶显示）
    @Published private(set) var pinnedMetaIDs: Set<Int> = []

    /// 持仓中的标的ID集合（用于行情页面红色高亮显示）
    private var positionedMetaIDs: Set<Int> = []

    /// 「全部」虚拟分组的固定 id：它不是 groups 里的实体，但 Tab 选中、计数、取数都要靠
    /// 一个稳定标识反查。若用 `UUID()` 每次新建，`resolveMetaItems` 永远查不到 → 计数恒为 0、
    /// 内容恒为空、选中态与重启后的选中都会失配
    static let allGroupID = UUID(uuidString: "00000000-0000-0000-0000-0000000000FF")!

    /// 「我的自选」虚拟组 id：手工自选并集中的非指数标的
    static let myStocksGroupID = UUID(uuidString: "00000000-0000-0000-0000-0000000000F1")!
    /// 「我的指数」虚拟组 id：手工自选并集中的指数标的（沪深京指数 / 扩展行情指数）
    static let myIndicesGroupID = UUID(uuidString: "00000000-0000-0000-0000-0000000000F2")!
    /// 「当前持仓」虚拟组 id：模拟交易全部账户当前有持仓（qty > 0）的标的
    static let currentPositionsGroupID = UUID(uuidString: "00000000-0000-0000-0000-0000000000F3")!
    /// 「历史持仓」虚拟组 id：曾有买入成交、但当前已清仓的标的（按成交记录 fills 推导）
    static let historicalPositionsGroupID = UUID(uuidString: "00000000-0000-0000-0000-0000000000F4")!
    /// 「标的组合」虚拟组 id：自定义联动多图布局（各视图独立标的与周期，见 ChartComboStore）
    static let comboGroupID = UUID(uuidString: "00000000-0000-0000-0000-0000000000F5")!

    /// 指数类型 meta.type 集合（我的指数口径，与行情页「ETF指数」一致）
    static let indexMetaTypes: Set<String> = ["沪深京指数", "扩展行情指数"]

    /// 是否内置虚拟分组（全部 / 我的自选 / 我的指数 / 当前持仓 / 历史持仓 / 标的组合）：
    /// 虚拟分组不在持久化的 `groups` 数组中，不能手动增删 / 固顶 / 组内重排。
    static func isVirtualGroupID(_ id: UUID) -> Bool {
        id == allGroupID || id == myStocksGroupID || id == myIndicesGroupID
            || id == currentPositionsGroupID || id == historicalPositionsGroupID
            || id == comboGroupID
    }

    /// 是否持仓类虚拟分组（当前持仓 / 历史持仓：成员由模拟交易自动衍生，不可手动增删）
    static func isHoldingsGroupID(_ id: UUID) -> Bool {
        id == currentPositionsGroupID || id == historicalPositionsGroupID
    }

    /// 旧默认手工分组名：侧栏由虚拟「我的自选 / 我的指数」替代，不再作为普通分组重复展示
    static let legacyDefaultManualGroupName = "我的自选"

    /// 「全部」虚拟分组：所有 manual 分组的去重并集（不持久化，动态计算）
    var allGroup: FavoritesGroup {
        FavoritesGroup(id: Self.allGroupID, name: "全部", kind: .manual,
                       manualMetaIDs: manualFavoriteIDsUnion(), formula: nil, formulaID: nil,
                       cachedMatches: nil, updatedAt: nil, isHidden: false)
    }

    /// 「我的自选」虚拟分组兜底壳（成员请用 `resolveMetaItems` 取）
    var myStocksGroup: FavoritesGroup {
        FavoritesGroup(id: Self.myStocksGroupID, name: "我的自选", kind: .manual,
                       manualMetaIDs: [], formula: nil, formulaID: nil,
                       cachedMatches: nil, updatedAt: nil, isHidden: false)
    }

    /// 「我的指数」虚拟分组兜底壳
    var myIndicesGroup: FavoritesGroup {
        FavoritesGroup(id: Self.myIndicesGroupID, name: "我的指数", kind: .manual,
                       manualMetaIDs: [], formula: nil, formulaID: nil,
                       cachedMatches: nil, updatedAt: nil, isHidden: false)
    }

    /// 「当前持仓」虚拟分组兜底壳
    var currentPositionsGroup: FavoritesGroup {
        FavoritesGroup(id: Self.currentPositionsGroupID, name: "当前持仓", kind: .manual,
                       manualMetaIDs: [], formula: nil, formulaID: nil,
                       cachedMatches: nil, updatedAt: nil, isHidden: false)
    }

    /// 「历史持仓」虚拟分组兜底壳
    var historicalPositionsGroup: FavoritesGroup {
        FavoritesGroup(id: Self.historicalPositionsGroupID, name: "历史持仓", kind: .manual,
                       manualMetaIDs: [], formula: nil, formulaID: nil,
                       cachedMatches: nil, updatedAt: nil, isHidden: false)
    }

    /// 「标的组合」虚拟分组兜底壳（成员是 ChartCombo，不是 MetaItem）
    var comboGroup: FavoritesGroup {
        FavoritesGroup(id: Self.comboGroupID, name: "标的组合", kind: .manual,
                       manualMetaIDs: [], formula: nil, formulaID: nil,
                       cachedMatches: nil, updatedAt: nil, isHidden: false)
    }

    /// 侧栏「自选」分区展示的分组列表：固定五项（我的自选 / 我的指数 / 当前持仓 / 历史持仓 / 标的组合）
    /// 置顶 + 其余非隐藏自建 / 公式分组（旧默认手工分组「我的自选」已由虚拟归类替代，不重复展示）。
    var sidebarGroups: [FavoritesGroup] {
        let all = DatabaseManager.shared.metaList
        let unionIDs = manualFavoriteIDsUnion()
        let stockIDs = myFavoriteIDs(unionIDs: unionIDs, indexType: false, allMeta: all)
        let indexIDs = myFavoriteIDs(unionIDs: unionIDs, indexType: true, allMeta: all)
        var out: [FavoritesGroup] = [
            FavoritesGroup(id: Self.myStocksGroupID, name: "我的自选", kind: .manual,
                           manualMetaIDs: stockIDs, formula: nil, formulaID: nil,
                           cachedMatches: nil, updatedAt: nil, isHidden: false),
            FavoritesGroup(id: Self.myIndicesGroupID, name: "我的指数", kind: .manual,
                           manualMetaIDs: indexIDs, formula: nil, formulaID: nil,
                           cachedMatches: nil, updatedAt: nil, isHidden: false),
            FavoritesGroup(id: Self.currentPositionsGroupID, name: "当前持仓", kind: .manual,
                           manualMetaIDs: currentHoldingMetaIDs(), formula: nil, formulaID: nil,
                           cachedMatches: nil, updatedAt: nil, isHidden: false),
            FavoritesGroup(id: Self.historicalPositionsGroupID, name: "历史持仓", kind: .manual,
                           manualMetaIDs: historicalHoldingMetaIDs(), formula: nil, formulaID: nil,
                           cachedMatches: nil, updatedAt: nil, isHidden: false),
            FavoritesGroup(id: Self.comboGroupID, name: "标的组合", kind: .manual,
                           manualMetaIDs: [], formula: nil, formulaID: nil,
                           cachedMatches: nil, updatedAt: nil, isHidden: false)
        ]
        out.append(contentsOf: visibleGroups.filter { g in
            !(g.kind == .manual && g.name == Self.legacyDefaultManualGroupName)
        })
        return out
    }

    /// 所有手工分组的自选并集（按分组顺序、组内顺序去重），即原「全部」虚拟组口径
    func manualFavoriteIDsUnion() -> [Int] {
        var seen: Set<Int> = []
        var ids: [Int] = []
        for g in groups where g.kind == .manual {
            for m in g.manualMetaIDs where seen.insert(m).inserted {
                ids.append(m)
            }
        }
        return ids
    }

    /// 手工自选按类型拆分（indexType == true → 我的指数；false → 我的自选）
    private func myFavoriteIDs(unionIDs: [Int], indexType: Bool, allMeta: [MetaItem]) -> [Int] {
        var typeByID: [Int: String] = [:]
        typeByID.reserveCapacity(allMeta.count)
        for m in allMeta { typeByID[m.id] = m.type }
        return unionIDs.filter { id in
            let isIndex = typeByID[id].map { Self.indexMetaTypes.contains($0) } ?? false
            return isIndex == indexType
        }
    }

    /// 当前持仓标的 id（模拟交易全部账户 + 交割单净持仓，qty > 0，去重）
    func currentHoldingMetaIDs() -> [Int] {
        var seen = Set<Int>()
        var out: [Int] = []
        for p in SimStore.shared.visiblePositions where p.qty > 0 {
            if seen.insert(p.metaID).inserted { out.append(p.metaID) }
        }
        for id in StatementStore.shared.currentHoldingMetaIDs() where id > 0 {
            if seen.insert(id).inserted { out.append(id) }
        }
        return out
    }

    /// 历史持仓标的 id：曾有买入成交、但当前已清仓（模拟成交 + 交割单合并，按最近买入成交时间倒序）
    func historicalHoldingMetaIDs() -> [Int] {
        let current = Set(currentHoldingMetaIDs())
        var lastBuyAt: [Int: Date] = [:]
        for f in SimStore.shared.visibleFills where f.direction == .buy && f.metaID > 0 {
            guard !current.contains(f.metaID) else { continue }
            if let prev = lastBuyAt[f.metaID], prev >= f.tradedAt { continue }
            lastBuyAt[f.metaID] = f.tradedAt
        }
        for f in StatementStore.shared.visibleFills where f.direction == .buy && f.metaID > 0 {
            guard !current.contains(f.metaID) else { continue }
            if let prev = lastBuyAt[f.metaID], prev >= f.tradedAt { continue }
            lastBuyAt[f.metaID] = f.tradedAt
        }
        return lastBuyAt.sorted { $0.value > $1.value }.map(\.key)
    }

    private let fm = FileManager.default
    /// 档结构版本：2 起公式分组只存 `formulaID` 引用（1 为内嵌 formula 文本的旧档）；
    /// 3 起新增「分组内固顶」与「全局备注」；
    /// 4 起新增「行情页全局固顶」（globalPinnedMetaIDs）—— 旧档 decode 自动 nil，
    /// 启动时 needsSchemaRewrite 触发 saveToDisk 自动升级；
    /// 5 起磁盘绑定键改为 file（meta_id 跨主库重建会重排，file 不会）——读档先试 v5
    /// 结构、失败回落旧档（metaID 键），写档恒为 v5
    private let currentSchema = 5
    /// 读到的档版本低于 `currentSchema` 时为 true：即使没有任何分组改动也要回写一次
    private var needsSchemaRewrite = false
    /// metaID ↔ file 翻译表（init 时同步读一次 meta 表；主库全量替换需重启 App，无需刷新）。
    /// 空表 = 主库不可用：此时写档被跳过，避免把翻译失败的自选清空落盘
    private var fileByMetaId: [Int: String] = [:]
    private var metaIdByFile: [String: Int] = [:]
    /// 主库未就绪（翻译表为空）时**暂存**的 v5 档：等主库就绪再翻译。
    /// §11.44：此前直接翻译会把 v5 的 file 键**整体丢弃**（2026-10-19 实测冷启动自选=0）
    private var pendingV5Root: FavoritesRootV5?
    /// 主库就绪订阅（仅在翻译表为空时挂一次）
    private var dbReadyCancellable: AnyCancellable?
    /// 持仓 / 成交变化订阅（当前持仓 / 历史持仓分组实时刷新）
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Lifecycle

    private init() {
        // 先建翻译表（v5 磁盘键 ↔ 内存 metaID）；readFileMapsSync 自开只读短连接，
        // 不依赖 DatabaseManager 的异步 metaList
        let maps = DatabaseManager.shared.readFileMapsSync()
        fileByMetaId = maps.fileByMetaId
        metaIdByFile = maps.metaIdByFile
        if fileByMetaId.isEmpty {
            DebugLogger.shared.log("[FavoritesStore] meta 映射为空（主库尚未就绪）——v5 档暂存待翻译，写档一并跳过")
        }
        // 立即读档；档不存在则写入默认的"我的自选"分组
        if loadFromDisk() {
            // 迁移发生在读档后、写档前，因此只写一次
            let migratedFormula = migrateFormulaGroupsIfNeeded()
            let migratedItemOps = migrateItemOpsIfNeeded()
            // 读到旧版本档即无条件回写一次，把 schemaVersion 落到 3（即便是无需迁移的手动分组档）
            if migratedFormula || migratedItemOps || needsSchemaRewrite { saveToDisk() }
        } else {
            let def = FavoritesGroup.manual(name: "我的自选")
            groups = [def]
            // 默认选中虚拟「我的自选」分组（侧栏固定四项之一）
            selectedGroupID = Self.myStocksGroupID
            saveToDisk()
        }
        // 翻译表为空（主库未就绪）→ 挂一次就绪订阅：就绪后重建翻译表并翻译暂存的 v5 档
        scheduleTranslationWhenDBReady()

        // 初始化持仓状态
        updatePositionedMetaIDs()

        // 持仓 / 成交变化 → 更新持仓高亮并通知：当前持仓 / 历史持仓分组与行情页持仓高亮实时刷新
        SimStore.shared.$positions
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updatePositionedMetaIDs()
                self.objectWillChange.send()
            }
            .store(in: &cancellables)
        SimStore.shared.$fills
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // 交割单（手动填写 / 导入）变化 → 当前/历史持仓与行情页持仓高亮同步刷新
        StatementStore.shared.$fills
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.updatePositionedMetaIDs()
                self.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    // MARK: - 主库就绪后补翻译（§11.44 冷启动竞态）

    /// 主库尚未就绪时挂一次「就绪」订阅（`readFileMapsSync` 在就绪前会拿到空表）。
    private func scheduleTranslationWhenDBReady() {
        guard metaIdByFile.isEmpty else { return }
        dbReadyCancellable = DatabaseManager.shared.$isLoaded
            .filter { $0 }
            .first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.translateAfterDBReady() }
    }

    /// 主库就绪回调：重建翻译表 → 翻译暂存的 v5 档（本次翻译不再丢任何 file 键）。
    private func translateAfterDBReady() {
        let maps = DatabaseManager.shared.readFileMapsSync()
        guard !maps.metaIdByFile.isEmpty else {
            DebugLogger.shared.log("[FavoritesStore] 主库已就绪但 meta 表仍不可读 → 自选暂缓翻译（磁盘档未动）")
            return
        }
        fileByMetaId = maps.fileByMetaId
        metaIdByFile = maps.metaIdByFile
        if let root = pendingV5Root {
            pendingV5Root = nil
            applyV5Root(root)
            updatePositionedMetaIDs()
            DebugLogger.shared.log("[FavoritesStore] 主库就绪后补翻译 v5 档：分组 \(groups.count) 个"
                                   + " · 自选 \(groups.reduce(0) { $0 + $1.manualMetaIDs.count }) 只")
        }
        // 旧档（≤ v4）在 init 里因映射为空而跳过的「回写升级」在这里补一次
        if needsSchemaRewrite { saveToDisk() }
    }

    // MARK: - 迁移

    /// 幂等迁移：把旧档中「内嵌公式文本」的公式分组改为「引用选股公式库条目」。
    ///
    /// 迁移只在读档成功后执行一次（读档后、写档前）：`formulaID != nil` 的分组直接
    /// 跳过，已迁移的档（schemaVersion 2）不会再重复导入。
    /// 返回值表示本次迁移是否对分组数据做了改动（有改动则由调用方统一写盘一次）。
    @discardableResult
    private func migrateFormulaGroupsIfNeeded() -> Bool {
        var changed = false
        for i in groups.indices where groups[i].kind == .formula {
            // 已有引用 → 已完成迁移，跳过
            guard groups[i].formulaID == nil else { continue }
            guard let text = groups[i].formula else { continue }

            if text.isEmpty {
                // 内嵌文本为空：不建库条目，只清字段，表现为「未选择公式」
                groups[i].formula = nil
                changed = true
                continue
            }

            // 以分组名在选股公式库建条目（重名自动加序号后缀）
            if let newID = FormulaLibraryStore.shared.importPicker(name: groups[i].name,
                                                                   formula: text) {
                groups[i].formulaID = newID
                groups[i].formula = nil
                groups[i].cachedMatches = nil
                changed = true
            } else {
                // 导入失败：宁可保留旧文本也不要丢公式（下次启动会再尝试）
                DebugLogger.shared.log("[FavoritesStore] migrate formula group failed: \(groups[i].name)")
            }
        }
        // 迁移结果交给调用方统一写盘（把 schemaVersion 写成 2，只写一次）
        return changed
    }

    /// 幂等迁移（schema 3）：新增「分组内固顶」与「全局备注」两个可选字段。
    ///
    /// 二者都是可选字段：旧档里没有这两个 key，synthesized Codable 走 `decodeIfPresent`
    /// 得到 nil，读取侧一律按「无固顶 / 无备注」处理，因此这里不需要逐条补值 —— 只做两件事：
    /// 1) 固顶列表去重（只清理列表自身，**绝不触碰** `manualMetaIDs` / `cachedMatches`
    /// 的成员与顺序，也不按 `manualMetaIDs` 过滤固顶，否则公式分组的固顶会被误清）；
    /// 2) 回传本次是否有实际改动（是否需要把 schemaVersion 回写成 3，由调用方结合
    ///    `needsSchemaRewrite` 决定，口径与 `migrateFormulaGroupsIfNeeded` 一致）。
    @discardableResult
    private func migrateItemOpsIfNeeded() -> Bool {
        var changed = false
        for i in groups.indices {
            guard let pinned = groups[i].pinnedMetaIDs, !pinned.isEmpty else { continue }
            var seen = Set<Int>()
            let deduped = pinned.filter { seen.insert($0).inserted }
            if deduped != pinned {
                groups[i].pinnedMetaIDs = deduped
                changed = true
            }
        }
        return changed
    }

    // MARK: - 读档/存档

    private var fileURL: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Favorites", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("favorites.json")
    }

    @discardableResult
    private func loadFromDisk() -> Bool {
        let url = fileURL
        guard fm.fileExists(atPath: url.path) else { return false }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            // 先试 schema 5（file 键）；decode 失败（旧档没有 manualFiles 等必填键）回落旧结构
            if let v5 = try? decoder.decode(FavoritesRootV5.self, from: data) {
                if metaIdByFile.isEmpty {
                    // §11.44：主库未就绪（翻译表为空）→ **暂不翻译**（否则 file 键会被整体丢弃），
                    // 存起来等就绪后补翻译（见 `translateAfterDBReady`）
                    pendingV5Root = v5
                    DebugLogger.shared.log("[FavoritesStore] 主库尚未就绪：v5 档暂存（\(v5.groups.count) 个分组）待就绪后翻译")
                } else {
                    applyV5Root(v5)
                }
            } else {
                let root = try decoder.decode(FavoritesRoot.self, from: data)
                // 旧版本档（schemaVersion < 当前版本）打上回写标记：由 init 读档后无条件写回一次
                if root.schemaVersion < currentSchema { needsSchemaRewrite = true }
                applyLegacyRoot(root)
            }
            return true
        } catch {
            DebugLogger.shared.log("[FavoritesStore] load failed \(error)")
            return false
        }
    }

    /// LAN同步热重载：对端覆盖 favorites.json 后重新读档（/sync/reload-config 调用）。
    /// 复用既有 loadFromDisk 读档路径（先试 v5 结构、失败回落旧档）；读档失败（文件缺失/损坏）
    /// 保留内存现状不清空；重载后刷新持仓高亮集合。
    func reloadFromDisk() {
        if loadFromDisk() {
            updatePositionedMetaIDs()
        } else {
            DebugLogger.shared.log("[FavoritesStore] LAN同步热重载：读档失败，保留内存现状")
        }
    }

    /// 主库整库替换后：重建 file ↔ metaID 翻译表并按 v5 盘档重译内存模型
    /// （主库全量重建可能导致 meta.id 重排；盘档键为稳定的 file，重译后自选/分组/置顶/备注不丢）
    func reloadMetaMapsAfterMainDBReplace() {
        let maps = DatabaseManager.shared.readFileMapsSync()
        guard !maps.metaIdByFile.isEmpty else {
            DebugLogger.shared.log("[FavoritesStore] 主库替换后 meta 映射仍为空 → 保留内存现状")
            return
        }
        fileByMetaId = maps.fileByMetaId
        metaIdByFile = maps.metaIdByFile
        pendingV5Root = nil
        if loadFromDisk() {
            updatePositionedMetaIDs()
            DebugLogger.shared.log("[FavoritesStore] 主库替换后已按 file 重译自选：分组 \(groups.count) 个")
        } else {
            DebugLogger.shared.log("[FavoritesStore] 主库替换后读档失败 → 保留内存现状")
        }
    }

    /// schema 5 读档：file → metaID（查不到 = 标的已从主库移除，丢弃并计数）
    private func applyV5Root(_ root: FavoritesRootV5) {
        var droppedFiles = 0
        groups = root.groups.map { g in
            let ids = g.manualFiles.compactMap { f -> Int? in
                guard let id = metaIdByFile[f] else { droppedFiles += 1; return nil }
                return id
            }
            let pinned = g.pinnedFiles?.compactMap { f -> Int? in
                guard let id = metaIdByFile[f] else { droppedFiles += 1; return nil }
                return id
            }
            return FavoritesGroup(id: g.id, name: g.name, kind: g.kind,
                                  manualMetaIDs: ids, formula: g.formula, formulaID: g.formulaID,
                                  cachedMatches: nil, updatedAt: g.updatedAt,
                                  isHidden: g.isHidden, pinnedMetaIDs: pinned)
        }
        selectedGroupID = restoredSelectedGroupID(from: root.selectedGroupID)
        var notesOut: [String: String] = [:]
        for (f, text) in root.notesByFile ?? [:] {
            if let id = metaIdByFile[f] { notesOut[String(id)] = text } else { droppedFiles += 1 }
        }
        if notes != notesOut { notes = notesOut }
        let globalPinned = Set((root.globalPinnedFiles ?? []).compactMap { metaIdByFile[$0] })
        if pinnedMetaIDs != globalPinned { pinnedMetaIDs = globalPinned }
        if droppedFiles > 0 {
            DebugLogger.shared.log("[FavoritesStore] v5 载入：\(droppedFiles) 个 file 在当前主库无对应标的，已丢弃")
        }
    }

    /// 旧档（≤ schema 4）读档：磁盘本来就是 metaID，直接沿用（要求主库与档同代；
    /// needsSchemaRewrite 已置位，init 会在首次写档时经 saveToDisk 转成 v5 的 file 键）
    private func applyLegacyRoot(_ root: FavoritesRoot) {
        groups = root.groups
        selectedGroupID = restoredSelectedGroupID(from: root.selectedGroupID)
        // schema 3 全局备注（旧档无该字段 → 空）
        let loadedNotes = root.notes ?? [:]
        if notes != loadedNotes { notes = loadedNotes }
        // schema 4 行情页全局固顶（旧档无该字段 → 空）
        let loadedGlobalPinned = Set(root.globalPinnedMetaIDs ?? [])
        if pinnedMetaIDs != loadedGlobalPinned { pinnedMetaIDs = loadedGlobalPinned }
    }

    func saveToDisk() {
        // 写档前兜底：内存里若还残留旧结构（如绕过 init 的写入路径），先迁移再写
        _ = migrateItemOpsIfNeeded()
        // 翻译表为空 = 主库不可用，此时任何 metaID 都换不出 file：
        // 宁可不写（保持磁盘旧档），也不能把翻译失败后的空自选落盘
        guard !fileByMetaId.isEmpty else {
            DebugLogger.shared.log("[FavoritesStore] save 跳过：meta 映射为空（主库不可用），保留磁盘旧档")
            return
        }
        var dropped = 0
        let groupsV5 = groups.map { g -> FavoritesGroupV5 in
            let files = g.manualMetaIDs.compactMap { id -> String? in
                guard let f = fileByMetaId[id] else { dropped += 1; return nil }
                return f
            }
            let pinnedFiles = g.pinnedMetaIDs?.compactMap { id -> String? in
                guard let f = fileByMetaId[id] else { dropped += 1; return nil }
                return f
            }
            return FavoritesGroupV5(id: g.id, name: g.name, kind: g.kind, isHidden: g.isHidden,
                                    manualFiles: files, pinnedFiles: pinnedFiles,
                                    formula: g.formula, formulaID: g.formulaID, updatedAt: g.updatedAt)
        }
        var notesByFile: [String: String] = [:]
        for (key, text) in notes {
            if let id = Int(key), let f = fileByMetaId[id] { notesByFile[f] = text } else { dropped += 1 }
        }
        let globalFiles = pinnedMetaIDs.compactMap { fileByMetaId[$0] }.sorted()
        if dropped > 0 {
            DebugLogger.shared.log("[FavoritesStore] save：\(dropped) 项 metaID 在当前主库无对应 file，写档时丢弃")
        }
        let root = FavoritesRootV5(groups: groupsV5, selectedGroupID: selectedGroupID,
                                   schemaVersion: currentSchema,
                                   notesByFile: notesByFile.isEmpty ? nil : notesByFile,
                                   globalPinnedFiles: globalFiles.isEmpty ? nil : globalFiles)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(root)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            DebugLogger.shared.log("[FavoritesStore] save failed \(error)")
        }
    }

    // MARK: - Group CRUD

    /// 添加一个新分组（默认末尾）
    @discardableResult
    func addGroup(_ group: FavoritesGroup) -> FavoritesGroup {
        groups.append(group)
        if selectedGroupID == nil { selectedGroupID = group.id }
        saveToDisk()
        return group
    }

    /// 读档后的选中分组校正：虚拟组 id 直接可用；旧「全部」与旧默认手工分组「我的自选」选中
    /// 迁移到虚拟「我的自选」；失效 id 回落「我的自选」
    private func restoredSelectedGroupID(from saved: UUID?) -> UUID {
        guard let saved else { return Self.myStocksGroupID }
        if saved == Self.allGroupID { return Self.myStocksGroupID }
        if Self.isVirtualGroupID(saved) { return saved }
        if let g = groups.first(where: { $0.id == saved }) {
            if g.kind == .manual && g.name == Self.legacyDefaultManualGroupName {
                return Self.myStocksGroupID
            }
            return saved
        }
        return Self.myStocksGroupID
    }

    func removeGroup(id: UUID) {
        guard let idx = groups.firstIndex(where: { $0.id == id }) else { return }
        groups.remove(at: idx)
        if selectedGroupID == id { selectedGroupID = Self.myStocksGroupID }
        saveToDisk()
    }

    func renameGroup(id: UUID, name: String) {
        guard let idx = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[idx].name = name
        saveToDisk()
    }

    /// 更新 formula 分组的公式文本
    func updateFormula(id: UUID, formula: String) {
        guard let idx = groups.firstIndex(where: { $0.id == id }) else { return }
        guard groups[idx].kind == .formula else { return }
        groups[idx].formula = formula
        groups[idx].cachedMatches = nil
        saveToDisk()
    }

    // MARK: - Formula 分组：选股公式引用（自选页 / 公式管理页展示引用状态）

    /// 分组的选股公式引用状态：nil 表示正常；否则返回可直接展示的中文提示
    func formulaIssue(groupID: UUID) -> String? {
        guard let g = groups.first(where: { $0.id == groupID }) else { return nil }
        guard g.kind == .formula, let fid = g.formulaID else { return nil }
        // 引用的选股公式库条目已不存在 → 提示重新选择
        return FormulaLibraryStore.shared.doc(kind: .picker, id: fid) == nil ? "公式已删除，请重新选择" : nil
    }

    /// 分组引用到的选股公式名称（取不到返回 nil）
    func formulaName(groupID: UUID) -> String? {
        guard let g = groups.first(where: { $0.id == groupID }) else { return nil }
        return FormulaLibraryStore.shared.pickerName(id: g.formulaID)
    }

    /// 绑定 / 解绑公式引用（清空旧内嵌文本与旧结果）
    func bindFormula(groupID: UUID, formulaID: String?) {
        guard let idx = groups.firstIndex(where: { $0.id == groupID }) else { return }
        guard groups[idx].kind == .formula else { return }
        groups[idx].formulaID = formulaID
        groups[idx].formula = nil
        groups[idx].cachedMatches = nil
        saveToDisk()
    }

    func moveGroup(fromOffsets: IndexSet, toOffset: Int) {
        groups.move(fromOffsets: fromOffsets, toOffset: toOffset)
        saveToDisk()
    }

    func toggleHidden(id: UUID) {
        guard let idx = groups.firstIndex(where: { $0.id == id }) else { return }
        groups[idx].isHidden.toggle()
        saveToDisk()
    }

    var visibleGroups: [FavoritesGroup] {
        groups.filter { !$0.isHidden }
    }

    // MARK: - Manual 分组：标的 CRUD

    /// 是否任一 manual 分组已经包含此 metaID
    func isFavorited(_ metaID: Int) -> Bool {
        groups.contains { g in g.kind == .manual && g.manualMetaIDs.contains(metaID) }
    }

    /// 属于哪些 manual 分组（返回分组 ID）
    func memberships(of metaID: Int) -> [UUID] {
        groups.compactMap { g in
            guard g.kind == .manual else { return nil }
            return g.manualMetaIDs.contains(metaID) ? g.id : nil
        }
    }

    /// 加入某 manual 分组（若存在则忽略重复）
    func addToGroup(id: UUID, metaID: Int) {
        guard let idx = groups.firstIndex(where: { $0.id == id }) else { return }
        guard groups[idx].kind == .manual else { return }
        if !groups[idx].manualMetaIDs.contains(metaID) {
            groups[idx].manualMetaIDs.append(metaID)
            saveToDisk()
        }
    }

    /// 从某分组移除
    func removeFromGroup(id: UUID, metaID: Int) {
        guard let idx = groups.firstIndex(where: { $0.id == id }) else { return }
        guard groups[idx].kind == .manual else { return }
        groups[idx].manualMetaIDs.removeAll { $0 == metaID }
        saveToDisk()
    }

    /// 切换：若在则从全部 manual 分组移除（取消自选）；若不在则加入第一个 manual 分组
    func toggleFavorite(_ metaID: Int) {
        if isFavorited(metaID) {
            for g in groups where g.kind == .manual {
                removeFromGroup(id: g.id, metaID: metaID)
            }
        } else {
            guard let first = groups.first(where: { $0.kind == .manual }) else {
                let g = addGroup(.manual(name: "我的自选"))
                addToGroup(id: g.id, metaID: metaID)
                return
            }
            addToGroup(id: first.id, metaID: metaID)
        }
    }

    /// manual 分组内拖动排序列表
    func moveInGroup(id: UUID, fromOffsets: IndexSet, toOffset: Int) {
        guard let idx = groups.firstIndex(where: { $0.id == id }) else { return }
        guard groups[idx].kind == .manual else { return }
        groups[idx].manualMetaIDs.move(fromOffsets: fromOffsets, toOffset: toOffset)
        saveToDisk()
    }

    // MARK: - 分组内固顶（纯显示层：手动分组与公式分组都可固顶）

    /// 是否已在该分组固顶。
    /// 虚拟分组（含「全部」及自选四项，`groups` 里查不到）恒为 false。
    func isPinned(groupID: UUID, metaID: Int) -> Bool {
        guard !Self.isVirtualGroupID(groupID),
              let g = groups.first(where: { $0.id == groupID }) else { return false }
        return (g.pinnedMetaIDs ?? []).contains(metaID)
    }

    /// 该分组的固顶顺序（数组顺序 = 展示顺序，可多只）；无固顶 / 虚拟分组返回空
    func pinnedIDs(groupID: UUID) -> [Int] {
        guard !Self.isVirtualGroupID(groupID),
              let g = groups.first(where: { $0.id == groupID }) else { return [] }
        return g.pinnedMetaIDs ?? []
    }

    /// 固顶 / 取消固顶：固顶 = 追加到 `pinnedMetaIDs` 尾部（多只按加入顺序排列），
    /// 取消 = 移除该 id。
    ///
    /// 语义：固顶是纯显示层，与 `cachedMatches` 无关 —— 公式分组刷新选股后固顶依然保持；
    /// 「全部」虚拟分组没有实体，直接 no-op（与 addToGroup / removeFromGroup 的 guard 风格一致）。
    func togglePin(groupID: UUID, metaID: Int) {
        guard !Self.isVirtualGroupID(groupID),
              let idx = groups.firstIndex(where: { $0.id == groupID }) else { return }
        var pinned = groups[idx].pinnedMetaIDs ?? []
        if let at = pinned.firstIndex(of: metaID) {
            pinned.remove(at: at)
        } else {
            pinned.append(metaID)
        }
        // 空列表归一化为 nil（JSON 里不写空数组）
        let next: [Int]? = pinned.isEmpty ? nil : pinned
        guard groups[idx].pinnedMetaIDs != next else { return }   // 同值不写
        groups[idx].pinnedMetaIDs = next
        saveToDisk()
    }

    // MARK: - 移到最前 / 移到最后（仅 manual 实体分组）

    /// 移到分组最前：只重排该分组的 `manualMetaIDs`（该 id 提到首位，其它成员相对顺序不变）
    func moveToFirst(groupID: UUID, metaID: Int) {
        reorderMember(groupID: groupID, metaID: metaID, toFront: true)
    }

    /// 移到分组最后：只重排该分组的 `manualMetaIDs`（该 id 挪到末位，其它成员相对顺序不变）
    func moveToLast(groupID: UUID, metaID: Int) {
        reorderMember(groupID: groupID, metaID: metaID, toFront: false)
    }

    /// 重排实现。
    ///
    /// 关键：只在 `manualMetaIDs` 上做「取出一只 → 插入首 / 末」的原地重排，
    /// **绝对不能**用 `resolveMetaItems` / `items()` 的 `compactMap` 结果整组覆写 ——
    /// `resolveMetaItems` 会丢掉不在 `db.metaList` 里的历史 metaID（停牌 / 退市 / 库未就绪），
    /// 整组覆写等于永久删除分组成员。
    ///
    /// 生效条件（不满足则静默 no-op）：非「全部」虚拟组（`allGroup` 的 id 是固定常量、
    /// 不在 `groups` 里）、且在 `groups` 中的实体分组必须是 `kind == .manual`
    /// （公式分组的顺序由公式结果决定，不接受手动定位）。
    private func reorderMember(groupID: UUID, metaID: Int, toFront: Bool) {
        guard !Self.isVirtualGroupID(groupID) else { return }
        guard let idx = groups.firstIndex(where: { $0.id == groupID }) else { return }
        guard groups[idx].kind == .manual else { return }

        var ids = groups[idx].manualMetaIDs
        guard let at = ids.firstIndex(of: metaID) else { return }   // 不在组内：no-op
        let target = toFront ? 0 : ids.count - 1
        guard at != target else { return }                          // 已就位：同值不写
        ids.remove(at: at)
        ids.insert(metaID, at: toFront ? 0 : ids.count)
        groups[idx].manualMetaIDs = ids
        saveToDisk()
    }

    // MARK: - 全局备注（同一标的跨分组 / 跨页面共用一份）

    /// 备注 key：`String(metaID)`（禁用 `[Int: String]`，避免 JSONEncoder 编成交替数组）
    private static func noteKey(_ metaID: Int) -> String { String(metaID) }

    /// 读备注；未设置（或已被清空）返回 nil
    func note(for metaID: Int) -> String? {
        guard let text = notes[Self.noteKey(metaID)], !text.isEmpty else { return nil }
        return text
    }

    /// 写备注：传入空串（或去空白后为空）= 删除该 key（不存空串）；否则存入去首尾空白后的文本
    func setNote(metaID: Int, text: String) {
        let key = Self.noteKey(metaID)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var next = notes
        if trimmed.isEmpty {
            guard next[key] != nil else { return }          // 同值不写
            next.removeValue(forKey: key)
        } else {
            guard next[key] != trimmed else { return }      // 同值不写
            next[key] = trimmed
        }
        notes = next
        saveToDisk()
    }

    // MARK: - Manual 分组：一键获取 metaID -> MetaItem 列表（从 DatabaseManager metaList 查找）

    func resolveMetaItems(groupID: UUID, allMeta: [MetaItem]) -> [MetaItem] {
        // 「标的组合」虚拟分组成员是 ChartCombo，不用 MetaItem 表示
        if groupID == Self.comboGroupID { return [] }
        // 内置自选虚拟分组：成员实时推导，不落盘
        if groupID == Self.myStocksGroupID || groupID == Self.myIndicesGroupID
            || groupID == Self.currentPositionsGroupID || groupID == Self.historicalPositionsGroupID {
            var lookup: [Int: MetaItem] = [:]
            for m in allMeta { lookup[m.id] = m }
            if groupID == Self.myStocksGroupID {
                return manualFavoriteIDsUnion().compactMap { lookup[$0] }
                    .filter { !Self.indexMetaTypes.contains($0.type) }
            }
            if groupID == Self.myIndicesGroupID {
                return manualFavoriteIDsUnion().compactMap { lookup[$0] }
                    .filter { Self.indexMetaTypes.contains($0.type) }
            }
            if groupID == Self.currentPositionsGroupID {
                return currentHoldingMetaIDs().compactMap { lookup[$0] }
            }
            return historicalHoldingMetaIDs().compactMap { lookup[$0] }
        }
        // 「全部」虚拟分组不在 groups 里：直接取所有 manual 分组的去重并集
        let g = groupID == Self.allGroupID ? allGroup : groups.first(where: { $0.id == groupID })
        guard let g = g else { return [] }
        switch g.kind {
        case .manual:
            var lookup: [Int: MetaItem] = [:]
            for m in allMeta { lookup[m.id] = m }
            return g.manualMetaIDs.compactMap { lookup[$0] }
        case .formula:
            guard let matches = g.cachedMatches else { return [] }
            var lookup: [Int: MetaItem] = [:]
            for m in allMeta { lookup[m.id] = m }
            return matches.compactMap { lookup[$0] }
        }
    }

    func selectedGroup(allMeta: [MetaItem]) -> (group: FavoritesGroup, items: [MetaItem])? {
        let id = selectedGroupID ?? groups.first?.id
        guard let gid = id, let g = groups.first(where: { $0.id == gid }) else { return nil }
        return (g, resolveMetaItems(groupID: gid, allMeta: allMeta))
    }

    // MARK: - Formula 分组：刷新缓存

    /// 对指定 formula 分组，按"候选池"逐只跑公式，更新 cachedMatches。
    ///
    /// - Parameters:
    ///   - id: formula 分组 ID
    ///   - candidates: 候选 meta 列表（沪深主板，全市场，或其他限制范围）
    ///   - cache: 行缓存，提供 matchFormula 能力
    ///   - progress: 每处理一只回传 (done, total)，可在 UI 上显示进度
    ///   - completion: 全部完成回调
    func refreshFormulaGroup(id: UUID,
                             candidates: [MetaItem],
                             cache: MarketRowCache,
                             progress: @escaping (Int, Int) -> Void = { _, _ in },
                             completion: @escaping (Int) -> Void) {
        guard let idx = groups.firstIndex(where: { $0.id == id }) else { completion(0); return }
        guard groups[idx].kind == .formula else { completion(0); return }

        // 取公式文本：优先引用选股公式库条目；取不到再回退读旧的内嵌文本（迁移未完成的兜底）
        var resolved = FormulaLibraryStore.shared.formulaText(id: groups[idx].formulaID)
        if resolved == nil { resolved = groups[idx].formula }

        let groupIdx = idx
        guard let formula = resolved, !formula.isEmpty else {
            // 公式不可用（引用为空 / 引用已被删除 / 内嵌文本为空）：置空缓存并回调 0，不崩溃
            groups[groupIdx].cachedMatches = []
            groups[groupIdx].updatedAt = Date()
            saveToDisk()
            completion(0)
            return
        }

        let total = candidates.count
        guard total > 0 else {
            groups[groupIdx].cachedMatches = []
            groups[groupIdx].updatedAt = Date()
            saveToDisk()
            completion(0)
            return
        }

        // 公式求值需要 80 根历史周线：仅在用户点击「刷新选股」后按需批量准备，不占用启动预取
        cache.prepareFormulaHistory(metas: candidates) { [weak self] in
            guard let self = self else { completion(0); return }
            var matched: [Int] = []
            let lock = NSLock()
            var done = 0
            let group = DispatchGroup()

            for (i, meta) in candidates.enumerated() {
                group.enter()
                // 分批：每 20 只后暂停一下（防止 computeQueue 爆炸）
                let deadline: DispatchTime = .now() + 0.0001 * Double(i)
                cache.computeQueue.asyncAfter(deadline: deadline) {
                    cache.matchFormula(metaID: meta.id, formulaRaw: formula) { ok in
                        if ok {
                            lock.lock()
                            matched.append(meta.id)
                            lock.unlock()
                        }
                        lock.lock()
                        done += 1
                        let d = done
                        lock.unlock()
                        DispatchQueue.main.async { progress(d, total) }
                        group.leave()
                    }
                }
            }
            group.notify(queue: .main) { [weak self] in
                guard let self = self else { return }
                // 保持候选顺序（与 candidates 一致，用户观感一致）
                let orderMap: [Int: Int] = Dictionary(
                    uniqueKeysWithValues: candidates.enumerated().map { ($0.element.id, $0.offset) }
                )
                matched.sort { (orderMap[$0] ?? Int.max) < (orderMap[$1] ?? Int.max) }
                self.groups[groupIdx].cachedMatches = matched
                self.groups[groupIdx].updatedAt = Date()
                self.saveToDisk()
                completion(matched.count)
            }
        }
    }

    /// 清空某 formula 分组缓存（用户改了公式 / 想要强制重算）
    func invalidateFormulaGroup(id: UUID) {
        guard let idx = groups.firstIndex(where: { $0.id == id }) else { return }
        guard groups[idx].kind == .formula else { return }
        groups[idx].cachedMatches = nil
        saveToDisk()
    }

    // MARK: - 持仓状态判断

    /// 更新持仓状态（模拟持仓 + 交割单净持仓）
    func updatePositionedMetaIDs() {
        positionedMetaIDs = Set(SimStore.shared.visiblePositions.map { $0.metaID })
            .union(StatementStore.shared.currentHoldingMetaIDs())
    }

    /// 判断是否为持仓中的标的（用于行情页面红色高亮显示）
    func isPositioned(_ metaID: Int) -> Bool {
        return positionedMetaIDs.contains(metaID)
    }

    // MARK: - 全局固定状态管理

    /// 固定标的（全局置顶，用于行情页面）
    func pin(_ metaID: Int) {
        pinnedMetaIDs.insert(metaID)
        saveToDisk()
    }

    /// 取消固定标的
    func unpin(_ metaID: Int) {
        pinnedMetaIDs.remove(metaID)
        saveToDisk()
    }

    /// 判断是否已固定（全局置顶）
    func isPinned(_ metaID: Int) -> Bool {
        return pinnedMetaIDs.contains(metaID)
    }

    /// 切换固定状态
    func togglePin(_ metaID: Int) {
        if isPinned(metaID) {
            unpin(metaID)
        } else {
            pin(metaID)
        }
    }
}
