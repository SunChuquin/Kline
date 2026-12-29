//
//  DatabaseManager.swift
//  Kline
//
//  Created by 孙楚昆 on 2026/8/5.
//

import Foundation
import SQLite3
import Combine

/// SQLite 生命周期标记常量（不可变，等价于 C 的 SQLITE_TRANSIENT 宏）
/// nonisolated：数据库操作在各自串行队列上执行，需在非主线程上下文引用
nonisolated let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

class DatabaseManager: ObservableObject {
    static let shared = DatabaseManager()

    private var db: OpaquePointer?

    // 所有 sqlite 操作统一走串行队列，避免多线程并发访问同一连接导致崩溃
    private let dbQueue = DispatchQueue(label: "com.sunck.kline.db.serial")

    @Published var isLoaded = false
    @Published var metaList: [MetaItem] = []
    @Published var errorMessage: String? = nil

    /// 主库最新交易日（meta.last_date 最大值；nil = 未加载/无数据）
    var latestTradeDate: Int? {
        metaList.compactMap(\.lastDate).max()
    }

    /// 数据版本：主库整库替换 / 数据截止日期变化后自增，供行情行缓存 / 条件单 / K 线图做热刷新。
    @Published private(set) var dataVersion = 0

    /// metaList 首载重试次数与间隔（撞 WAL 恢复锁等瞬时竞争场景；含 busy_timeout 5s 兜底）
    private static let metaLoadMaxAttempts = 5
    private static let metaLoadRetryDelay: TimeInterval = 1.0

    private init() {
        dbQueue.async { [weak self] in
            self?.loadDatabase()
        }
    }

    /// 沙盒内可写数据库文件名（放在 Documents，可通过 Finder / 文件 App 单独替换更新，无需重装 App）
    static let dbFileName = "tdx.db"

    /// 主库基线日期的 UserDefaults 键（PC 生成全量 tdx.db 的近似日期，YYYYMMDD）
    private static let mainDBBaselineKey = "kline.maindb.baselineDate"

    /// 主库基线日期（YYYYMMDD；0 = 无法确定）：复权因子的时点锚，超过 3 个月应提示 PC 重新生成。
    /// 优先取 UserDefaults；未记录时回落到 tdx.db 文件**创建时间**（首次拷入沙盒的时点）并落盘。
    var mainDBBaselineDate: Int {
        let stored = UserDefaults.standard.integer(forKey: Self.mainDBBaselineKey)
        if stored > 0 { return stored }
        let attrs = try? FileManager.default.attributesOfItem(atPath: Self.writableDBPath)
        if let created = attrs?[.creationDate] as? Date {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyyMMdd"
            let v = Int(f.string(from: created)) ?? 0
            if v > 0 {
                UserDefaults.standard.set(v, forKey: Self.mainDBBaselineKey)
                DebugLogger.shared.log("[DB] 主库基线日期回落到文件创建时间：\(v)")
                return v
            }
        }
        return 0
    }

    /// 全量主库拷入沙盒（首次安装 / PC 重灌）→ 记录基线日期（增量补丁不改动基线）
    static func recordMainDBBaselineToday() {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd"
        let v = Int(f.string(from: Date())) ?? 0
        guard v > 0 else { return }
        UserDefaults.standard.set(v, forKey: mainDBBaselineKey)
        DebugLogger.shared.log("[DB] 主库基线日期记录：\(v)")
    }

    /// 内置种子数据库路径（随 App 打包）
    private var seedPath: String? {
        Bundle.main.path(forResource: "tdx", ofType: "db")
    }

