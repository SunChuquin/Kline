//
//  SimStore.swift
//  Kline
//
//  模拟交易总仓库：账户 / 持仓 / 委托 / 成交 / 资金流水 / 操作日志 / 预警记录七类数据的
//  唯一写入口，负责落盘（Documents/Simulation/sim.json）、首次播种、下单撮合、
//  撤单改价、一键平仓与账户资金操作，并提供给视图的聚合查询与汇总口径。
//  约定：所有写操作先比较值再赋值（同值赋值同样会触发 @Published 发布风暴），
//  校验失败（SimTradingRules）一律不写任何数据。
//  schema 3：新增预警记录（alertRecords，仅保留最近 alertRecordLimit 条）。
//
//  阶段 B（状态所有权反转）：**引擎是 sim.json 的唯一写者**——本类所有落盘都经
//  `sim_state_*` op 完成，Swift 侧不再直接写文件（§9.9 S5 单写者原则）。
//

import Foundation
import Combine

// MARK: - 阶段 B：Python 引擎状态持久化（状态所有权反转）

/// 通过 Python 引擎异步保存完整状态到 sim.json（不阻塞调用线程）。
/// 引擎是唯一写者；成功后本地 @Published 已更新；失败仅记日志，不影响内存现状。
private func persistToEngine(state: [String: Any], filePath: String) {
    SimStateBridge.simStateSave(filePath: filePath, state: state) { r in
        if case .failure(let f) = r {
            DebugLogger.shared.log("[SimStore] Python 持久化失败：\(f)")
        }
    }
}

/// 通过 Python 引擎异步加载 sim.json，完成后通过回调返回状态字典。
/// 失败时回调不触发，由调用方保留内存现状（不清空）。
private func loadStateFromEngine(filePath: String,
                                 apply: @escaping ([String: Any]) -> Void) {
    SimStateBridge.simStateLoad(filePath: filePath) { r in
        guard case .success(let state) = r else { return }
        apply(state)
    }
}

// MARK: - 持久化根结构

/// sim.json 的根结构（字段缺失或类型不符时逐项兜底为空，不使读档整体失败）
private struct SimRoot: Codable {
    var schemaVersion: Int
    var accounts: [SimAccount]
    var positions: [SimPosition]
    var orders: [SimOrder]
    var fills: [SimFill]
    var ledger: [LedgerEntry]
    var logs: [ActionLog]
    var conditionalOrders: [SimCondOrder]
    var selectedAccountID: UUID?
    /// schema 3 新增：条件单「仅提醒」触发的预警记录（缺字段 / 解码失败为空数组）
    var alertRecords: [SimAlertRecord]?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, accounts, positions, orders, fills, ledger, logs
        case conditionalOrders, selectedAccountID, alertRecords
    }

    init(schemaVersion: Int, accounts: [SimAccount], positions: [SimPosition],
         orders: [SimOrder], fills: [SimFill], ledger: [LedgerEntry],
         logs: [ActionLog], conditionalOrders: [SimCondOrder], selectedAccountID: UUID?,
         alertRecords: [SimAlertRecord]?) {
        self.schemaVersion = schemaVersion
        self.accounts = accounts
        self.positions = positions
        self.orders = orders
        self.fills = fills
        self.ledger = ledger
        self.logs = logs
        self.conditionalOrders = conditionalOrders
        self.selectedAccountID = selectedAccountID
        self.alertRecords = alertRecords
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decode(Int.self, forKey: .schemaVersion)) ?? 1
        accounts = (try? c.decode([SimAccount].self, forKey: .accounts)) ?? []
        positions = (try? c.decode([SimPosition].self, forKey: .positions)) ?? []
        orders = (try? c.decode([SimOrder].self, forKey: .orders)) ?? []
        fills = (try? c.decode([SimFill].self, forKey: .fills)) ?? []
        ledger = (try? c.decode([LedgerEntry].self, forKey: .ledger)) ?? []
        logs = (try? c.decode([ActionLog].self, forKey: .logs)) ?? []
        conditionalOrders = (try? c.decode([SimCondOrder].self, forKey: .conditionalOrders)) ?? []
        selectedAccountID = try? c.decode(UUID.self, forKey: .selectedAccountID)
        alertRecords = try? c.decodeIfPresent([SimAlertRecord].self, forKey: .alertRecords)
    }
}

// MARK: - Store

@MainActor
final class SimStore: ObservableObject {
    static let shared = SimStore()

    /// 「全部账户汇总」虚拟账户 id（不是 accounts 里的实体，仅作选中标识）
    static let allAccountID = UUID(uuidString: "00000000-0000-0000-0000-0000000000FE")!

    // MARK: 数据（外部只读）

    @Published private(set) var accounts: [SimAccount] = []
    @Published private(set) var positions: [SimPosition] = []
    @Published private(set) var orders: [SimOrder] = []
    @Published private(set) var fills: [SimFill] = []
    @Published private(set) var ledger: [LedgerEntry] = []
    @Published private(set) var logs: [ActionLog] = []
    @Published private(set) var conditionalOrders: [SimCondOrder] = []
    /// 预警记录（条件单「仅提醒」触发时追加；按写入顺序存放，展示请用 `alertRecordsSorted`）
    @Published private(set) var alertRecords: [SimAlertRecord] = []

    /// 当前选中账户；nil 或 allAccountID 表示「全部账户汇总」
    @Published var selectedAccountID: UUID?

    /// 状态 revision（Python 引擎仓的权威版本号，用于状态同步与冲突检测）
    private(set) var revision: Int = 0

    // MARK: 内部状态

    private let fm = FileManager.default
    /// 档结构版本：3 起新增 `alertRecords`（可选字段，旧档解码即为空数组）
    private let currentSchema = 3
    /// 预警记录条数上限（超出丢最旧）
    private let alertRecordLimit = 200
    private let tPlus1Key = "kline.sim.lastTPlus1Refresh"

    /// 条件单结算重入保护（引擎在 SimCondEngine.swift 中读写）
    var condSweepInFlight = false

    /// 首次播种待办（仅当 sim.json 不存在时为 true）
    private var needsSeed = false
    /// 数据库就绪信号订阅
    private var databaseLoadedCancellable: AnyCancellable?

    /// 阶段 B 单写者：引擎尚未就绪（启动早期 `warmUp` 未完成）时的待冲刷状态。
    /// 就绪后一次性 submit，避免「未就绪窗口内的写全部丢失」。
    private var pendingEngineState: [String: Any]?
    /// 引擎就绪（`PythonEngineHost.isLoaded`）→ 冲刷 pendingEngineState 的一次性订阅
    private var engineLoadedCancellable: AnyCancellable?

    // MARK: - Lifecycle

    private init() {
        // 只在「档案不存在」时播种；已存在（即便内容为空）绝不覆盖
        let existed = fm.fileExists(atPath: fileURL.path)
        if existed { _ = loadFromDisk() }
        needsSeed = !existed

        // 日切只刷新可卖数量；条件单结算改为条件单页「立即检查」按钮手动触发，启动不自动结算
        Task { await refreshTPlus1IfNeeded() }
        observeDatabase()
    }

    // MARK: - 选中账户

    var isAllAccountsSelected: Bool {
        selectedAccountID == nil || selectedAccountID == Self.allAccountID
    }

    /// 当前选中账户对应的查询键：全部汇总时返回 nil，否则返回具体账户 id
    var queryAccountID: UUID? {
        isAllAccountsSelected ? nil : selectedAccountID
    }

    // MARK: - 读档 / 存档

