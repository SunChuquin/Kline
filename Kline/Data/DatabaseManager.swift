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

    /// 数据版本：仅当增量库（tdx_live.db）重载后**内容确实变化**时自增，
    /// 供行情行缓存 / 条件单 / K 线图做热刷新（增量内容不变则不发信号）。
    @Published private(set) var dataVersion = 0

    /// metaID → file 映射（metaList 就绪时一次性建好），避免每次查询线性遍历上万条 metaList。
    /// **键必须是 `file`**（如 `SH#600000`）：主库 `code` 有 55 处重复（指数与股票同码），`file` 3611/3611 唯一。
    private let fileMapLock = NSLock()
    private var fileByMetaId: [Int: String] = [:]

    /// metaList 首载重试次数与间隔（撞 WAL 恢复锁等瞬时竞争场景；含 busy_timeout 5s 兜底）
    private static let metaLoadMaxAttempts = 5
    private static let metaLoadRetryDelay: TimeInterval = 1.0

    /// 已应用到 dataVersion 的增量库指纹（同一指纹不重复自增，防止重复发布）
    private var appliedLiveFingerprint: String? = nil
    /// 增量库热重载信号订阅
    private var liveReloadCancellable: AnyCancellable?

    private init() {
        dbQueue.async { [weak self] in
            self?.loadDatabase()
        }
        // 增量库热重载（内容确实变化）→ 数据版本自增，各处据 dataVersion 重查
        liveReloadCancellable = LiveDataStore.shared.reloadPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] summary in
                guard let self = self, summary.contentChanged else { return }
                self.bumpDataVersion(summary: summary)
            }
    }

    /// 数据版本自增（主线程）：增量库内容变化后由 liveReloadCancellable 触发。
    /// 同指纹不重复自增 → 不会重复发布（项目教训：@Published 同值赋值也会发布）。
    private func bumpDataVersion(summary: LiveReloadSummary) {
        let key = summary.fingerprintAfter
        guard appliedLiveFingerprint != key else { return }
        guard isLoaded else {
            // 主库 metaList 尚未就绪：此时合并本就查不到 code，等 isLoaded 后的预热读取新数据即可
            DebugLogger.shared.log("[DB] 增量库已变化但主库未就绪，跳过 dataVersion 自增 fp=\(key)")
            return
        }
        appliedLiveFingerprint = key
        dataVersion += 1
        // 底层行情数据整体更新 → 丢弃图表指标曲线缓存（否则指标仍是旧数据算出来的）
        ChartCacheStore.shared.clearAll()
        DebugLogger.shared.log("[DB] dataVersion → \(dataVersion)（增量库内容变化 · \(summary.reason) · 覆盖=\(summary.metaCountAfter)只 · 最新=\(summary.latestDateAfter) · fp=\(key)）")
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

    /// 一次性建好 metaID → file 映射（增量库以 file 为键；避免每次查询线性遍历 metaList）
    private func installFileMapLocked(_ results: [MetaItem]) {
        var fileMap: [Int: String] = [:]
        fileMap.reserveCapacity(results.count)
        for item in results { fileMap[item.id] = item.file }
        fileMapLock.lock()
        fileByMetaId = fileMap
        fileMapLock.unlock()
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
            self.installFileMapLocked(read.items)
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
            self.installFileMapLocked(read.items)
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
        ChartCacheStore.shared.clearAll()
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
    ///
    /// **增量优先 + 主库补齐**（三处出口共用同一规则）：
    /// 结果 = 增量库该 code 的全部行 ∪ 主库该 code 中「增量库里没有该 date」的行；
    /// 同一 date 以增量库为准。
    /// - Note: 不能简单按 `date < 增量最小 date` 切分主库——主库可能比增量库更新
    ///   （例如云端同步中断几天后手动更新了主库），那样会把主库较新的K线丢掉，比不合并还差。
    ///   故按 date 集合去重后再整体降序重排。
    /// 增量库不可用 / 未覆盖该 code / 该表无增量行 → 走纯主库路径，结果与改动前完全一致。
    private func fetchPeriodTable(metaId: Int, table: String) -> [KlineItem] {
        let cutoff = DataCutoffStore.currentCutoffDate
        if let live = liveSlice(metaId: metaId, table: table) {
            let main: [KlineItem] = dbQueue.sync {
                guard let db = db else { return [] }
                return runBarsQuery(db: db, table: table, metaId: metaId, limit: nil)
            }
            let merged = merge(live: live, main: main)
            guard let cutoff else { return merged }
            return merged.filter { $0.date <= cutoff }
        }
        return dbQueue.sync {
            guard let db = db else { return [] }
            return runBarsQuery(db: db, table: table, metaId: metaId, limit: nil)
        }
    }

    /// 增量优先合并：主库剔除与增量库重复的 date，再按 date 降序整体重排
    private func merge(live: LiveSlice, main: [KlineItem]) -> [KlineItem] {
        guard !main.isEmpty else { return live.items }
        let liveDates = Set(live.items.map { $0.date })
        let rest = main.filter { !liveDates.contains($0.date) }
        return (live.items + rest).sorted { $0.date > $1.date }
    }

    /// 增量库该 metaId 对应 file 在某周期表的切片；不可用 / 无 file 映射 / 该表无增量行 → nil
    private func liveSlice(metaId: Int, table: String) -> LiveSlice? {
        guard let file = fileForMetaId(metaId) else { return nil }
        guard let slice = LiveDataStore.shared.slice(file: file, table: table), !slice.isEmpty else { return nil }
        return slice
    }

    /// metaID → file（O(1) 字典查找，映射随 metaList 就绪时一次性建好）
    private func fileForMetaId(_ metaId: Int) -> String? {
        fileMapLock.lock()
        defer { fileMapLock.unlock() }
        return fileByMetaId[metaId]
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

    func searchMeta(keyword: String) -> [MetaItem] {
        dbQueue.sync {
            performSearch(keyword: keyword)
        }
    }

    /// §11.42：预取 / 回测取数的**唯一入口**（按批引擎读）——一次引擎调用取 N 只标的的主库行，
    /// 再逐只完成「增量优先 + 主库补齐」合并与截断（复用本类既有 `liveSlice` / `merge`，无第二真源）。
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
                                          requests: [(metaID: Int, limit: Int)]) -> [Int: [KlineItem]] {
        guard !requests.isEmpty else { return [:] }
        guard !Thread.isMainThread else {
            DebugLogger.shared.log("[DB][错误] fetchPeriodLimitedViaEngineBatch 在主线程被调用"
                                   + "（禁止在主线程序等 Python）→ 返回空 table=\(table) n=\(requests.count)")
            return [:]
        }
        // 逐只算主库读数上限：增量库会顶掉 live.items.count 行，多取这么多以保证合并后仍够 wanted 条
        let cutoff = DataCutoffStore.currentCutoffDate
        var lives: [Int: LiveSlice] = [:]
        var engineRequests: [(metaID: Int, limit: Int?)] = []
        engineRequests.reserveCapacity(requests.count)
        for r in requests {
            let wanted = Swift.max(1, r.limit)
            if let live = liveSlice(metaId: r.metaID, table: table) {
                var visibleLive = live
                if let cutoff { visibleLive.items = live.items.filter { $0.date <= cutoff } }
                if !visibleLive.isEmpty { lives[r.metaID] = visibleLive }
                engineRequests.append((r.metaID, wanted + visibleLive.items.count))
            } else {
                engineRequests.append((r.metaID, wanted))
            }
        }

        let rowsByMeta = dbQueue.sync {
            Self.mainRowsViaEngineBatch(dbPath: Self.writableDBPath, table: table,
                                        requests: engineRequests, maxDate: cutoff)
        }

        var out: [Int: [KlineItem]] = [:]
        out.reserveCapacity(requests.count)
        for r in requests {
            let wanted = Swift.max(1, r.limit)
            let main = Self.klineItems(fromRows: rowsByMeta[r.metaID] ?? [])
            if let live = lives[r.metaID] {
                out[r.metaID] = Array(merge(live: live, main: main).prefix(wanted))
            } else {
                out[r.metaID] = Array(main.prefix(wanted))
            }
        }
        return out
    }

    /// 一批标的的主库行（引擎 `db_query_batch`，列序同 `runBarsQuery`，各自 DESC）。
    /// 失败 → 空字典 + 落日志（显式空态，不回退 Swift 读）；主线程调用 → 同样拦下并记错日志。
    static func mainRowsViaEngineBatch(dbPath: String, table: String,
                                       requests: [(metaID: Int, limit: Int?)],
                                       maxDate: Int? = nil) -> [Int: [[Any]]] {
        guard !Thread.isMainThread else {
            DebugLogger.shared.log("[DB][错误] mainRowsViaEngineBatch 在主线程被调用 → 返回空"
                                   + "（不在主线程等 Python） table=\(table) n=\(requests.count)")
            return [:]
        }
        switch DbWriteBridge.dbQueryBatch(dbPath: dbPath, table: table, requests: requests, maxDate: maxDate) {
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
        dbQueue.async { [weak self] in
            guard let self = self else { return }
            let results = self.performSearch(keyword: keyword)
            DispatchQueue.main.async {
                completion(results)
            }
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