    /// Documents 下可写数据库路径
    static var writableDBPath: String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent(dbFileName).path
    }

    /// 主库 K 线语义指纹：只看影响行情数据的聚合字段，忽略 `meta.name` 更新（每日名称同步）等非行情写入。
    /// 直接用 tdx.db 的 mtime/大小会因改名、SQLite 元数据落盘等触发指标缓存整库失效。
    /// 注意：必须用独立的只读连接查询，不能走 dbQueue.sync —— 主线程等待 dbQueue 时，
    /// dbQueue 上可能正跑引擎批量取数并等待 Python 回调，会造成互锁。
    func semanticKlineFingerprint() -> String {
        var handle: OpaquePointer?
        let path = Self.writableDBPath
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              let h = handle else {
            if handle != nil { sqlite3_close(handle) }
            return "db-unavailable"
        }
        defer { sqlite3_close(h) }
        sqlite3_busy_timeout(h, 2000)
        func scalar(_ sql: String) -> String {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(h, sql, -1, &statement, nil) == SQLITE_OK else { return "?" }
            guard sqlite3_step(statement) == SQLITE_ROW else { return "?" }
            if let c = sqlite3_column_text(statement, 0) {
                return String(cString: c)
            }
            return String(sqlite3_column_int64(statement, 0))
        }
        let metaCount = scalar("SELECT COUNT(*) FROM meta;")
        let maxLast = scalar("SELECT COALESCE(MAX(last_date), 0) FROM meta;")
        let sumSize = scalar("SELECT COALESCE(SUM(COALESCE(last_size, 0)), 0) FROM meta;")
        let sumFirst = scalar("SELECT COALESCE(SUM(COALESCE(first_date, 0)), 0) FROM meta;")
        let bsCount = scalar("SELECT COUNT(*) FROM build_state;")
        let bsUpdated = scalar("SELECT COALESCE(MAX(updated_at), 0) FROM build_state;")
        let bsLast = scalar("SELECT COALESCE(MAX(last_date), 0) FROM build_state;")
        return "meta=\(metaCount):\(maxLast):\(sumSize):\(sumFirst)|bs=\(bsCount):\(bsUpdated):\(bsLast)"
    }

    /// 首次启动把内置数据库复制到 Documents，之后统一从 Documents 打开，便于单独更新数据库
    private func loadDatabase() {
        guard ensureWritableDBExists() else { return }
        openDatabase()
    }

    /// 确保 Documents 下存在可写数据库（缺失时从内置副本复制）
    @discardableResult
    private func ensureWritableDBExists() -> Bool {
        let target = Self.writableDBPath
        if FileManager.default.fileExists(atPath: target) { return true }
        guard let seed = seedPath else {
            DispatchQueue.main.async { [weak self] in
                self?.errorMessage = "内置数据库文件未找到"
            }
            return false
        }
        do {
            try FileManager.default.copyItem(atPath: seed, toPath: target)
            Self.recordMainDBBaselineToday()
            return true
        } catch {
            DispatchQueue.main.async { [weak self] in
                self?.errorMessage = "初始化数据库失败：\(error.localizedDescription)"
            }
            return false
        }
    }

    private func openDatabase() {
        guard ensureWritableDBExists() else {
            DebugLogger.shared.log("[DB] ensureWritableDBExists 失败")
            return
        }
        let path = Self.writableDBPath
        let rc = sqlite3_open(path, &db)
        if rc != SQLITE_OK {
            DebugLogger.shared.log("[DB] 无法打开数据库 path=\(path)")
            DispatchQueue.main.async { [weak self] in
                self?.errorMessage = "无法打开数据库"
            }
            return
        }
        // 锁竞争时等锁而不是立刻 BUSY：TrollStore 覆盖安装会让新旧进程短暂并存
        // （实测 2026-10-10：新进程启动 0.9s 内旧进程还活着），首个读者做 WAL 恢复时
        // 可能撞上旧连接持有的锁 → prepare 一次 BUSY 就永久放弃会让 metaList 永不就绪
        sqlite3_busy_timeout(db, 5000)
        loadMetaList()
    }

    /// 读取 meta 列表（需在 dbQueue 上执行；含有限重试：TrollStore 覆盖安装时可能与旧进程短暂并存，
    /// 首个读者做 WAL 恢复可能撞锁 BUSY）。此前一次失败即静默永久放弃
    /// （errorMessage 无 UI 消费、不落日志）→ 行情/自选页永远加载中。每次失败落日志。
    private func readMetaListLocked() -> (items: [MetaItem], error: String?) {
        guard let db = self.db else { return ([], "数据库未打开") }
        let query = "SELECT id, file, code, name, type, first_date, last_date FROM meta ORDER BY id;"

        var results: [MetaItem] = []
        var succeeded = false
        var lastError = ""

        for attempt in 1...Self.metaLoadMaxAttempts {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
                let rc = sqlite3_extended_errcode(db)
                lastError = String(cString: sqlite3_errmsg(db))
                if statement != nil { sqlite3_finalize(statement) }
                DebugLogger.shared.log("[DB] metaList 查询失败（第 \(attempt)/\(Self.metaLoadMaxAttempts) 次）rc=\(rc)：\(lastError)")
                if attempt < Self.metaLoadMaxAttempts { Thread.sleep(forTimeInterval: Self.metaLoadRetryDelay) }
                continue
            }

            var stepFailed = false
            while true {
                let stepRc = sqlite3_step(statement)
                if stepRc == SQLITE_ROW {
                    let id = Int(sqlite3_column_int64(statement, 0))
                    let file = String(cString: sqlite3_column_text(statement, 1))
                    let code = String(cString: sqlite3_column_text(statement, 2))
                    let name = String(cString: sqlite3_column_text(statement, 3))
                    let type = String(cString: sqlite3_column_text(statement, 4))
                    let firstDate = sqlite3_column_type(statement, 5) == SQLITE_INTEGER ? Int(sqlite3_column_int64(statement, 5)) : nil
                    let lastDate = sqlite3_column_type(statement, 6) == SQLITE_INTEGER ? Int(sqlite3_column_int64(statement, 6)) : nil

                    results.append(MetaItem(
                        id: id,
                        file: file,
                        code: code,
                        name: name,
                        type: type,
                        firstDate: firstDate,
                        lastDate: lastDate
                    ))
                } else if stepRc == SQLITE_DONE {
                    break
                } else {
                    // step 中途 BUSY/IO 错误若不处理会静默截断 metaList → 视为失败参与重试
                    let rc = sqlite3_extended_errcode(db)
                    lastError = String(cString: sqlite3_errmsg(db))
                    stepFailed = true
                    DebugLogger.shared.log("[DB] metaList step 失败（第 \(attempt)/\(Self.metaLoadMaxAttempts) 次）rc=\(rc)：\(lastError)")
                    break
                }
            }
            sqlite3_finalize(statement)

            if !stepFailed {
                succeeded = true
                break
            }
            if attempt < Self.metaLoadMaxAttempts { Thread.sleep(forTimeInterval: Self.metaLoadRetryDelay) }
        }

        return succeeded ? (results, nil) : ([], lastError)
    }

    func loadMetaList() {
        dbQueue.async { [weak self] in
            guard let self = self else { return }
            let read = self.readMetaListLocked()
            if let lastError = read.error {
                let message = "主库 meta 查询失败：\(lastError)"
                DebugLogger.shared.log("[DB] metaList 重试耗尽，放弃：\(message)")
                DispatchQueue.main.async {
                    self.errorMessage = message
                }
                return
            }
            DispatchQueue.main.async {
                self.metaList = read.items
                self.isLoaded = true
                // 就绪时刻落日志：排障冷启动就绪时差（启动 → 主库可用）
                DebugLogger.shared.log("[DB] 主库 metaList 就绪：\(read.items.count) 只")
            }
        }
    }

    /// 主库整库替换（CNB 周更）：关闭旧连接 → 旧库备份为 `tdx.db.bak` → 换入已校验的 staged 文件 →
    /// 重新打开并重载 metaList。全部在 dbQueue 上执行，避免与 Swift/引擎读并发；
    /// 失败自动回滚旧库并重开，completion 在主线程回调（Result: 新 meta 数量 / 错误文案）。
    func replaceMainDatabase(stagedPath: String, tradeDate: Int,
                             completion: @escaping (Result<Int, String>) -> Void) {
        dbQueue.async { [weak self] in
            guard let self = self else { return }
            let fm = FileManager.default
            let target = Self.writableDBPath
            let backup = target + ".bak"
            let sidecars = ["-wal", "-shm", "-journal"]

            guard fm.fileExists(atPath: stagedPath) else {
                let msg = "待替换主库文件不存在：\(stagedPath)"
                DebugLogger.shared.log("[DB] \(msg)")
                DispatchQueue.main.async { completion(.failure(msg)) }
                return
            }

            // 1) 关闭旧连接并清理可能存在的 sidecar（旧库只读，理论上无 WAL；清掉更稳妥）
            if self.db != nil {
                sqlite3_close(self.db)
                self.db = nil
            }
            for suffix in sidecars {
                try? fm.removeItem(atPath: target + suffix)
                try? fm.removeItem(atPath: backup + suffix)
            }

            // 2) 旧库 → 备份（同目录 rename，不额外占空间）；staged → 目标
            do {
                if fm.fileExists(atPath: backup) {
                    try fm.removeItem(atPath: backup)
                }
                if fm.fileExists(atPath: target) {
                    try fm.moveItem(atPath: target, toPath: backup)
                }
                do {
                    try fm.moveItem(atPath: stagedPath, toPath: target)
                } catch {
                    // 跨卷等极端情况：退回拷贝后再删 staged
                    try fm.copyItem(atPath: stagedPath, toPath: target)
                    try? fm.removeItem(atPath: stagedPath)
                }
            } catch {
                if !fm.fileExists(atPath: target), fm.fileExists(atPath: backup) {
                    try? fm.moveItem(atPath: backup, toPath: target)
                }
                self.openDatabase()
                let msg = "替换主库失败：\(error.localizedDescription)"
                DebugLogger.shared.log("[DB] \(msg)（已尝试恢复旧库）")
                DispatchQueue.main.async { completion(.failure(msg)) }
                return
            }

            // 3) 重开并读取 meta（失败则回滚到旧库）
            let rc = sqlite3_open(target, &self.db)
            if rc != SQLITE_OK || self.db == nil {
                if self.db != nil { sqlite3_close(self.db); self.db = nil }
                try? fm.removeItem(atPath: target)
                if fm.fileExists(atPath: backup) {
                    try? fm.moveItem(atPath: backup, toPath: target)
                }
                self.openDatabase()
                let msg = "替换后无法打开主库 rc=\(rc)"
                DebugLogger.shared.log("[DB] \(msg)（已回滚旧库）")
                DispatchQueue.main.async { completion(.failure(msg)) }
                return
            }
            sqlite3_busy_timeout(self.db, 5000)
            let read = self.readMetaListLocked()
            if let lastError = read.error {
                sqlite3_close(self.db)
                self.db = nil
                try? fm.removeItem(atPath: target)
                if fm.fileExists(atPath: backup) {
                    try? fm.moveItem(atPath: backup, toPath: target)
                }
                self.openDatabase()
                let msg = "新主库 meta 读取失败：\(lastError)（已回滚旧库）"
                DebugLogger.shared.log("[DB] \(msg)")
                DispatchQueue.main.async { completion(.failure(msg)) }
                return
            }
            let count = read.items.count
            DispatchQueue.main.async {
                UserDefaults.standard.set(tradeDate, forKey: Self.mainDBBaselineKey)
                self.metaList = read.items
                self.isLoaded = true
                self.errorMessage = nil
                DebugLogger.shared.log("[DB] 主库已替换：trade_date=\(tradeDate) · metaList=\(count) 只 · 旧库备份=tdx.db.bak")
                completion(.success(count))
            }
        }
    }

    /// 主库整库替换后通知全 App 刷新（由替换完成后的主线程流程调用，确保 metaID 重锚/Store 重载先完成）
    func notifyMainDBContentChanged() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.notifyMainDBContentChanged() }
            return
        }
        guard isLoaded else { return }
        dataVersion += 1
        ChartCacheStore.shared.clearAll()
        DebugLogger.shared.log("[DB] dataVersion → \(dataVersion)（主库整库替换）")
    }

    /// 全局数据截止日期变化 → 通知全 App 重查 K 线（图表/行情/公式/回测/训练等统一走本类取数）
    func notifyDataCutoffChanged() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.notifyDataCutoffChanged() }
            return
        }
        guard isLoaded else { return }
        dataVersion += 1
        // 仅清内存 LRU：磁盘指标缓存是全量口径（CNB 下发），cutoff 只是视图截断，不应删除磁盘缓存
        // （否则个人中心「更新指标缓存」检查读不到 manifest.json 会误报红叉）
        ChartCacheStore.shared.clearMemoryOnly()
        DebugLogger.shared.log("[DB] dataVersion → \(dataVersion)（数据截止日期变化：\(DataCutoffStore.shared.cutoffDate.map(String.init) ?? "最新")）")
    }

    /// 批量更新主库 meta.name（仅传入真正变化的行；事务内逐行 UPDATE，带 file + oldName 校验防主库重排误写）。
    /// 无变更调用方不会调用此处（避免无意义写库）。成功后主线程刷新 metaList，并通知行情行缓存原地刷新名称，
    /// 不触发 dataVersion / 图表重算（名称变更不影响 K 线数值）。
    func applyMetaNameChanges(_ changes: [MetaNameChange],
                              completion: @escaping (Result<Int, String>) -> Void) {
        guard !changes.isEmpty else {
            DispatchQueue.main.async { completion(.success(0)) }
            return
        }
        dbQueue.async { [weak self] in
            guard let self = self, let db = self.db else {
                DispatchQueue.main.async { completion(.failure("主库未打开")) }
                return
            }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
                let msg = String(cString: sqlite3_errmsg(db))
                DispatchQueue.main.async { completion(.failure("开启事务失败：\(msg)")) }
                return
            }
            var stmt: OpaquePointer?
            let sql = "UPDATE meta SET name = ? WHERE id = ? AND file = ? AND name = ?;"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                let msg = String(cString: sqlite3_errmsg(db))
                sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                DispatchQueue.main.async { completion(.failure("准备更新失败：\(msg)")) }
                return
            }
            var appliedIds: [Int] = []
            var failed: String?
            for ch in changes {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, ch.newName, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(stmt, 2, Int64(ch.id))
                sqlite3_bind_text(stmt, 3, ch.file, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 4, ch.oldName, -1, SQLITE_TRANSIENT)
                if sqlite3_step(stmt) != SQLITE_DONE {
                    failed = String(cString: sqlite3_errmsg(db))
                    break
                }
                if sqlite3_changes(db) > 0 { appliedIds.append(ch.id) }
            }
            sqlite3_finalize(stmt)
            if let failed = failed {
                sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                DispatchQueue.main.async { completion(.failure("更新名称失败：\(failed)")) }
                return
            }
            if sqlite3_exec(db, "COMMIT;", nil, nil, nil) != SQLITE_OK {
                let msg = String(cString: sqlite3_errmsg(db))
                sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                DispatchQueue.main.async { completion(.failure("提交名称更新失败：\(msg)")) }
                return
            }
            let appliedSet = Set(appliedIds)
            let appliedChanges = changes.filter { appliedSet.contains($0.id) }
            DispatchQueue.main.async {
                var byId: [Int: MetaNameChange] = [:]
                for ch in appliedChanges { byId[ch.id] = ch }
                var namesForCache: [Int: String] = [:]
                var newList = self.metaList
                var memoryUpdated = 0
                for i in newList.indices {
                    let item = newList[i]
                    if let ch = byId[item.id], item.file == ch.file, item.name == ch.oldName {
                        newList[i] = MetaItem(id: item.id, file: item.file, code: item.code,
                                              name: ch.newName, type: item.type,
                                              firstDate: item.firstDate, lastDate: item.lastDate)
                        namesForCache[item.id] = ch.newName
                        memoryUpdated += 1
                    }
                }
                if memoryUpdated > 0 {
                    self.metaList = newList
                    MarketRowCache.shared.applyMetaNameUpdates(namesForCache)
                }
                DebugLogger.shared.log("[DB] meta.name 更新：DB 实际修改 \(appliedIds.count) 行，内存同步 \(memoryUpdated) 条")
                completion(.success(appliedIds.count))
            }
        }
    }

    /// 同步读取 meta 表的 id↔file 映射（只读、独立短连接，不碰 dbQueue 与共享句柄）。
    /// 供 FavoritesStore schema 5 的磁盘翻译使用（file 是跨主库重建稳定的持久化键）；
    /// 主库全量替换需重启 App，故 init 时读一次即可，无需订阅刷新。
    func readFileMapsSync() -> (fileByMetaId: [Int: String], metaIdByFile: [String: Int]) {
        var byId: [Int: String] = [:]
        var byFile: [String: Int] = [:]
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(Self.writableDBPath, &handle, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK else {
            sqlite3_close(handle)
            DebugLogger.shared.log("[DB] readFileMapsSync 打开失败 rc=\(rc) path=\(Self.writableDBPath)")
            return (byId, byFile)
        }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT id, file FROM meta", -1, &statement, nil) == SQLITE_OK else {
            DebugLogger.shared.log("[DB] readFileMapsSync 查询准备失败")
            return (byId, byFile)
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            let id = Int(sqlite3_column_int64(statement, 0))
            let file = String(cString: sqlite3_column_text(statement, 1))
            byId[id] = file
            byFile[file] = id   // file 全库唯一（PC 侧实证 3611 无重复）
        }
        return (byId, byFile)
    }

    /// 读取指定标的全量周线数据
    func fetchWeeklyData(metaId: Int) -> [KlineItem] {
        fetchPeriodTable(metaId: metaId, table: "weekly")
    }

    /// 读取指定标的全量月线数据（表不存在时返回空，忽略）
    func fetchMonthlyData(metaId: Int) -> [KlineItem] {
        fetchPeriodTable(metaId: metaId, table: "monthly")
    }

    /// 读取指定标的全量季线数据（表不存在时返回空，忽略）
    func fetchquarterlyData(metaId: Int) -> [KlineItem] {
        fetchPeriodTable(metaId: metaId, table: "quarterly")
    }

    /// 读取指定标的全量年线数据（表不存在时返回空，忽略）
    func fetchYearlyData(metaId: Int) -> [KlineItem] {
        fetchPeriodTable(metaId: metaId, table: "yearly")
    }

    /// 一次 dbQueue.sync 取齐四张周期表（首开 K 线详情页把 4 次队列切换/等待合并成 1 次）
    func fetchAllPeriodTables(metaId: Int) -> (weekly: [KlineItem], monthly: [KlineItem],
                                               quarterly: [KlineItem], yearly: [KlineItem]) {
        dbQueue.sync {
            guard let db = db else { return ([], [], [], []) }
            return (
                runBarsQuery(db: db, table: "weekly", metaId: metaId, limit: nil),
                runBarsQuery(db: db, table: "monthly", metaId: metaId, limit: nil),
                runBarsQuery(db: db, table: "quarterly", metaId: metaId, limit: nil),
                runBarsQuery(db: db, table: "yearly", metaId: metaId, limit: nil)
            )
        }
    }

    /// 按周期读取指定标的的全量数据（联动多视图每个视图可独立(标的,周期)）
    func fetchBars(metaId: Int, period: KlinePeriod) -> [KlineItem] {
        switch period {
        case .weekly: return fetchPeriodTable(metaId: metaId, table: "weekly")
        case .monthly: return fetchPeriodTable(metaId: metaId, table: "monthly")
        case .quarterly: return fetchPeriodTable(metaId: metaId, table: "quarterly")
        case .yearly: return fetchPeriodTable(metaId: metaId, table: "yearly")
        }
    }

    /// 通用：读取指定标的某张周期表的数据；字段与周线一致，表不存在时 prepare 失败返回空。
    /// 所有数据均来自主库 tdx.db；全局数据截止日期在 runBarsQuery 的 SQL 中直接过滤。
    private func fetchPeriodTable(metaId: Int, table: String) -> [KlineItem] {
        dbQueue.sync {
            guard let db = db else { return [] }
            return runBarsQuery(db: db, table: table, metaId: metaId, limit: nil)
        }
    }

    /// 统一执行 K 线查询并组装结果（需已在 dbQueue 上）
    /// - Parameter limit: 非 nil 时追加 `LIMIT ?`
    private func runBarsQuery(db: OpaquePointer, table: String,
                              metaId: Int, limit: Int?) -> [KlineItem] {
        let cutoff = DataCutoffStore.currentCutoffDate
        var query = "SELECT date, open, high, low, close, vol, amo FROM \(table) WHERE meta_id = ?"
        if cutoff != nil { query += " AND date <= ?" }
        query += " ORDER BY date DESC"
        if limit != nil { query += " LIMIT ?" }
        query += ";"

        var statement: OpaquePointer?
        var results: [KlineItem] = []
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
            return results
        }
        var index: Int32 = 1
        sqlite3_bind_int64(statement, index, Int64(metaId)); index += 1
        if let cutoff {
            sqlite3_bind_int64(statement, index, Int64(cutoff)); index += 1
        }
        if let limit = limit {
            sqlite3_bind_int64(statement, index, Int64(Swift.max(1, limit))); index += 1
        }
        while sqlite3_step(statement) == SQLITE_ROW {
            let date = Int(sqlite3_column_int64(statement, 0))
            let open = sqlite3_column_double(statement, 1)
            let high = sqlite3_column_double(statement, 2)
            let low = sqlite3_column_double(statement, 3)
            let close = sqlite3_column_double(statement, 4)
            let vol = sqlite3_column_type(statement, 5) == SQLITE_FLOAT ? sqlite3_column_double(statement, 5) : 0
            let amo = sqlite3_column_type(statement, 6) == SQLITE_FLOAT ? sqlite3_column_double(statement, 6) : 0
            results.append(KlineItem(date: date, open: open, high: high, low: low, close: close, volume: vol, turnover: amo))
        }
        sqlite3_finalize(statement)
        return results
    }

    /// 内存检索（基于已加载的 metaList；与 SQL `name LIKE %kw% OR code LIKE %kw%` 等价语义），
    /// 不再走 dbQueue.sync，避免主线程搜索被主库串行队列阻塞。
    func searchMeta(keyword: String) -> [MetaItem] {
        let kw = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kw.isEmpty else { return metaList }
        return metaList
            .filter { $0.name.localizedCaseInsensitiveContains(kw) || $0.code.localizedCaseInsensitiveContains(kw) }
            .sorted { $0.id < $1.id }
    }

    /// 后台线程查询某标的周线（仅供 async 流程使用，避免在主线程 dbQueue.sync）
    func fetchWeeklyDataAsync(metaId: Int) async -> [KlineItem] {
        await withCheckedContinuation { (cont: CheckedContinuation<[KlineItem], Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: self.fetchWeeklyData(metaId: metaId))
            }
        }
    }

    /// §11.42：预取 / 回测取数的**唯一入口**（按批引擎读）——一次引擎调用取 N 只标的的主库行，
    /// 再按需截断（数据截止日期在 SQL 层过滤）。
    ///
    /// 为什么按批：单只逐次调用每次约 12ms（前置 0.45 + 引擎 11.7 + 读回 0.45 的传输开销），
    /// 冷启动预取 3354 只 ≈ 40s；按批摊薄后整批降到秒级（口径与逐只读逐字一致）。
    ///
    /// 引擎未就绪 / 调用失败 → 该批全为空数组 + 落日志（**显式空态，不回退 Swift 读**）。
    /// ⚠️ 主线程误用护栏：引擎调用是同步阻塞的（`blockingCall` 断言禁止主线程，且 `dbQueue.sync`
    /// 在调用线程上内联执行）→ 主线程调用会同步阻塞主线程等 Python，此处显式拦下并记错日志。
    ///
    /// - Parameter requests: 每只标的 `(metaID, limit)`，limit 为**合并后**想要的根数
    /// - Returns: metaID → 该周期表最近 limit 根（date 降序，新→旧）
    func fetchPeriodLimitedViaEngineBatch(table: String,
                                          requests: [(metaID: Int, limit: Int)],
                                          applyCutoff: Bool = true,
                                          cutoffOverride: Int? = nil,
                                          priority: PyTaskPriority = .normal) -> [Int: [KlineItem]] {
        guard !requests.isEmpty else { return [:] }
        guard !Thread.isMainThread else {
            DebugLogger.shared.log("[DB][错误] fetchPeriodLimitedViaEngineBatch 在主线程被调用"
                                   + "（禁止在主线程序等 Python）→ 返回空 table=\(table) n=\(requests.count)")
            return [:]
        }
        // applyCutoff=false：取未截断的全量历史（供行缓存同时派生 latest / cutoff 两套口径）
        // cutoffOverride：显式指定截止日（关闭截止开关时仍按上次选中日期预取 cutoff 口径）
        let cutoff = applyCutoff ? (cutoffOverride ?? DataCutoffStore.currentCutoffDate) : nil
        let engineRequests: [(metaID: Int, limit: Int?)] = requests.map {
            ($0.metaID, Swift.max(1, $0.limit))
        }
        // 引擎按批读走独立只读 SQLite 连接，不需要占 dbQueue；避免长 Python 调用把主库串行队列锁住，
        // 拖慢其它读/同步路径（此前 dbQueue.sync 包住 Python 调用，整段期间 dbQueue 不释放）。
        let rowsByMeta = Self.mainRowsViaEngineBatch(dbPath: Self.writableDBPath, table: table,
                                                     requests: engineRequests, maxDate: cutoff,
                                                     priority: priority)
        var out: [Int: [KlineItem]] = [:]
        out.reserveCapacity(requests.count)
        for r in requests {
            let wanted = Swift.max(1, r.limit)
            let main = Self.klineItems(fromRows: rowsByMeta[r.metaID] ?? [])
            out[r.metaID] = Array(main.prefix(wanted))
        }
        return out
    }

    /// 一批标的的主库行（引擎 `db_query_batch`，列序同 `runBarsQuery`，各自 DESC）。
    /// 失败 → 空字典 + 落日志（显式空态，不回退 Swift 读）；主线程调用 → 同样拦下并记错日志。
    static func mainRowsViaEngineBatch(dbPath: String, table: String,
                                       requests: [(metaID: Int, limit: Int?)],
                                       maxDate: Int? = nil,
                                       priority: PyTaskPriority = .normal) -> [Int: [[Any]]] {
        guard !Thread.isMainThread else {
            DebugLogger.shared.log("[DB][错误] mainRowsViaEngineBatch 在主线程被调用 → 返回空"
                                   + "（不在主线程等 Python） table=\(table) n=\(requests.count)")
            return [:]
        }
        switch DbWriteBridge.dbQueryBatch(dbPath: dbPath, table: table, requests: requests, maxDate: maxDate, priority: priority) {
        case .success(let rowsByMeta):
            return rowsByMeta
        case .failure(let f):
            DebugLogger.shared.log("[DB] 引擎按批取数失败（db_query_batch table=\(table) n=\(requests.count)）："
                                   + "\(f) → 显式空态（不回退 Swift 读）")
            return [:]
        }
    }

    /// 引擎返回的行（列序与 `runBarsQuery` / `db_query` 一致）→ `KlineItem`
    private static func klineItems(fromRows rows: [[Any]]) -> [KlineItem] {
        rows.compactMap { r in
            guard r.count >= 7, let date = (r[0] as? NSNumber)?.intValue else { return nil }
            func d(_ i: Int) -> Double { (r[i] as? NSNumber)?.doubleValue ?? 0 }
            return KlineItem(date: date, open: d(1), high: d(2), low: d(3), close: d(4),
                             volume: d(5), turnover: d(6))
        }
    }

    func searchMetaAsync(keyword: String, completion: @escaping ([MetaItem]) -> Void) {
        let results = self.searchMeta(keyword: keyword)
        DispatchQueue.main.async {
            completion(results)
        }
    }

    /// 假设已在 dbQueue 上执行，直接做查询
    private func performSearch(keyword: String) -> [MetaItem] {
        guard let db = db else { return [] }
        let query = "SELECT id, file, code, name, type, first_date, last_date FROM meta WHERE name LIKE ? OR code LIKE ? ORDER BY id;"

        var statement: OpaquePointer?
        var results: [MetaItem] = []

        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
            return results
        }

        let searchPattern = "%\(keyword)%"
        sqlite3_bind_text(statement, 1, searchPattern, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 2, searchPattern, -1, SQLITE_TRANSIENT)

        while sqlite3_step(statement) == SQLITE_ROW {
            let id = Int(sqlite3_column_int64(statement, 0))
            let file = String(cString: sqlite3_column_text(statement, 1))
            let code = String(cString: sqlite3_column_text(statement, 2))
            let name = String(cString: sqlite3_column_text(statement, 3))
            let type = String(cString: sqlite3_column_text(statement, 4))
            let firstDate = sqlite3_column_type(statement, 5) == SQLITE_INTEGER ? Int(sqlite3_column_int64(statement, 5)) : nil
            let lastDate = sqlite3_column_type(statement, 6) == SQLITE_INTEGER ? Int(sqlite3_column_int64(statement, 6)) : nil

            let item = MetaItem(
                id: id,
                file: file,
                code: code,
                name: name,
                type: type,
                firstDate: firstDate,
                lastDate: lastDate
            )
            results.append(item)
        }

        sqlite3_finalize(statement)
        return results
    }

    deinit {
        if db != nil {
            sqlite3_close(db)
        }
    }
}