    private var fileURL: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Simulation", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("sim.json")
    }

    @discardableResult
    private func loadFromDisk() -> Bool {
        // 阶段 B：优先通过 Python 引擎加载（状态所有权反转）；引擎未就绪时降级到本地文件
        if KlinePythonBridge.shared.isReady {
            loadStateFromEngine(filePath: fileURL.path) { [weak self] state in
                guard let self else { return }
                self.applyLoadedState(state)
            }
            return true
        }
        // 降级：本地文件同步读取
        let url = fileURL
        guard fm.fileExists(atPath: url.path) else { return false }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let root = try decoder.decode(SimRoot.self, from: data)

            assignAccounts(root.accounts)
            assignPositions(root.positions)
            assignOrders(root.orders)
            assignFills(root.fills)
            assignLedger(root.ledger)
            assignLogs(root.logs)
            assignConditionalOrders(root.conditionalOrders)
            assignAlertRecords(root.alertRecords ?? [])

            if let sel = root.selectedAccountID,
               sel == Self.allAccountID || accounts.contains(where: { $0.id == sel }) {
                selectedAccountID = sel
            } else {
                selectedAccountID = accounts.first(where: { !$0.isArchived })?.id
            }
            reanchorMetaIDsIfNeeded()
            return true
        } catch {
            DebugLogger.shared.log("[SimStore] load failed \(error)")
            return false
        }
    }

    /// 将 Python 引擎返回的完整状态应用到 @Published 属性。
    private func applyLoadedState(_ state: [String: Any]) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let data = try JSONSerialization.data(withJSONObject: state)
            let root = try decoder.decode(SimRoot.self, from: data)

            assignAccounts(root.accounts)
            assignPositions(root.positions)
            assignOrders(root.orders)
            assignFills(root.fills)
            assignLedger(root.ledger)
            assignLogs(root.logs)
            assignConditionalOrders(root.conditionalOrders)
            assignAlertRecords(root.alertRecords ?? [])

            if let sel = root.selectedAccountID,
               sel == Self.allAccountID || accounts.contains(where: { $0.id == sel }) {
                selectedAccountID = sel
            } else {
                selectedAccountID = accounts.first(where: { !$0.isArchived })?.id
            }
            // 提取 revision（Python 引擎仓的权威版本号）
            if let rev = state["revision"] as? Int {
                revision = rev
            }
            reanchorMetaIDsIfNeeded()
        } catch {
            DebugLogger.shared.log("[SimStore] 解析 Python 状态失败 \(error)")
        }
    }

    /// LAN同步热重载：对端覆盖 sim.json 后重新读档（/sync/reload-config 调用）。
    /// 复用既有 loadFromDisk 读档路径（整份替换各 @Published）；读档失败保留内存现状不清空。
    func reloadFromDisk() {
        if !loadFromDisk() {
            DebugLogger.shared.log("[SimStore] LAN同步热重载：读档失败，保留内存现状")
        }
    }

    /// 落盘：**引擎为 sim.json 的唯一写者**（阶段 B 单写者收口，§9.9 S5）。
    /// · 引擎就绪 → 经 `sim_state_apply` 落盘（全字段 replace，引擎侧 revision 自增）；
    /// · 引擎尚未就绪（启动早期 `warmUp` 未完成）→ 挂进 `pendingEngineState`，
    ///   就绪后一次性冲刷，避免「未就绪窗口内的写全部丢失」。
    /// 注意：这里的 encode 只为产出引擎入参的 JSON 形状，**不再写本地文件**。
    func saveToDisk() {
        let root = SimRoot(schemaVersion: currentSchema,
                           accounts: accounts,
                           positions: positions,
                           orders: orders,
                           fills: fills,
                           ledger: ledger,
                           logs: logs,
                           conditionalOrders: conditionalOrders,
                           selectedAccountID: selectedAccountID,
                           alertRecords: alertRecords)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(root),
              var stateWithRev = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            DebugLogger.shared.log("[SimStore] 状态编码失败，本次落盘跳过")
            return
        }
        revision += 1
        stateWithRev["revision"] = revision
        persistToEngineWhenReady(stateWithRev)
    }

    /// 引擎就绪则直接落盘，否则挂起待冲刷（见 `saveToDisk`）。
    private func persistToEngineWhenReady(_ state: [String: Any]) {
        guard KlinePythonBridge.shared.isReady else {
            DebugLogger.shared.log("[SimStore] 引擎未就绪，落盘挂起待冲刷（revision=\(revision)）")
            pendingEngineState = state
            ensureEngineLoadedFlushSubscription()
            return
        }
        persistToEngine(state: state, filePath: fileURL.path)
    }

    /// 注册「引擎就绪 → 冲刷 pendingEngineState」的一次性订阅（`.first()`：只冲刷首轮）。
    private func ensureEngineLoadedFlushSubscription() {
        guard engineLoadedCancellable == nil else { return }
        engineLoadedCancellable = PythonEngineHost.shared.$isLoaded
            .filter { $0 }
            .first()
            .sink { [weak self] _ in
                guard let self, let pending = self.pendingEngineState else { return }
                self.pendingEngineState = nil
                persistToEngine(state: pending, filePath: self.fileURL.path)
            }
    }

    // MARK: - 阶段 B：增量同步辅助方法（将单字段变更经 Python 引擎持久化）

    /// 增量同步 conditionalOrders + logs 到 Python 引擎（sim_state_apply）。
    private func syncConditionalOrdersAndLogs(condOrders: [SimCondOrder], logs: [ActionLog]) async {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            var changes: [String: Any] = [:]
            var merge: [String: String] = [:]
            let condData = try encoder.encode(condOrders)
            if let condJSON = try JSONSerialization.jsonObject(with: condData) as? [[String: Any]] {
                changes["conditionalOrders"] = condJSON
                merge["conditionalOrders"] = "replace"
            }
            let logData = try encoder.encode(logs)
            if let logJSON = try JSONSerialization.jsonObject(with: logData) as? [[String: Any]] {
                changes["logs"] = logJSON
                merge["logs"] = "replace"
            }
            SimStateBridge.simStateApply(
                filePath: fileURL.path,
                changes: changes,
                merge: merge
            ) { [weak self] r in
                guard let self else { return }
                if case .success(let state) = r {
                    if let rev = state["revision"] as? Int {
                        self.revision = rev
                    }
                } else if case .failure(let f) = r {
                    DebugLogger.shared.log("[SimStore] syncConditionalOrdersAndLogs：Python 引擎失败 \(f)")
                    self.saveToDisk()
                }
            }
        } catch {
            DebugLogger.shared.log("[SimStore] syncConditionalOrdersAndLogs 编码失败 \(error)")
            saveToDisk()
        }
    }

    /// 增量同步 alertRecords 到 Python 引擎（sim_state_apply）。
    private func syncAlertRecords(alertRecords: [SimAlertRecord]) async {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(alertRecords)
            guard let arrJSON = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
            SimStateBridge.simStateApply(
                filePath: fileURL.path,
                changes: ["alertRecords": arrJSON],
                merge: ["alertRecords": "replace"]
            ) { [weak self] r in
                guard let self else { return }
                if case .success(let state) = r {
                    if let rev = state["revision"] as? Int {
                        self.revision = rev
                    }
                } else if case .failure(let f) = r {
                    DebugLogger.shared.log("[SimStore] syncAlertRecords：Python 引擎失败 \(f)")
                    self.saveToDisk()
                }
            }
        } catch {
            DebugLogger.shared.log("[SimStore] syncAlertRecords 编码失败 \(error)")
            saveToDisk()
        }
    }

    /// 增量同步 positions 到 Python 引擎（sim_state_apply）。
    private func syncPositions(positions: [SimPosition]) async {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(positions)
            guard let arrJSON = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
            SimStateBridge.simStateApply(
                filePath: fileURL.path,
                changes: ["positions": arrJSON],
                merge: ["positions": "replace"]
            ) { [weak self] r in
                guard let self else { return }
                if case .success(let state) = r {
                    if let rev = state["revision"] as? Int {
                        self.revision = rev
                    }
                } else if case .failure(let f) = r {
                    DebugLogger.shared.log("[SimStore] syncPositions：Python 引擎失败 \(f)")
                    self.saveToDisk()
                }
            }
        } catch {
            DebugLogger.shared.log("[SimStore] syncPositions 编码失败 \(error)")
            saveToDisk()
        }
    }

    // MARK: - @Published 写入守卫

    private func assignAccounts(_ value: [SimAccount]) {
        if accounts != value { accounts = value }
    }

    private func assignPositions(_ value: [SimPosition]) {
        if positions != value { positions = value }
    }

    /// 内部（非 private）：条件单整环结算（`SimCondEngine` 扩展）复用同一批 applier。
    func assignOrders(_ value: [SimOrder]) {
        if orders != value { orders = value }
    }

    func assignFills(_ value: [SimFill]) {
        if fills != value { fills = value }
    }

    private func assignLedger(_ value: [LedgerEntry]) {
        if ledger != value { ledger = value }
    }

    private func assignLogs(_ value: [ActionLog]) {
        if logs != value { logs = value }
    }

    func assignConditionalOrders(_ value: [SimCondOrder]) {
        if conditionalOrders != value { conditionalOrders = value }
        // 说明：条件单文案投影（SimRulesProjection）改为条件单列表页按需请求，
        // 启动加载档案时不再触发引擎计算。
        // 阶段 B：增量同步条件单到 Python 引擎（仅发 condOrders 字段，避免全量状态传输）
        applyConditionalOrdersIncremental(value)
    }

    /// 增量将条件单数组同步到 Python 引擎（sim_state_apply），仅发 condOrders 字段。
    private func applyConditionalOrdersIncremental(_ orders: [SimCondOrder]) {
        guard KlinePythonBridge.shared.isReady else { return }
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(orders)
            guard let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
            SimStateBridge.simStateApply(
                filePath: fileURL.path,
                changes: ["conditionalOrders": arr],
                merge: ["conditionalOrders": "replace"]
            ) { [weak self] r in
                guard let self = self else { return }
                if case .success(let state) = r {
                    if let rev = state["revision"] as? Int {
                        self.revision = rev
                    }
                } else if case .failure(let f) = r {
                    DebugLogger.shared.log("[SimStore] 增量条件单同步失败：\(f)")
                }
            }
        } catch {
            DebugLogger.shared.log("[SimStore] 条件单编码失败 \(error)")
        }
    }

    /// 预警记录写入守卫（private：外部只能通过 append / delete / clear 三个口子改）
    private func assignAlertRecords(_ value: [SimAlertRecord]) {
        if alertRecords != value { alertRecords = value }
    }

    // MARK: - 首次播种

    /// 订阅 DatabaseManager 就绪信号：metaList 就绪后执行一次性播种，并重锚旧持久化 metaID。
    /// 条件单结算不再随数据库/行情自动触发，改为条件单页「立即检查」按钮手动处理。
    private func observeDatabase() {
        if DatabaseManager.shared.isLoaded {
            if needsSeed {
                performSeed()
                needsSeed = false
            }
            reanchorMetaIDsIfNeeded()
        }
        databaseLoadedCancellable = DatabaseManager.shared.$isLoaded
            .filter { $0 }
            .first()
            .sink { [weak self] _ in
                guard let self = self else { return }
                if self.needsSeed {
                    self.performSeed()
                    self.needsSeed = false
                }
                self.reanchorMetaIDsIfNeeded()
            }
    }

    /// 主库整库替换（meta.id 可能重排）：供 CNB 周更替换主库后调用，按 code/name 重锚全部持久化 metaID
    func reanchorAfterMainDBReplace() {
        reanchorMetaIDsIfNeeded()
    }

    /// 旧持久化 metaID 重锚：主库重建后 meta.id 会重排，按 code(+name) 语义映射到当前库 id。
    /// 幂等：无差异不写盘；无法匹配的保留原值并记日志。
    private func reanchorMetaIDsIfNeeded() {
        let list = DatabaseManager.shared.metaList
        guard DatabaseManager.shared.isLoaded, !list.isEmpty else { return }
        let index = MetaIDReanchorIndex(list)

        var newPositions = positions
        var newOrders = orders
        var newFills = fills
        var newConds = conditionalOrders
        var newAlerts = alertRecords
        var changed = 0

        for i in newPositions.indices {
            if let id = index.resolveID(code: newPositions[i].code, name: newPositions[i].name),
               id != newPositions[i].metaID {
                newPositions[i].metaID = id
                changed += 1
            }
        }
        for i in newOrders.indices {
            if let id = index.resolveID(code: newOrders[i].code, name: newOrders[i].name),
               id != newOrders[i].metaID {
                newOrders[i].metaID = id
                changed += 1
            }
        }
        for i in newFills.indices {
            if let id = index.resolveID(code: newFills[i].code, name: newFills[i].name),
               id != newFills[i].metaID {
                newFills[i].metaID = id
                changed += 1
            }
        }
        for i in newConds.indices {
            if let id = index.resolveID(code: newConds[i].code, name: newConds[i].name),
               id != newConds[i].metaID {
                newConds[i].metaID = id
                changed += 1
            }
        }
        for i in newAlerts.indices {
            if let id = index.resolveID(code: newAlerts[i].code, name: newAlerts[i].name),
               id != newAlerts[i].metaID {
                newAlerts[i].metaID = id
                changed += 1
            }
        }
        guard changed > 0 else { return }
        assignPositions(newPositions)
        assignOrders(newOrders)
        assignFills(newFills)
        assignConditionalOrders(newConds)
        assignAlertRecords(newAlerts)
        DebugLogger.shared.log("[SimStore] metaID 重锚完成：\(changed) 条（主库 meta.id 重排迁移）")
        saveToDisk()
    }

    /// 按标的代码反查 metaID（先精确匹配，再按纯数字归一化匹配，兼容 "600519.SH" / "SH600519" / "600519"）
    private func resolveMetaID(code: String) -> Int? {
        let list = DatabaseManager.shared.metaList
        if let exact = list.first(where: { $0.code == code }) { return exact.id }
        let digits = code.filter { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return list.first(where: { $0.code.filter { ch in ch.isNumber } == digits })?.id
    }

    /// 今天指定时刻（播种数据的日期锚点）
    private func todayAt(_ hour: Int, _ minute: Int, _ second: Int) -> Date {
        let cal = Calendar.current
        var comps = cal.dateComponents([.year, .month, .day], from: Date())
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        return cal.date(from: comps) ?? Date()
    }

    /// 播种示例数据（仅在首次运行时执行一次）
    private func performSeed() {
        guard accounts.isEmpty else { return }
        let today = Calendar.current.startOfDay(for: Date())

        // ---- 账户 ----
        let main = SimAccount(id: UUID(), name: "主策略账户", badge: "主", colorHex: "#1E5FA8",
                              initialCapital: 1_000_000, cash: 259_203.50,
                              createdAt: today, isArchived: false)
        let da = SimAccount(id: UUID(), name: "打板账户", badge: "板", colorHex: "#B4282E",
                            initialCapital: 200_000, cash: 201_070.00,
                            createdAt: today, isArchived: false)
        let di = SimAccount(id: UUID(), name: "低吸账户", badge: "吸", colorHex: "#1F6E4F",
                            initialCapital: 100_000, cash: 80_280.00,
                            createdAt: today, isArchived: false)
        assignAccounts([main, da, di])

        // ---- 持仓（metaID 反查不到则跳过该行，绝不写 metaID = 0）----
        var seedPositions: [SimPosition] = []
        func addPosition(_ account: SimAccount, code: String, name: String,
                         qty: Int, available: Int, cost: Double) {
            guard let metaID = resolveMetaID(code: code) else { return }
            seedPositions.append(SimPosition(id: UUID(), accountID: account.id, metaID: metaID,
                                             code: code, name: name, qty: qty,
                                             availableQty: available, costPrice: cost, openedAt: today))
        }
        addPosition(main, code: "600519.SH", name: "贵州茅台", qty: 500, available: 500, cost: 1452.30)
        addPosition(main, code: "300750.SZ", name: "宁德时代", qty: 100, available: 100, cost: 218.40)
        addPosition(main, code: "300059.SZ", name: "东方财富", qty: 1000, available: 1000, cost: 14.92)
        addPosition(da, code: "002703.SZ", name: "浙江世宝", qty: 1000, available: 1000, cost: 13.05)
        addPosition(da, code: "600895.SH", name: "张江高科", qty: 600, available: 600, cost: 31.20)
        addPosition(di, code: "002037.SZ", name: "保利联合", qty: 2000, available: 2000, cost: 8.40)
        assignPositions(seedPositions)

        // ---- 委托 ----
        var seedOrders: [SimOrder] = []
        var maotaiOrderID: UUID?
        var eastMoneyOrderID: UUID?
        var zjsbOrderID: UUID?

        if let metaID = resolveMetaID(code: "600519.SH") {
            let t = todayAt(9, 35, 2)
            let o = SimOrder(id: UUID(), accountID: main.id, metaID: metaID, code: "600519.SH",
                             name: "贵州茅台", direction: .buy, priceType: .limit, price: 1460.00,
                             qty: 200, filledQty: 200, status: .filled, createdAt: t, updatedAt: t)
            maotaiOrderID = o.id
            seedOrders.append(o)
        }
        if let metaID = resolveMetaID(code: "300750.SZ") {
            let t = todayAt(14, 51, 8)
            seedOrders.append(SimOrder(id: UUID(), accountID: main.id, metaID: metaID, code: "300750.SZ",
                                       name: "宁德时代", direction: .sell, priceType: .limit, price: 203.00,
                                       qty: 100, filledQty: 0, status: .reported, createdAt: t, updatedAt: t))
        }
        if let metaID = resolveMetaID(code: "300059.SZ") {
            let t = todayAt(14, 52, 30)
            let o = SimOrder(id: UUID(), accountID: main.id, metaID: metaID, code: "300059.SZ",
                             name: "东方财富", direction: .buy, priceType: .market, price: nil,
                             qty: 500, filledQty: 300, status: .partial, createdAt: t, updatedAt: t)
            eastMoneyOrderID = o.id
            seedOrders.append(o)
        }
        if let metaID = resolveMetaID(code: "002703.SZ") {
            let t = todayAt(10, 2, 11)
            let o = SimOrder(id: UUID(), accountID: da.id, metaID: metaID, code: "002703.SZ",
                             name: "浙江世宝", direction: .buy, priceType: .limit, price: 13.05,
                             qty: 1000, filledQty: 1000, status: .filled, createdAt: t, updatedAt: t)
            zjsbOrderID = o.id
            seedOrders.append(o)
        }
        assignOrders(seedOrders)

        // ---- 成交 ----
        var seedFills: [SimFill] = []
        if let metaID = resolveMetaID(code: "600519.SH") {
            let t = todayAt(9, 35, 2)
            seedFills.append(SimFill(id: UUID(), orderID: maotaiOrderID ?? UUID(),
                                     accountID: main.id, metaID: metaID, code: "600519.SH",
                                     name: "贵州茅台", direction: .buy, price: 1460.00, qty: 200,
                                     amount: 292_000.00, fee: 5.00, tradedAt: t,
                                     contractNo: "20260919-001"))
        }
        if let metaID = resolveMetaID(code: "300059.SZ") {
            let t1 = todayAt(13, 20, 44)
            seedFills.append(SimFill(id: UUID(), orderID: UUID(),
                                     accountID: main.id, metaID: metaID, code: "300059.SZ",
                                     name: "东方财富", direction: .sell, price: 15.60, qty: 2000,
                                     amount: 31_200.00, fee: 37.44, tradedAt: t1,
                                     contractNo: "20260919-002"))
            let t2 = todayAt(14, 52, 30)
            seedFills.append(SimFill(id: UUID(), orderID: eastMoneyOrderID ?? UUID(),
                                     accountID: main.id, metaID: metaID, code: "300059.SZ",
                                     name: "东方财富", direction: .buy, price: 15.86, qty: 300,
                                     amount: 47_580.00, fee: 5.00, tradedAt: t2,
                                     contractNo: "20260919-003"))
        }
        if let metaID = resolveMetaID(code: "002703.SZ") {
            let t = todayAt(10, 2, 11)
            seedFills.append(SimFill(id: UUID(), orderID: zjsbOrderID ?? UUID(),
                                     accountID: da.id, metaID: metaID, code: "002703.SZ",
                                     name: "浙江世宝", direction: .buy, price: 13.05, qty: 1000,
                                     amount: 13_050.00, fee: 5.00, tradedAt: t,
                                     contractNo: "20260919-004"))
        }
        assignFills(seedFills)

        // ---- 资金流水 ----
        assignLedger([
            LedgerEntry(id: UUID(), accountID: main.id, kind: .deposit, note: "银证转账入金",
                        amount: 1_000_000.00, balanceAfter: 1_000_000.00,
                        occurredAt: todayAt(9, 31, 0)),
            LedgerEntry(id: UUID(), accountID: main.id, kind: .buy,
                        note: "买入成交 贵州茅台 200 股（含费）",
                        amount: -292_005.00, balanceAfter: 707_995.00,
                        occurredAt: todayAt(9, 35, 2)),
            LedgerEntry(id: UUID(), accountID: main.id, kind: .sell,
                        note: "卖出成交 东方财富 2,000 股（扣费 37.44）",
                        amount: 31_162.56, balanceAfter: 739_157.56,
                        occurredAt: todayAt(13, 20, 44)),
            LedgerEntry(id: UUID(), accountID: main.id, kind: .buy,
                        note: "买入成交 东方财富 300 股（含费）",
                        amount: -47_585.00, balanceAfter: 691_572.56,
                        occurredAt: todayAt(14, 52, 30)),
            LedgerEntry(id: UUID(), accountID: da.id, kind: .deposit,
                        note: "新建「打板账户」初始资金",
                        amount: 200_000.00, balanceAfter: 200_000.00,
                        occurredAt: todayAt(9, 30, 0)),
            LedgerEntry(id: UUID(), accountID: da.id, kind: .buy,
                        note: "买入成交 浙江世宝 1,000 股",
                        amount: -13_055.00, balanceAfter: 186_945.00,
                        occurredAt: todayAt(10, 2, 11))
        ])

        // ---- 操作日志 ----
        assignLogs([
            ActionLog(id: UUID(), accountID: main.id, module: .order,
                      content: "买入 东方财富 500 股 · 市价", result: "部成 300 股",
                      occurredAt: todayAt(14, 52, 30)),
            ActionLog(id: UUID(), accountID: main.id, module: .order,
                      content: "卖出 宁德时代 100 股 · 限价 203.00", result: "已报",
                      occurredAt: todayAt(14, 51, 8)),
            ActionLog(id: UUID(), accountID: main.id, module: .cancel,
                      content: "撤回「买入 东方财富 800 股 · 15.80」", result: "成功",
                      occurredAt: todayAt(14, 30, 0)),
            ActionLog(id: UUID(), accountID: main.id, module: .fill,
                      content: "卖出 东方财富 2,000 股 · 15.60，费用 37.44", result: "已成交",
                      occurredAt: todayAt(13, 20, 44)),
            ActionLog(id: UUID(), accountID: main.id, module: .fill,
                      content: "买入 贵州茅台 200 股 · 1460.00", result: "全部成交",
                      occurredAt: todayAt(9, 35, 2)),
            ActionLog(id: UUID(), accountID: da.id, module: .account,
                      content: "新建账户「打板账户」，初始资金 200,000", result: "成功",
                      occurredAt: todayAt(9, 30, 0)),
            ActionLog(id: UUID(), accountID: di.id, module: .alert,
                      content: "箱体二次探底提醒触发：保利联合 8.40（未破前低）", result: "已触发",
                      occurredAt: todayAt(10, 15, 0))
        ])

        // ---- 条件单（metaID 反查不到则跳过该条，绝不写 metaID = 0）----
        let seedNow = Date()
        var seedConds: [SimCondOrder] = []

        // 主账户 · 贵州茅台：止盈止损（OCO，长期有效）
        if let metaID = resolveMetaID(code: "600519.SH") {
            var params = SimCondParams()
            params.basePrice = 1462.30
            params.baseMode = .price
            params.takeProfitPrice = 1480.00
            params.stopLossPrice = 1420.00
            seedConds.append(SimCondOrder(id: UUID(), accountID: main.id, metaID: metaID,
                                          code: "600519.SH", name: "贵州茅台",
                                          kind: .stopLoss, params: params,
                                          directive: SimCondDirective(direction: .sell,
                                                                      priceType: .market,
                                                                      offsetTicks: 0, qty: 500),
                                          validity: .longTerm, expiresAt: nil,
                                          createdAt: seedNow, updatedAt: seedNow,
                                          status: .monitoring, runtime: SimCondRuntime(),
                                          triggeredCount: 0, triggeredAt: nil, originOrderID: nil))
        }

        // 主账户 · 宁德时代：回落卖出（当日有效，触发价 -2 档限价卖出）
        if let metaID = resolveMetaID(code: "300750.SZ") {
            var params = SimCondParams()
            params.breakoutPrice = 210.00
            params.trailPct = 3.0
            params.floorEnabled = true
            params.floorPrice = 206.00
            seedConds.append(SimCondOrder(id: UUID(), accountID: main.id, metaID: metaID,
                                          code: "300750.SZ", name: "宁德时代",
                                          kind: .trailing, params: params,
                                          directive: SimCondDirective(direction: .sell,
                                                                      priceType: .limit,
                                                                      offsetTicks: -2, qty: 100),
                                          validity: .day, expiresAt: nil,
                                          createdAt: seedNow, updatedAt: seedNow,
                                          status: .monitoring, runtime: SimCondRuntime(),
                                          triggeredCount: 0, triggeredAt: nil, originOrderID: nil))
        }

        // 打板账户 · 东方财富：网格交易（长期有效，已推进 3 档）
        if let metaID = resolveMetaID(code: "300059.SZ") {
            var params = SimCondParams()
            params.gridBase = 14.92
            params.gridUpper = 15.80
            params.gridLower = 13.50
            params.gridStepPct = 1.5
            params.gridQtyPerLevel = 300
            params.gridMultiplier = 1
            var runtime = SimCondRuntime()
            runtime.gridLevel = 3
            runtime.gridLastPrice = 14.50
            runtime.lastMessage = "已成交第 3 档"
            seedConds.append(SimCondOrder(id: UUID(), accountID: da.id, metaID: metaID,
                                          code: "300059.SZ", name: "东方财富",
                                          kind: .grid, params: params,
                                          directive: SimCondDirective(direction: .buy,
                                                                      priceType: .market,
                                                                      offsetTicks: 0, qty: 300),
                                          validity: .longTerm, expiresAt: nil,
                                          createdAt: seedNow, updatedAt: seedNow,
                                          status: .monitoring, runtime: runtime,
                                          triggeredCount: 3, triggeredAt: nil, originOrderID: nil))
        }

        // 主账户 · 东方财富：已触发的价格条件（让「已触发」分段非空）
        if let metaID = resolveMetaID(code: "300059.SZ") {
            var params = SimCondParams()
            params.compareUp = true
            params.triggerPrice = 15.60
            var runtime = SimCondRuntime()
            runtime.lastTriggerPrice = 15.60
            runtime.lastMessage = "已触发并生成委托"
            seedConds.append(SimCondOrder(id: UUID(), accountID: main.id, metaID: metaID,
                                          code: "300059.SZ", name: "东方财富",
                                          kind: .price, params: params,
                                          directive: SimCondDirective(direction: .sell,
                                                                      priceType: .market,
                                                                      offsetTicks: 0, qty: 500),
                                          validity: .day, expiresAt: nil,
                                          createdAt: todayAt(9, 46, 0), updatedAt: todayAt(14, 52, 30),
                                          status: .triggered, runtime: runtime,
                                          triggeredCount: 1, triggeredAt: todayAt(14, 52, 30),
                                          originOrderID: eastMoneyOrderID))
        }
        assignConditionalOrders(seedConds)

        selectedAccountID = main.id
        saveToDisk()
        DebugLogger.shared.log("[SimStore] seed done: accounts=\(accounts.count) positions=\(positions.count) orders=\(orders.count) fills=\(fills.count) conds=\(conditionalOrders.count)")
    }

    // MARK: - 账户

    /// 数据截止日期过滤（全局设置；nil = 最新）
    private var cutoffEnd: Date? { DataCutoffStore.shared.cutoffEndOfDay }
    private func isVisible(_ date: Date) -> Bool { DataCutoffStore.shared.isTimeVisible(date) }

    /// 账户列表（账户容器始终可见；其资金/持仓/委托等状态按截止日期过滤为历史时点状态）
    var visibleAccounts: [SimAccount] { accounts }

    /// 截止日期下可见的持仓（由当前持仓倒推截止日后的成交变化）
    var visiblePositions: [SimPosition] { positions(accountID: nil) }

    /// 截止日期下可见的成交
    var visibleFills: [SimFill] { fills.filter { isVisible($0.tradedAt) } }

    /// 截止日期变化后通知观察者重算（过滤结果依赖全局截止日）
    func notifyCutoffChanged() {
        objectWillChange.send()
    }

    var activeAccounts: [SimAccount] {
        visibleAccounts.filter { !$0.isArchived }
    }

    func account(id: UUID) -> SimAccount? {
        accounts.first { $0.id == id }
    }

    /// 截止日期下的账户可用资金：取截止日前最后一笔资金流水的 balanceAfter
    private func visibleCash(for account: SimAccount, end: Date) -> Double {
        if end < account.createdAt { return account.initialCapital }
        let all = ledger.filter { $0.accountID == account.id }
        if all.isEmpty { return account.cash }
        let visible = all.filter { $0.occurredAt <= end }
        if let last = visible.max(by: { $0.occurredAt < $1.occurredAt }) {
            return last.balanceAfter
        }
        return account.initialCapital
    }

    /// 账户展示名（nil / 全部汇总 id → "全部账户汇总"）
    func accountName(id: UUID?) -> String {
        guard let id = id, id != Self.allAccountID else { return "全部账户汇总" }
        return account(id: id)?.name ?? "全部账户汇总"
    }

    /// 新建账户：交给 Python 引擎生成 UUID、创建账户并持久化，引擎为状态权威后端。
    /// 返回新建的 SimAccount（引擎失败返回 nil）。
    func createAccount(name: String, initialCapital: Double) async -> SimAccount? {
        let displayName = name.isEmpty ? "新账户" : name
        let palette = ["#1E5FA8", "#B4282E", "#1F6E4F"]
        let badge = String(displayName.prefix(1))
        let colorHex = palette[accounts.count % palette.count]
        let now = Date()
        let iso = ISO8601DateFormatter()

        let ledgerEntry: [String: Any] = [
            "id": UUID().uuidString,
            "accountID": "",      // Python 侧会替换为新生成的 UUID
            "kind": LedgerKind.deposit.rawValue,
            "note": "新建「\(displayName)」初始资金",
            "amount": initialCapital,
            "balanceAfter": initialCapital,
            "occurredAt": iso.string(from: now),
        ]
        let logEntry: [String: Any] = [
            "id": UUID().uuidString,
            "accountID": "",      // Python 侧会替换为新生成的 UUID
            "module": ActionModule.account.rawValue,
            "content": "新建账户「\(displayName)」，初始资金 \(SimFormat.amount0(initialCapital))",
            "result": "成功",
            "occurredAt": iso.string(from: now),
        ]

        return await withCheckedContinuation { continuation in
            SimStateBridge.simStateCreateAccount(
                filePath: fileURL.path,
                name: displayName,
                badge: badge,
                colorHex: colorHex,
                initialCapital: initialCapital,
                cash: initialCapital,
                createdAt: now,
                ledgerEntry: ledgerEntry,
                logEntry: logEntry
            ) { [weak self] r in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                switch r {
                case .success(let state):
                    // 将引擎返回的完整状态应用到本地 @Published
                    self.applyLoadedState(state)
                    // 构造并返回新账户模型
                    if let newAccountDict = state["newAccount"] as? [String: Any],
                       let idStr = newAccountDict["id"] as? String,
                       let id = UUID(uuidString: idStr) {
                        let account = SimAccount(
                            id: id,
                            name: newAccountDict["name"] as? String ?? displayName,
                            badge: newAccountDict["badge"] as? String ?? badge,
                            colorHex: newAccountDict["colorHex"] as? String ?? colorHex,
                            initialCapital: newAccountDict["initialCapital"] as? Double ?? initialCapital,
                            cash: newAccountDict["cash"] as? Double ?? initialCapital,
                            createdAt: iso.date(from: newAccountDict["createdAt"] as? String ?? "") ?? now,
                            isArchived: newAccountDict["isArchived"] as? Bool ?? false
                        )
                        continuation.resume(returning: account)
                    } else {
                        continuation.resume(returning: nil)
                    }
                case .failure(let f):
                    DebugLogger.shared.log("[SimStore] createAccount：Python 引擎失败 \(f)")
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    // MARK: - 账户资料 / 生命周期（全部落盘走 saveToDisk 全量状态，避免单账户替换整表丢其他账户）

    private static func normalizeAccountName(_ raw: String, fallback: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? fallback : String(t.prefix(24))
    }

    private static func normalizeAccountBadge(_ raw: String, name: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = t.isEmpty ? name : t
        let c = String(s.prefix(1))
        return c.isEmpty ? "账" : c
    }

    private static func normalizeAccountColorHex(_ raw: String, fallback: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard t.hasPrefix("#"), t.count == 7, t.dropFirst().allSatisfy({ $0.isHexDigit }) else {
            return fallback
        }
        return t
    }

    /// 修改账户资料（名称 / 徽标单字 / 主题色）；冻结（已归档）账户不可修改。
    @discardableResult
    func updateAccountProfile(id: UUID, name: String, badge: String, colorHex: String) async -> Bool {
        guard let idx = accounts.firstIndex(where: { $0.id == id }), !accounts[idx].isArchived else {
            return false
        }
        let old = accounts[idx]
        let newName = Self.normalizeAccountName(name, fallback: old.name)
        let newBadge = Self.normalizeAccountBadge(badge, name: newName)
        let newColor = Self.normalizeAccountColorHex(colorHex, fallback: old.colorHex)
        guard newName != old.name || newBadge != old.badge || newColor != old.colorHex else {
            return true
        }
        var arr = accounts
        arr[idx].name = newName
        arr[idx].badge = newBadge
        arr[idx].colorHex = newColor
        assignAccounts(arr)
        var changed: [String] = []
        if newName != old.name { changed.append("名称→\(newName)") }
        if newBadge != old.badge { changed.append("徽标→\(newBadge)") }
        if newColor != old.colorHex { changed.append("主题色→\(newColor)") }
        appendLog(ActionLog(id: UUID(), accountID: id, module: .account,
                            content: "修改账户资料（\(changed.joined(separator: "，"))）",
                            result: "成功", occurredAt: Date()))
        saveToDisk()
        return true
    }

    /// 重命名账户（保留原接口，内部走资料修改）。
    func renameAccount(id: UUID, name: String) async {
        guard let acc = account(id: id), !acc.isArchived else { return }
        _ = await updateAccountProfile(id: id, name: name, badge: acc.badge, colorHex: acc.colorHex)
    }

    /// 冻结（归档）账户：归档后不再出现在账户卡/汇总，且不可修改；只允许恢复启用或注销。
    func archiveAccount(id: UUID) async {
        guard let idx = accounts.firstIndex(where: { $0.id == id }), !accounts[idx].isArchived else { return }
        let name = accounts[idx].name
        var arr = accounts
        arr[idx].isArchived = true
        assignAccounts(arr)
        if selectedAccountID == id {
            selectedAccountID = activeAccounts.first?.id
        }
        if case .account(let sel) = MarketChartAccountStore.shared.selection, sel == id {
            MarketChartAccountStore.shared.select(.off)
        }
        appendLog(ActionLog(id: UUID(), accountID: id, module: .account,
                            content: "冻结账户「\(name)」", result: "成功", occurredAt: Date()))
        saveToDisk()
        DebugLogger.shared.log("[SimStore] 冻结账户「\(name)」")
    }

    /// 恢复启用已冻结账户。
    func unarchiveAccount(id: UUID) async {
        guard let idx = accounts.firstIndex(where: { $0.id == id }), accounts[idx].isArchived else { return }
        let name = accounts[idx].name
        var arr = accounts
        arr[idx].isArchived = false
        assignAccounts(arr)
        appendLog(ActionLog(id: UUID(), accountID: id, module: .account,
                            content: "恢复启用账户「\(name)」", result: "成功", occurredAt: Date()))
        saveToDisk()
        DebugLogger.shared.log("[SimStore] 恢复启用账户「\(name)」")
    }

    /// 重置账户：清空持仓/委托/成交/资金流水/条件单与关联预警，可用资金恢复初始资金。
    func resetAccount(id: UUID) async {
        guard let idx = accounts.firstIndex(where: { $0.id == id }), !accounts[idx].isArchived else { return }
        let name = accounts[idx].name
        var arr = accounts
        arr[idx].cash = arr[idx].initialCapital
        assignAccounts(arr)
        let removedCondIDs = Set(conditionalOrders.filter { $0.accountID == id }.map(\.id))
        assignPositions(positions.filter { $0.accountID != id })
        assignOrders(orders.filter { $0.accountID != id })
        assignFills(fills.filter { $0.accountID != id })
        assignLedger(ledger.filter { $0.accountID != id })
        assignConditionalOrders(conditionalOrders.filter { $0.accountID != id })
        if !removedCondIDs.isEmpty {
            assignAlertRecords(alertRecords.filter { rec in
                guard let cid = rec.condID else { return true }
                return !removedCondIDs.contains(cid)
            })
        }
        appendLog(ActionLog(id: UUID(), accountID: id, module: .account,
                            content: "重置账户「\(name)」：清空持仓/委托/成交/流水/条件单，可用资金恢复初始资金",
                            result: "成功", occurredAt: Date()))
        saveToDisk()
        DebugLogger.shared.log("[SimStore] 重置账户「\(name)」")
    }

    /// 注销账户（永久删除，不留痕迹）：删除账户及全部模拟数据、操作日志、关联交割单，
    /// 并清理行情页 K 线买卖点账户筛选引用。
    @discardableResult
    func deleteAccount(id: UUID) async -> Bool {
        guard let target = account(id: id) else { return false }
        let name = target.name
        let removedCondIDs = Set(conditionalOrders.filter { $0.accountID == id }.map(\.id))
        assignAccounts(accounts.filter { $0.id != id })
        assignPositions(positions.filter { $0.accountID != id })
        assignOrders(orders.filter { $0.accountID != id })
        assignFills(fills.filter { $0.accountID != id })
        assignLedger(ledger.filter { $0.accountID != id })
        assignLogs(logs.filter { $0.accountID != id })
        assignConditionalOrders(conditionalOrders.filter { $0.accountID != id })
        if !removedCondIDs.isEmpty {
            assignAlertRecords(alertRecords.filter { rec in
                guard let cid = rec.condID else { return true }
                return !removedCondIDs.contains(cid)
            })
        }
        if selectedAccountID == id {
            selectedAccountID = activeAccounts.first?.id
        }
        if case .account(let sel) = MarketChartAccountStore.shared.selection, sel == id {
            MarketChartAccountStore.shared.select(.off)
        }
        StatementStore.shared.deleteFills(forAccountID: id)
        saveToDisk()
        DebugLogger.shared.log("[SimStore] 注销账户「\(name)」：已删除账户及全部关联数据")
        return true
    }

    /// 模拟银证转账转入（入金）：交给 Python 引擎计算新余额并持久化。
    /// 冻结（归档）账户不可转账；返回是否成功。
    @discardableResult
    func deposit(accountID: UUID, amount: Double) async -> Bool {
        guard amount.isFinite, amount > 0,
              let idx = accounts.firstIndex(where: { $0.id == accountID }),
              !accounts[idx].isArchived else {
            DebugLogger.shared.log("[SimStore] deposit：账户不存在/已冻结或金额非法 \(accountID), \(amount)")
            return false
        }
        let now = Date()
        let ledgerEntry: [String: Any] = [
            "id": UUID().uuidString,
            "accountID": accountID.uuidString,
            "kind": LedgerKind.deposit.rawValue,
            "note": "模拟银证转账转入",
            "amount": amount,
            "balanceAfter": accounts[idx].cash + amount,
            "occurredAt": ISO8601DateFormatter().string(from: now),
        ]
        let logEntry: [String: Any] = [
            "id": UUID().uuidString,
            "accountID": accountID.uuidString,
            "module": ActionModule.cash.rawValue,
            "content": "模拟银证转账转入 \(SimFormat.amount(amount))",
            "result": "成功",
            "occurredAt": ISO8601DateFormatter().string(from: now),
        ]
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            SimStateBridge.simStateDeposit(
                filePath: fileURL.path,
                accountID: accountID,
                amount: amount,
                note: "模拟银证转账转入",
                ledgerEntry: ledgerEntry,
                logEntry: logEntry
            ) { [weak self] r in
                guard let self else {
                    continuation.resume(returning: false)
                    return
                }
                switch r {
                case .success(let state):
                    self.applyLoadedState(state)
                    continuation.resume(returning: true)
                case .failure(let f):
                    DebugLogger.shared.log("[SimStore] deposit：Python 引擎失败 \(f)")
                    continuation.resume(returning: false)
                }
            }
        }
    }

    /// 模拟银证转账转出（出金）：受可用资金限制并持久化；冻结账户不可转账。
    @discardableResult
    func withdraw(accountID: UUID, amount: Double) async -> Bool {
        guard amount.isFinite, amount > 0,
              let idx = accounts.firstIndex(where: { $0.id == accountID }),
              !accounts[idx].isArchived else {
            DebugLogger.shared.log("[SimStore] withdraw：账户不存在/已冻结或金额非法 \(accountID), \(amount)")
            return false
        }
        let currentCash = accounts[idx].cash
        guard amount <= currentCash + 0.000001 else {
            DebugLogger.shared.log("[SimStore] withdraw：转出金额超过可用资金 \(accountID) amount=\(amount) cash=\(currentCash)")
            return false
        }
        let real = min(amount, currentCash)
        let now = Date()
        let ledgerEntry: [String: Any] = [
            "id": UUID().uuidString,
            "accountID": accountID.uuidString,
            "kind": LedgerKind.withdraw.rawValue,
            "note": "模拟银证转账转出",
            "amount": -real,
            "balanceAfter": currentCash - real,
            "occurredAt": ISO8601DateFormatter().string(from: now),
        ]
        let logEntry: [String: Any] = [
            "id": UUID().uuidString,
            "accountID": accountID.uuidString,
            "module": ActionModule.cash.rawValue,
            "content": "模拟银证转账转出 \(SimFormat.amount(real))",
            "result": "成功",
            "occurredAt": ISO8601DateFormatter().string(from: now),
        ]
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            SimStateBridge.simStateWithdraw(
                filePath: fileURL.path,
                accountID: accountID,
                amount: real,
                note: "模拟银证转账转出",
                ledgerEntry: ledgerEntry,
                logEntry: logEntry
            ) { [weak self] r in
                guard let self else {
                    continuation.resume(returning: false)
                    return
                }
                switch r {
                case .success(let state):
                    self.applyLoadedState(state)
                    continuation.resume(returning: true)
                case .failure(let f):
                    DebugLogger.shared.log("[SimStore] withdraw：Python 引擎失败 \(f)")
                    continuation.resume(returning: false)
                }
            }
        }
    }

    // MARK: - 交易：下单

    @discardableResult
    func submit(_ draft: SimOrderDraft) async -> Result<SimOrder, SimOrderRejection> {
        guard let account = account(id: draft.accountID) else {
            return .failure(.emptyAccount)
        }
        let pos = position(accountID: draft.accountID, metaID: draft.metaID)
        // 阶段 C：异步行情快照，优先 Python 引擎计算；失败降级为 Swift 现状
        let lastPrice = await withCheckedContinuation { (cont: CheckedContinuation<Double?, Never>) in
            SimQuoteCenter.lastPriceAsync(metaID: draft.metaID) { cont.resume(returning: $0) }
        }
        let prevClose = await withCheckedContinuation { (cont: CheckedContinuation<Double?, Never>) in
            SimQuoteCenter.prevCloseAsync(metaID: draft.metaID) { cont.resume(returning: $0) }
        }

        // 下单执行全部下沉到 Python 引擎（submit_order op）：
        // 校验 → 交易时段判断 → 订单创建 → 成交/持仓/资金/流水推进。
        // Swift 仅负责将引擎返回的结果应用到 @Published 属性，不包含任何下单业务逻辑。
        let tz = TimeZone.current.secondsFromGMT()
        do {
            let result = try await SimRulesBridge.submitOrder(
                draft: draft, account: account, position: pos,
                lastPrice: lastPrice, prevClose: prevClose, now: Date(),
                tzOffsetSeconds: tz,
                fills: fills, orders: orders)

            // 校验失败 → 不写任何数据
            if let rejection = result.rejection {
                return .failure(rejection)
            }

            guard let order = result.order else {
                DebugLogger.shared.log("[SimStore] submit：引擎返回空订单且无拒绝原因")
                return .failure(.engineUnavailable)
            }

            // 应用引擎返回的结果到 @Published 属性
            if !result.fills.isEmpty {
                assignFills(fills + result.fills)
            }
            if let cashChange = result.cashChange,
               let newCash = cashChange["cash"] as? Double {
                applyCashChangePython(accountID: draft.accountID, newCash: newCash)
            }
            if let posChange = result.positionChange {
                applyPositionChangePython(posChange)
            }
            if let ledgerDict = result.ledgerEntry {
                appendLedgerFromDict(ledgerDict)
            }
            if let logDict = result.logEntry {
                appendLogFromDict(logDict)
            }

            assignOrders(orders + [order])
            saveToDisk()
            return .success(order)
        } catch {
            DebugLogger.shared.log("[SimStore] submit：引擎不可用 \(error)")
            return .failure(.engineUnavailable)
        }
    }

    // 应用 Python 引擎返回的持仓变更。
    func applyPositionChangePython(_ dict: [String: Any]) {
            guard let accountID = dict["accountID"] as? UUID,
                  let metaID = dict["metaID"] as? Int,
                  let code = dict["code"] as? String,
                  let name = dict["name"] as? String,
                  let qty = dict["qty"] as? Int,
                  let availableQty = dict["availableQty"] as? Int,
                  let costPrice = dict["costPrice"] as? Double,
                  let openedAt = dict["openedAt"] as? Date,
                  let removed = dict["removed"] as? Bool else { return }

            if removed {
                assignPositions(positions.filter { !($0.accountID == accountID && $0.metaID == metaID) })
            } else if let idx = positions.firstIndex(where: {
                $0.accountID == accountID && $0.metaID == metaID
            }) {
                var arr = positions
                arr[idx] = SimPosition(id: UUID(), accountID: accountID, metaID: metaID,
                                       code: code, name: name, qty: qty,
                                       availableQty: availableQty, costPrice: costPrice,
                                       openedAt: openedAt)
                assignPositions(arr)
            } else {
                assignPositions(positions + [SimPosition(id: UUID(), accountID: accountID,
                                                         metaID: metaID, code: code, name: name,
                                                         qty: qty, availableQty: availableQty,
                                                         costPrice: costPrice, openedAt: openedAt)])
            }
        }

        // 应用 Python 引擎返回的资金变更。
        func applyCashChangePython(accountID: UUID, newCash: Double) {
            guard let idx = accounts.firstIndex(where: { $0.id == accountID }) else { return }
            var arr = accounts
            arr[idx].cash = newCash
            assignAccounts(arr)
        }

        // 从字典构造 LedgerEntry 并追加。
        func appendLedgerFromDict(_ dict: [String: Any]) {
            guard let id = dict["id"] as? UUID,
                  let accountID = dict["accountID"] as? UUID,
                  let kindStr = dict["kind"] as? String,
                  let kind = LedgerKind(rawValue: kindStr),
                  let note = dict["note"] as? String,
                  let amount = dict["amount"] as? Double,
                  let balanceAfter = dict["balanceAfter"] as? Double,
                  let occurredAt = dict["occurredAt"] as? Date else { return }
            appendLedger(LedgerEntry(id: id, accountID: accountID, kind: kind, note: note,
                                     amount: amount, balanceAfter: balanceAfter,
                                     occurredAt: occurredAt))
        }

        // 从字典构造 ActionLog 并追加。
        func appendLogFromDict(_ dict: [String: Any]) {
            guard let id = dict["id"] as? UUID,
                  let accountID = dict["accountID"] as? UUID,
                  let moduleStr = dict["module"] as? String,
                  let module = ActionModule(rawValue: moduleStr),
                  let content = dict["content"] as? String,
                  let result = dict["result"] as? String,
                  let occurredAt = dict["occurredAt"] as? Date else { return }
            appendLog(ActionLog(id: id, accountID: accountID, module: module,
                                content: content, result: result, occurredAt: occurredAt))
        }

    /// 买入：加权成本 + 加仓（可卖不变，T+1）；卖出：减仓并同步扣减可卖，清零则移除
    private func applyPositionChange(draft: SimOrderDraft, execPrice: Double,
                                     amount: Double, at date: Date) {
        if let idx = positions.firstIndex(where: {
            $0.accountID == draft.accountID && $0.metaID == draft.metaID
        }) {
            var arr = positions
            if draft.direction.isBuy {
                let newQty = arr[idx].qty + draft.qty
                let oldCost = arr[idx].costPrice
                let oldQty = arr[idx].qty
                arr[idx].qty = newQty
                arr[idx].costPrice = newQty > 0
                    ? (Double(oldQty) * oldCost + amount) / Double(newQty)
                    : oldCost
            } else {
                arr[idx].qty -= draft.qty
                arr[idx].availableQty -= draft.qty
            }
            if arr[idx].qty <= 0 {
                arr.remove(at: idx)
            }
            assignPositions(arr)
        } else if draft.direction.isBuy {
            assignPositions(positions + [SimPosition(id: UUID(), accountID: draft.accountID,
                                                     metaID: draft.metaID, code: draft.code,
                                                     name: draft.name, qty: draft.qty,
                                                     availableQty: 0, costPrice: execPrice,
                                                     openedAt: date)])
        }
    }

    /// 买入：cash -= 金额 + 费用；卖出：cash += 金额 - 费用。返回变动后可用资金
    private func applyCashChange(accountID: UUID, direction: SimOrderDirection,
                                 amount: Double, fee: Double) -> Double {
        guard let idx = accounts.firstIndex(where: { $0.id == accountID }) else { return 0 }
        var arr = accounts
        arr[idx].cash += direction.isBuy ? -(amount + fee) : (amount - fee)
        assignAccounts(arr)
        return arr[idx].cash
    }

    /// 成交编号：yyyyMMdd- 三位当日序号（按当日已有成交数 + 1）
    private func makeContractNo(at date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd"
        let day = fmt.string(from: date)
        let prefix = day + "-"
        let seq = fills.filter { $0.contractNo.hasPrefix(prefix) }.count + 1
        return String(format: "%@%03d", prefix, seq)
    }

    private func orderContent(name: String, direction: SimOrderDirection, qty: Int,
                              priceType: SimPriceType, price: Double?) -> String {
        var text = "\(direction.title) \(name) \(SimFormat.shares(qty)) 股 · \(priceType.title)"
        if priceType == .limit, let price = price {
            text += " " + SimFormat.price(price)
        }
        return text
    }

    private func ledgerNote(name: String, qty: Int, direction: SimOrderDirection, fee: Double) -> String {
        if direction.isBuy {
            return "买入成交 \(name) \(SimFormat.shares(qty)) 股（含费）"
        }
        return "卖出成交 \(name) \(SimFormat.shares(qty)) 股（扣费 \(SimFormat.amount(fee))）"
    }

    // MARK: - 交易：撤单 / 改价 / 一键操作

    /// 撤单：交给 Python 引擎持久化 orders 字段变更。
    func cancelOrder(id: UUID) async {
        guard let idx = orders.firstIndex(where: { $0.id == id }) else { return }
        guard orders[idx].status.isActive else { return }
        let now = Date()
        var target = orders[idx]
        target.status = .cancelled
        target.updatedAt = now
        var arr = orders
        arr[idx] = target
        assignOrders(arr)
        appendLog(ActionLog(id: UUID(), accountID: target.accountID, module: .cancel,
                            content: cancelContent(target), result: "成功", occurredAt: now))
        // 增量同步 orders + logs 到 Python 引擎
        await syncOrdersAndLogs(orders: arr, logs: logs, accountID: target.accountID, now: now)
    }

    /// 改价：交给 Python 引擎持久化 orders 字段变更。
    func amendOrderPrice(id: UUID, newPrice: Double) async {
        guard let idx = orders.firstIndex(where: { $0.id == id }) else { return }
        guard orders[idx].status.isActive else { return }
        let now = Date()
        var target = orders[idx]
        let oldText = target.price.map { SimFormat.price($0) } ?? "市价"
        target.price = newPrice
        target.priceType = .limit
        target.updatedAt = now
        var arr = orders
        arr[idx] = target
        assignOrders(arr)
        appendLog(ActionLog(id: UUID(), accountID: target.accountID, module: .amend,
                            content: "委托价格 \(oldText) → \(SimFormat.price(newPrice))",
                            result: "成功", occurredAt: now))
        // 增量同步 orders + logs 到 Python 引擎
        await syncOrdersAndLogs(orders: arr, logs: logs, accountID: target.accountID, now: now)
    }

    /// 批量撤单（nil = 全部账户），返回撤单笔数。
    @discardableResult
    func cancelAll(accountID: UUID?) async -> Int {
        let targets = orders.filter {
            $0.status.isActive && matches(accountID, $0.accountID)
        }
        guard !targets.isEmpty else { return 0 }
        let now = Date()
        let ids = Set(targets.map { $0.id })
        var arr = orders
        for i in arr.indices where ids.contains(arr[i].id) {
            arr[i].status = .cancelled
            arr[i].updatedAt = now
        }
        assignOrders(arr)
        var newLogs = logs
        for t in targets {
            newLogs.append(ActionLog(id: UUID(), accountID: t.accountID, module: .cancel,
                                     content: cancelContent(t), result: "成功", occurredAt: now))
        }
        assignLogs(newLogs)
        // 增量同步 orders + logs 到 Python 引擎
        await syncOrdersAndLogs(orders: arr, logs: newLogs, accountID: nil, now: now)
        return targets.count
    }

    /// 增量同步 orders + logs 到 Python 引擎（sim_state_apply）。
    private func syncOrdersAndLogs(orders: [SimOrder], logs: [ActionLog],
                                   accountID: UUID?, now: Date) async {
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            var changes: [String: Any] = [:]
            var merge: [String: String] = [:]
            let ordData = try encoder.encode(orders)
            if let ordJSON = try JSONSerialization.jsonObject(with: ordData) as? [[String: Any]] {
                changes["orders"] = ordJSON
                merge["orders"] = "replace"
            }
            let logData = try encoder.encode(logs)
            if let logJSON = try JSONSerialization.jsonObject(with: logData) as? [[String: Any]] {
                changes["logs"] = logJSON
                merge["logs"] = "replace"
            }
            SimStateBridge.simStateApply(
                filePath: fileURL.path,
                changes: changes,
                merge: merge
            ) { [weak self] r in
                guard let self else { return }
                if case .success(let state) = r {
                    if let rev = state["revision"] as? Int {
                        self.revision = rev
                    }
                } else if case .failure(let f) = r {
                    DebugLogger.shared.log("[SimStore] syncOrdersAndLogs：Python 引擎失败 \(f)")
                    // 降级到本地文件
                    self.saveToDisk()
                }
            }
        } catch {
            DebugLogger.shared.log("[SimStore] syncOrdersAndLogs 编码失败 \(error)")
            saveToDisk()
        }
    }

    /// 一键平仓：按可卖数量生成一笔市价卖出委托，返回生成笔数（0 或 1）
    @discardableResult
    func closeAll(accountID: UUID, metaID: Int) async -> Int {
        guard let pos = position(accountID: accountID, metaID: metaID) else { return 0 }
        // 可卖数量（C 组 `trade_calc.sellableQty`，含 T+1）；引擎未就绪 → 无法平仓（返回 0）
        let qty: Int
        do {
            qty = try await SimRulesBridge.tradeSellableQty(position: pos)
        } catch {
            DebugLogger.shared.log("[SimStore] closeAll：引擎不可用（可卖数量）\(error)")
            return 0
        }
        guard qty > 0 else {
            appendLog(ActionLog(id: UUID(), accountID: accountID, module: .order,
                                content: "一键平仓 \(pos.name)", result: "无可卖数量",
                                occurredAt: Date()))
            saveToDisk()
            return 0
        }
        let draft = SimOrderDraft(accountID: accountID, metaID: metaID, code: pos.code,
                                  name: pos.name, direction: .sell, priceType: .market,
                                  price: nil, qty: qty)
        switch await submit(draft) {
        case .success:
            return 1
        case .failure:
            return 0
        }
    }

    private func cancelContent(_ order: SimOrder) -> String {
        let priceText = order.priceType == .limit
            ? (order.price.map { SimFormat.price($0) } ?? "限价")
            : "市价"
        return "撤回「\(order.direction.title) \(order.name) \(SimFormat.shares(order.qty)) 股 · \(priceText)」"
    }

    // MARK: - T+1 日切

    /// 跨日刷新可卖数量：与上次刷新日期不同则把所有 availableQty 置为 qty
    func refreshTPlus1IfNeeded() async {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        let today = fmt.string(from: Date())
        guard UserDefaults.standard.string(forKey: tPlus1Key) != today else { return }
        UserDefaults.standard.set(today, forKey: tPlus1Key)

        // 原来的「无持仓直接 return」改为条件块：行为不变，但要保证无持仓时也能跑到下面的跨日结算
        if !positions.isEmpty {
            var arr = positions
            for i in arr.indices { arr[i].availableQty = arr[i].qty }
            assignPositions(arr)
            // 增量同步 positions 到 Python 引擎
            await syncPositions(positions: arr)
        }

        // 条件单到期失效等结算改为条件单页「立即检查」手动触发（启动不再自动结算）
    }

    // MARK: - 查询（accountID == nil 表示全部账户聚合）

    /// 账户过滤：nil 或「全部汇总」id → 命中全部
    private func matches(_ filter: UUID?, _ accountID: UUID) -> Bool {
        guard let filter = filter, filter != Self.allAccountID else { return true }
        return filter == accountID
    }

    /// 截止日期下的持仓：无截止日时原样返回；有截止日时按「当前持仓 - 截止日后的成交净变化」
    /// 还原历史数量，并对已清仓标的按截止日前成交净额补回历史持仓。
    private func filteredPositions() -> [SimPosition] {
        guard let end = cutoffEnd else { return positions }
        var futureNet: [String: Int] = [:]
        for f in fills where f.tradedAt > end {
            let k = "\(f.accountID.uuidString)-\(f.metaID)"
            futureNet[k, default: 0] += (f.direction == .buy ? f.qty : -f.qty)
        }
        var result: [SimPosition] = []
        var seen = Set<String>()
        for p in positions where p.openedAt <= end {
            let k = "\(p.accountID.uuidString)-\(p.metaID)"
            let histQty = p.qty - (futureNet[k] ?? 0)
            if histQty > 0 {
                var q = p
                q.qty = histQty
                q.availableQty = histQty
                result.append(q)
                seen.insert(k)
            }
        }
        let cal = Calendar.current
        let endDayStart = cal.startOfDay(for: end)
        var state: [String: (qty: Int, first: Date, buyAmount: Double, buyToday: Int, sample: SimFill)] = [:]
        for f in fills.sorted(by: { $0.tradedAt < $1.tradedAt }) where f.tradedAt <= end {
            let k = "\(f.accountID.uuidString)-\(f.metaID)"
            if seen.contains(k) { continue }
            var st = state[k] ?? (0, f.tradedAt, 0, 0, f)
            if f.direction == .buy {
                st.qty += f.qty
                st.buyAmount += f.amount + f.fee
                if cal.isDate(f.tradedAt, inSameDayAs: endDayStart) { st.buyToday += f.qty }
            } else {
                st.qty -= f.qty
            }
            st.sample = f
            state[k] = st
        }
        for (_, st) in state where st.qty > 0 {
            let f = st.sample
            let cost = st.qty > 0 ? max(0, st.buyAmount / Double(max(1, st.qty))) : f.price
            result.append(SimPosition(id: f.id, accountID: f.accountID, metaID: f.metaID,
                                      code: f.code, name: f.name, qty: st.qty,
                                      availableQty: max(0, st.qty - st.buyToday),
                                      costPrice: cost, openedAt: st.first))
        }
        return result
    }

    func positions(accountID: UUID?) -> [SimPosition] {
        let source = filteredPositions()
        guard let filter = accountID, filter != Self.allAccountID else { return source }
        return source.filter { $0.accountID == filter }
    }

    func position(accountID: UUID, metaID: Int) -> SimPosition? {
        positions(accountID: accountID).first { $0.metaID == metaID }
    }

    func orders(accountID: UUID?) -> [SimOrder] {
        orders.filter { matches(accountID, $0.accountID) && isVisible($0.createdAt) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func activeOrders(accountID: UUID?) -> [SimOrder] {
        orders.filter { $0.status.isActive && matches(accountID, $0.accountID) && isVisible($0.createdAt) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func fills(accountID: UUID?) -> [SimFill] {
        fills.filter { matches(accountID, $0.accountID) && isVisible($0.tradedAt) }
            .sorted { $0.tradedAt > $1.tradedAt }
    }

    func ledgerEntries(accountID: UUID?) -> [LedgerEntry] {
        ledger.filter { matches(accountID, $0.accountID) && isVisible($0.occurredAt) }
            .sorted { $0.occurredAt > $1.occurredAt }
    }

    func actionLogs(accountID: UUID?) -> [ActionLog] {
        let result: [ActionLog]
        if let filter = accountID, filter != Self.allAccountID {
            result = logs.filter { $0.accountID == filter && isVisible($0.occurredAt) }
        } else {
            result = logs.filter { isVisible($0.occurredAt) }
        }
        return result.sorted { $0.occurredAt > $1.occurredAt }
    }

    func order(id: UUID) -> SimOrder? {
        orders(accountID: nil).first { $0.id == id }
    }

    // MARK: - 条件单（查询与写入口；落盘在方法内部完成，与 createAccount / deposit 风格一致）

    /// 条件单列表（accountID == nil 表示全部账户聚合），按创建时间倒序；截止日后的未来条件单隐藏
    func condOrders(accountID: UUID?) -> [SimCondOrder] {
        conditionalOrders.filter { matches(accountID, $0.accountID) && isVisible($0.createdAt) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func condOrder(id: UUID) -> SimCondOrder? {
        condOrders(accountID: nil).first { $0.id == id }
    }

    /// 按分段过滤（监控中 / 已触发含已完成 / 已失效含撤销·过期·被拒）
    func condOrders(accountID: UUID?, segment: SimCondSegment) -> [SimCondOrder] {
        condOrders(accountID: accountID).filter { $0.segment == segment }
    }

    /// 三段计数（监控中 / 已触发 / 已失效）
    func condCounts(accountID: UUID?) -> (monitoring: Int, triggered: Int, invalid: Int) {
        let list = condOrders(accountID: accountID)
        let monitoring = list.reduce(0) { $0 + ($1.segment == .monitoring ? 1 : 0) }
        let triggered = list.reduce(0) { $0 + ($1.segment == .triggered ? 1 : 0) }
        return (monitoring, triggered, list.count - monitoring - triggered)
    }

    /// 新增或整体替换（调用方传入完整 SimCondOrder，引擎维护的字段不做级别合并），并刷新 updatedAt
    func upsertCondOrder(_ order: SimCondOrder) async {
        var target = order
        target.updatedAt = Date()
        var arr = conditionalOrders
        if let idx = arr.firstIndex(where: { $0.id == target.id }) {
            guard arr[idx] != target else { return }
            arr[idx] = target
        } else {
            arr.append(target)
        }
        assignConditionalOrders(arr)
        // 增量同步 conditionalOrders + logs 到 Python 引擎（不再走 saveToDisk 全量）
        await syncConditionalOrdersAndLogs(condOrders: arr, logs: logs)
    }

    /// 批量新增/整体替换条件单：合并后只落盘一次；返回实际写入条数
    ///
    /// 合并口径与 `upsertCondOrder` 一致（同 id 替换、否则 append；替换时刷新 updatedAt；
    /// 值未变的条目不计入写入也不落盘），但只做一次 `assignConditionalOrders` + 一次
    /// `saveToDisk`，并按受影响账户各追加一条操作日志（严格按入参首次出现顺序）。
    /// 空数组直接返回 0，不做任何写盘。
    @discardableResult
    func upsertCondOrders(_ orders: [SimCondOrder]) async -> Int {
        guard !orders.isEmpty else { return 0 }

        let now = Date()
        var arr = conditionalOrders
        var affected: [UUID] = []              // 受影响账户（保序、去重）
        var countByAccount: [UUID: Int] = [:]

        for order in orders {
            var target = order
            target.updatedAt = now
            if let idx = arr.firstIndex(where: { $0.id == target.id }) {
                guard arr[idx] != target else { continue }   // 值未变不写
                arr[idx] = target
            } else {
                arr.append(target)
            }
            if countByAccount[target.accountID] == nil { affected.append(target.accountID) }
            countByAccount[target.accountID, default: 0] += 1
        }

        // 无实质变化：不赋值、不落盘、不写日志（与单条接口的早退一致）
        guard !affected.isEmpty else { return 0 }

        assignConditionalOrders(arr)
        for accountID in affected {
            appendLog(ActionLog(id: UUID(), accountID: accountID, module: .condition,
                                content: "策略生成条件单 \(countByAccount[accountID] ?? 0) 条",
                                result: "已创建", occurredAt: now, condID: nil))
        }
        // 增量同步 conditionalOrders + logs 到 Python 引擎
        await syncConditionalOrdersAndLogs(condOrders: arr, logs: logs)
        return countByAccount.values.reduce(0, +)
    }

    /// 撤销条件单（仅「监控中」可撤）：交给 Python 引擎持久化。
    func cancelCondOrder(id: UUID) async {
        guard let idx = conditionalOrders.firstIndex(where: { $0.id == id }) else { return }
        guard conditionalOrders[idx].status == .monitoring else { return }
        var arr = conditionalOrders
        let now = Date()
        arr[idx].status = .cancelled
        arr[idx].updatedAt = now
        arr[idx].runtime.lastMessage = "用户撤销"
        assignConditionalOrders(arr)
        appendLog(ActionLog(id: UUID(), accountID: arr[idx].accountID, module: .condition,
                            content: "撤销条件单 \(arr[idx].name) · \(arr[idx].kind.title)",
                            result: arr[idx].status.title, occurredAt: now,
                            condID: arr[idx].id))
        // 增量同步 conditionalOrders + logs 到 Python 引擎
        await syncConditionalOrdersAndLogs(condOrders: arr, logs: logs)
    }

    func deleteCondOrder(id: UUID) async {
        guard conditionalOrders.contains(where: { $0.id == id }) else { return }
        assignConditionalOrders(conditionalOrders.filter { $0.id != id })
        // 增量同步 conditionalOrders 到 Python 引擎
        await syncConditionalOrdersAndLogs(condOrders: conditionalOrders, logs: logs)
    }

    /// 创建一条「仅提醒」预警条件单（薄封装，供自选 / 行情页的长按面板与批量预警复用）：
    /// 装配 `alertOnly = true` 的价格条件单 → 建单校验走引擎（`cond_validate_create`；
    /// alertOnly 自动放行数量与可卖持仓）→ `upsertCondOrder` 落盘。
    /// 引擎未就绪 / 异常 → 显式降级 `.engineUnavailable`（§9.10：不静默用 Swift 兜底，不落盘）。
    /// 不复制编辑器表单逻辑；表单仍归 SimCondEditorView 所有。
    @discardableResult
    func createAlertOrder(accountID: UUID, metaID: Int, code: String, name: String,
                          compareUp: Bool, triggerPrice: Double) async -> Result<SimCondOrder, SimCondRejection> {
        guard triggerPrice > 0 else { return .failure(.missingParam("触发价")) }
        guard let account = account(id: accountID) else { return .failure(.accountUnavailable) }

        let now = Date()
        var params = SimCondParams()
        params.compareUp = compareUp
        params.triggerPrice = triggerPrice
        let directive = SimCondDirective(direction: .sell, priceType: .market,
                                         offsetTicks: 0, qty: 0, alertOnly: true)
        let order = SimCondOrder(id: UUID(), accountID: accountID, metaID: metaID,
                                 code: code, name: name, kind: .price, params: params,
                                 directive: directive, validity: .longTerm, expiresAt: nil,
                                 createdAt: now, updatedAt: now, status: .monitoring,
                                 runtime: SimCondRuntime(), triggeredCount: 0,
                                 triggeredAt: nil, originOrderID: nil)

        // 建单校验前按需准备该标的快照字段（含 MA 等长历史字段）
        await MarketRowCache.shared.prepareConditionSnapshots(for: [metaID])
        let snapshot = SimCondSnapshotCenter.snapshot(for: order)
        do {
            if let rejection = try await SimRulesBridge.validateCondCreate(
                order: order, account: account,
                position: position(accountID: accountID, metaID: metaID),
                snapshot: snapshot) {
                return .failure(rejection)
            }
        } catch {
            DebugLogger.shared.log("[SimStore] createAlertOrder：引擎不可用（建单校验）\(error)")
            return .failure(.engineUnavailable)
        }
        await upsertCondOrder(order)
        return .success(order)
    }

    // MARK: - 预警记录（条件单「仅提醒」触发写入；落盘在方法内部完成，与条件单写入口风格一致）

    /// 追加一条预警记录：写到尾部 + 落盘；超过 `alertRecordLimit` 丢最旧（保序裁剪）
    func appendAlertRecord(_ record: SimAlertRecord) async {
        var next = alertRecords
        next.append(record)
        if next.count > alertRecordLimit {
            next.removeFirst(next.count - alertRecordLimit)
        }
        assignAlertRecords(next)
        // 增量同步 alertRecords 到 Python 引擎
        await syncAlertRecords(alertRecords: next)
    }

    /// 整环结算批量追加预警记录（`cond_sweep` 出参）：一次性 append + 保序裁剪 + 一次增量同步，
    /// 避免逐条 `appendAlertRecord` 造成 N 次落盘。
    func appendAlertRecordsFromSweep(_ dicts: [[String: Any]]) async {
        var next = alertRecords
        for d in dicts {
            guard let id = SimRulesCodec.uuid(d["id"]),
                  let condID = d["condID"] as? UUID,
                  let price = d["price"] as? Double,
                  let message = d["message"] as? String,
                  let occurredAt = d["occurredAt"] as? Date else { continue }
            next.append(SimAlertRecord(id: id, condID: condID,
                                       metaID: SimRulesCodec.int(d["metaID"]) ?? 0,
                                       code: SimRulesCodec.str(d["code"]) ?? "",
                                       name: SimRulesCodec.str(d["name"]) ?? "",
                                       price: price, message: message, occurredAt: occurredAt))
        }
        if next.count > alertRecordLimit {
            next.removeFirst(next.count - alertRecordLimit)
        }
        assignAlertRecords(next)
        await syncAlertRecords(alertRecords: next)
    }

    /// 删除单条预警记录（不存在则不写不落盘）
    func deleteAlertRecord(id: UUID) async {
        let next = alertRecords.filter { $0.id != id }
        guard next.count != alertRecords.count else { return }
        assignAlertRecords(next)
        await syncAlertRecords(alertRecords: next)
    }

    /// 清空全部预警记录（本来就是空则不写不落盘）
    func clearAlertRecords() async {
        guard !alertRecords.isEmpty else { return }
        assignAlertRecords([])
        await syncAlertRecords(alertRecords: [])
    }

    /// 按触发时间倒序（预警记录页直接展示用；截止日后的记录隐藏）
    var alertRecordsSorted: [SimAlertRecord] {
        alertRecords.filter { isVisible($0.occurredAt) }
            .sorted { $0.occurredAt > $1.occurredAt }
    }

    /// 预警记录条数
    var alertRecordCount: Int { alertRecords.filter { isVisible($0.occurredAt) }.count }

    // MARK: - 汇总

    struct SimAccountSummary {
        var initialCapital: Double
        var totalAssets: Double       // cash + 持仓市值
        var cash: Double
        var marketValue: Double
        var positionPct: Double       // 0...1，市值 / 总资产
        var dayProfit: Double         // 本周盈亏：Σ 持仓 qty * (最新周线 close - 上一周 close)
        var dayProfitPct: Double
        var totalProfit: Double       // totalAssets - initialCapital
        var totalProfitPct: Double
    }

    func summary(accountID: UUID?) -> SimAccountSummary {
        let scope: [SimAccount]
        if let filter = accountID, filter != Self.allAccountID, let one = account(id: filter) {
            scope = [one]
        } else {
            scope = activeAccounts
        }
        let initialCapital = scope.reduce(0) { $0 + $1.initialCapital }
        let end = cutoffEnd
        let cash = scope.reduce(0) { sum, acc in
            sum + (end.map { visibleCash(for: acc, end: $0) } ?? acc.cash)
        }
        let scopeIDs = Set(scope.map { $0.id })

        var marketValue = 0.0
        var dayProfit = 0.0
        for p in positions(accountID: nil) where scopeIDs.contains(p.accountID) {
            let last = SimQuoteCenter.lastPrice(metaID: p.metaID)
            let prev = SimQuoteCenter.prevClose(metaID: p.metaID)
            marketValue += Double(p.qty) * (last ?? p.costPrice)
            let current = last ?? prev ?? p.costPrice
            let base = prev ?? last ?? p.costPrice
            dayProfit += Double(p.qty) * (current - base)
        }

        let totalAssets = cash + marketValue
        let positionPct = totalAssets > 0 ? marketValue / totalAssets : 0
        let prevAssets = totalAssets - dayProfit
        let dayProfitPct = prevAssets > 0 ? dayProfit / prevAssets : 0
        let totalProfit = totalAssets - initialCapital
        let totalProfitPct = initialCapital > 0 ? totalProfit / initialCapital : 0

        return SimAccountSummary(initialCapital: initialCapital,
                                 totalAssets: totalAssets,
                                 cash: cash,
                                 marketValue: marketValue,
                                 positionPct: positionPct,
                                 dayProfit: dayProfit,
                                 dayProfitPct: dayProfitPct,
                                 totalProfit: totalProfit,
                                 totalProfitPct: totalProfitPct)
    }

    struct SimPositionSnapshot {
        var lastPrice: Double
        var marketValue: Double
        var profit: Double            // (lastPrice - costPrice) * qty
        var profitPct: Double
    }

    func snapshot(for position: SimPosition) -> SimPositionSnapshot {
        let last = SimQuoteCenter.lastPrice(metaID: position.metaID) ?? position.costPrice
        let marketValue = Double(position.qty) * last
        let profit = (last - position.costPrice) * Double(position.qty)
        let profitPct = position.costPrice > 0
            ? (last - position.costPrice) / position.costPrice
            : 0
        return SimPositionSnapshot(lastPrice: last, marketValue: marketValue,
                                   profit: profit, profitPct: profitPct)
    }

    /// 近 N 日净值曲线：由资金流水按日聚合 balanceAfter（升序）；
    /// 点数不足 2 时用「初始资金 → 当前总资产」补足
    func netValueSeries(accountID: UUID?, days: Int) -> [Double] {
        let count = max(days, 1)
        let cal = Calendar.current
        let referenceDate = DataCutoffStore.shared.cutoffEndOfDay ?? Date()
        let todayStart = cal.startOfDay(for: referenceDate)
        guard let windowStart = cal.date(byAdding: .day, value: -(count - 1), to: todayStart) else {
            return fallbackSeries(accountID: accountID)
        }
        // ledgerEntries 为倒序，故同一日先遇到的即当日最后一笔
        var byDay: [Date: Double] = [:]
        for entry in ledgerEntries(accountID: accountID) {
            guard entry.occurredAt >= windowStart else { continue }
            let day = cal.startOfDay(for: entry.occurredAt)
            if byDay[day] == nil { byDay[day] = entry.balanceAfter }
        }
        var series = byDay.keys.sorted().compactMap { byDay[$0] }
        if series.count < 2 {
            series = fallbackSeries(accountID: accountID)
        }
        return series
    }

    private func fallbackSeries(accountID: UUID?) -> [Double] {
        let initial: Double
        if let filter = accountID, filter != Self.allAccountID, let one = account(id: filter) {
            initial = one.initialCapital
        } else {
            initial = activeAccounts.reduce(0) { $0 + $1.initialCapital }
        }
        return [initial, summary(accountID: accountID).totalAssets]
    }

    // MARK: - 行情预取

    /// 注册所有持仓标的到 MarketRowCache（触发行情预取）。
    /// 视图在 onAppear 调用一次，避免在 body 里调用 row(for:) 造成「视图更新期间改状态」
    func prepareQuotes() async {
        await refreshTPlus1IfNeeded()
        for p in positions {
            if let meta = SimQuoteCenter.meta(metaID: p.metaID) {
                _ = MarketRowCache.shared.row(for: meta)
            }
        }
        await MarketRowCache.shared.refreshTradingQuotes(for: positions.map(\.metaID), force: true)
        // 条件单结算改为条件单页「立即检查」手动触发，进入模拟页不再自动结算
    }

    // MARK: - 日志写入（internal：条件单引擎在另一文件中也需写日志）

    func appendLog(_ log: ActionLog) {
        assignLogs(logs + [log])
    }

    func appendLedger(_ entry: LedgerEntry) {
        assignLedger(ledger + [entry])
    }
}
