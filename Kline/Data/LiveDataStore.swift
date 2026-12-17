//
//  LiveDataStore.swift
//  Kline
//
//  Created by 孙楚昆 on 2026/9/22.
//
//  增量库读写层：`Documents/tdx_live.db`（外部 USB / 局域网整文件推送，或本类在设备侧按缺口写入）。
//  **键 = `file`**（如 `SH#600000`）：主库 meta 的 `file` 3611/3611 唯一；`code` 有 55 处重复
//  （指数与股票同码，如 `62#000995` 全指公用 vs `SZ#000995` 皇台酒业），不可作键。
//  能力：
//   1) 打开 / 校验增量库（缺失、打不开、缺 live_meta 表 → 静默降级 isAvailable=false，不抛异常）；
//   2) 按 file 取某周期表的全部增量行（进程内按 file 缓存，避免重复走 SQL），并给出该 file 的 minDate；
//   3) 指纹 = (size, mtime) 快速键 + 可选 sha256（CryptoKit，iOS 13+）；
//   4) reload()：清缓存、关旧连接、重开、重算指纹、更新 isAvailable，返回重载前后行数 / 日期区间；
//   5) startWatching(interval:)：前台定时指纹检查（指纹未变则什么都不做）+ 回前台立即检查一次；
//   6) **写入**：`upsertDaily(metas:bars:periodBars:updatedAt:)` 把清单日更 / 补缺口取到的当日K线按
//      `(file, date)` UPSERT 进 `live_meta` + `live_daily` + 当期季/年 bar（先逐字段比对，同值完全跳过）；
//      `rebuildCurrentPeriodBars(referenceDate:mainDaily:)` / `rebuildGapPeriods(...)` 用
//      「主库日线 ∪ 增量库日线」在设备侧重算当期 / 缺口区间的周/月/季/年 bar；
//      `trim(beforeDate:)` 删掉主库已有的冗余日期；本地库不存在时按 schema 新建。
//  发布**五张**周期表（daily/weekly/monthly/quarterly/yearly），查询层统一「live 覆盖 main」。
//  周/月/季/年线一律由本类**在设备侧从日线聚合**（当期窗口 → `rebuildCurrentPeriodBars`；
//  缺口区间 → `rebuildGapPeriods`），不再依赖任何外部生成端。
//  周/月/季/年的裁剪按**周期感知**只保留当期 bar —— 它们的 date = 该周期**首个交易日**（如周线 20260928、
//  季线 20260701），远早于「最近 N 个交易日」，按 `date <= beforeDate` 裁会误删当期 bar。
//
//  硬约束：
//   - 主库 `tdx.db` 全程只读不改（写回主库是 `MainDBMerger` 显式动作）；增量库不可用时行为与「没有本类」完全一致；
//   - 自持独立串行队列 `com.sunck.kline.live.db.serial`，**绝不**与 `DatabaseManager.dbQueue`
//     交叉嵌套同步（本类任何方法都不会在持锁状态下回调 DatabaseManager，反向亦然）；
//   - 所有 @Published / 通知一律回主线程发布；
//   - 内部写入后刷新自身指纹 `fp`（避免 5 分钟轮询把自写当外部写入），内容变化判定走 `appliedHash`，
//     由随后的 `reloadAsync()` 统一发布一次（不重复发 @Published）。
//

import Foundation
import SQLite3
import Combine
import CryptoKit
import UIKit

// MARK: - 数据契约

/// 某 file 在某周期表上的增量切片（date 降序，与主库查询返回顺序一致）
struct LiveSlice {
    /// 按 date **降序**（新 → 旧）
    var items: [KlineItem] = []
    /// 最小 date（主库补齐切分点：主库只补 `date < minDate` 的部分）；items 为空时无意义
    var minDate: Int = 0
    /// 最大 date；items 为空时无意义
    var maxDate: Int = 0

    var isEmpty: Bool { items.isEmpty }
}

/// 增量库指纹：快速键 (size, mtime) + 内容 sha256
struct LiveDBFingerprint: Equatable {
    var size: Int64 = 0
    var mtime: TimeInterval = 0
    /// 文件内容 sha256（读取失败时为 nil）
    var sha256: String?

    /// 供日志 / 去重使用的展示串：`size-mtime-sha256前8位`
    var display: String {
        let hash = sha256.map { String($0.prefix(8)) } ?? "-"
        return "\(size)-\(Int(mtime))-\(hash)"
    }
}

/// 一次 reload 的摘要（供热刷新日志与外部通知）
struct LiveReloadSummary {
    var reason: String = ""
    /// 增量库是否可用（表齐全、能查询）
    var isAvailable: Bool = false
    /// 重载前是否可用
    var wasAvailable: Bool = false
    /// 内容是否**确实**变化（sha256 变化 或 可用性翻转）；仅此项为 true 才应触发全 App 重查
    var contentChanged: Bool = false
    var metaCountBefore: Int = 0
    var metaCountAfter: Int = 0
    var dailyCountBefore: Int = 0
    var dailyCountAfter: Int = 0
    var latestDateBefore: Int = 0
    var latestDateAfter: Int = 0
    /// 增量库内最早交易日（YYYYMMDD，0 表示无）
    var earliestDateBefore: Int = 0
    var earliestDateAfter: Int = 0
    var fingerprintBefore: String = "-"
    var fingerprintAfter: String = "-"
    var elapsed: TimeInterval = 0
}

/// 增量库对外状态快照（**在主线程更新**，供「数据同步」状态 UI 与 `GET /sync/status` 读取）
struct LiveStatusSnapshot {
    /// 增量库是否可用（缺失 / 打不开 / 缺表 → false，App 走纯主库）
    var isAvailable = false
    /// 指纹展示串 `size-mtime-sha256前8位`
    var fingerprint = "-"
    /// 覆盖标的数（live_meta 行数；键为 `file`）
    var metaCount = 0
    /// 日线行数（live_daily 行数）
    var dailyCount = 0
    /// 增量库内最新交易日（YYYYMMDD，0 表示无）
    var latestDate = 0
    /// 增量库内最早交易日（YYYYMMDD，0 表示无）
    var earliestDate = 0
    /// 已热重载次数（仅内容确实变化时自增）
    var reloadCount = 0
    /// 增量库绝对路径
    var path = LiveDataStore.writableDBPath
}

/// 增量写入结果（清单日更 / 补缺口 / 周期聚合共用）
struct LiveMergeResult {
    var ok = false
    /// 本次实际写入的各表行数
    var dailyRows = 0
    var weeklyRows = 0
    var monthlyRows = 0
    /// 当期季/年 bar 的写入行数（写入 `live_quarterly`、`live_yearly`）
    var quarterlyRows = 0
    var yearlyRows = 0
    var metaRows = 0
    /// 写入后本地增量库覆盖的 file 数（live_meta 行数）
    var coveredFiles = 0
    var message = ""
}

/// 增量裁剪结果
struct LiveTrimResult {
    var ok = false
    var deletedRows = 0
    var message = ""
}

/// 增量库 meta 行（file 为键；code 仅作展示 / 辅助）
struct LiveIncrementMeta {
    var file: String
    var code: String
    var name: String
    var type: String
}

/// 增量库某周期表的一行（供 MainDBMerger 在主库事务里回写；键 = file）
struct LiveIncrementRow {
    var file: String
    var date: Int
    var open: Double
    var high: Double
    var low: Double
    var close: Double
    var vol: Double
    var amo: Double
}

/// 增量库五表 + meta 的全量快照（在 LiveDataStore 队列上取出后交主库写）
struct LiveIncrementSnapshot {
    var meta: [LiveIncrementMeta] = []
    var daily: [LiveIncrementRow] = []
    var weekly: [LiveIncrementRow] = []
    var monthly: [LiveIncrementRow] = []
    var quarterly: [LiveIncrementRow] = []
    var yearly: [LiveIncrementRow] = []

    var isEmpty: Bool {
        daily.isEmpty && weekly.isEmpty && monthly.isEmpty && quarterly.isEmpty && yearly.isEmpty
    }
}

/// 「直接写入当日K线」的 meta 行（清单日更取数结果 → `live_meta`；键 = file）
struct LiveUpsertMeta {
    let file: String
    let code: String
    let name: String
    let type: String
}

/// 「直接写入当日K线」的一根日线（清单日更取数结果 → `live_daily`；键 = (file, date)）
struct LiveUpsertBar {
    let file: String
    let date: Int
    let open: Double
    let high: Double
    let low: Double
    let close: Double
    let vol: Double
    let amo: Double
}

// MARK: - 增量库读取层

final class LiveDataStore: ObservableObject {
    static let shared = LiveDataStore()

    /// 增量库文件名（Documents 下，由外部推送覆盖）
    static let dbFileName = "tdx_live.db"

    /// 增量库发布的周期表（与主库同名、同字段；**本地实际表名带 `live_` 前缀**）。
    /// 五张表全发布 → 查询层统一「live 覆盖 main」（季/年线不再回落主库）。
    static let periodTables = ["daily", "weekly", "monthly", "quarterly", "yearly"]

    /// 本地表结构（v3：键为 `file`；本地增量库不存在时按此新建）。
    /// 全为 `CREATE TABLE IF NOT EXISTS` → 可**幂等**重复执行，用于补齐老库缺失的新周期表。
    private static let schemaSQL = """
        CREATE TABLE IF NOT EXISTS live_meta(file TEXT PRIMARY KEY, code TEXT, name TEXT,
                     type TEXT, updated_at INTEGER);
        CREATE TABLE IF NOT EXISTS live_daily(file TEXT, date INTEGER, open REAL, high REAL, low REAL,
                     close REAL, vol REAL, amo REAL, PRIMARY KEY(file, date));
        CREATE TABLE IF NOT EXISTS live_weekly(file TEXT, date INTEGER, open REAL, high REAL, low REAL,
                     close REAL, vol REAL, amo REAL, PRIMARY KEY(file, date));
        CREATE TABLE IF NOT EXISTS live_monthly(file TEXT, date INTEGER, open REAL, high REAL, low REAL,
                     close REAL, vol REAL, amo REAL, PRIMARY KEY(file, date));
        CREATE TABLE IF NOT EXISTS live_quarterly(file TEXT, date INTEGER, open REAL, high REAL, low REAL,
                     close REAL, vol REAL, amo REAL, PRIMARY KEY(file, date));
        CREATE TABLE IF NOT EXISTS live_yearly(file TEXT, date INTEGER, open REAL, high REAL, low REAL,
                     close REAL, vol REAL, amo REAL, PRIMARY KEY(file, date));
        """

    /// 旧版（`code` 键）增量库的表清理：增量内容可由设备侧取数完全重建，故直接丢弃
    private static let dropLegacySQL = """
        DROP TABLE IF EXISTS live_daily;
        DROP TABLE IF EXISTS live_weekly;
        DROP TABLE IF EXISTS live_monthly;
        DROP TABLE IF EXISTS live_meta;
        """

    /// Documents 下的增量库路径
    static var writableDBPath: String {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent(dbFileName).path
    }

    /// 【引擎直读库对拍·阶段1】增量库路径（可用时返回，否则 nil——调用方走纯主库语义）
    var liveDBPathIfAvailable: String? {
        isAvailable ? Self.writableDBPath : nil
    }

    // MARK: 对外只读信号（一律在主线程发布）

    /// 最近一次计算 / 重载得到的指纹展示串（未找到文件为 "-"）
    @Published private(set) var fingerprint: String = "-"
    /// 增量库当前是否可用
    @Published private(set) var isAvailable: Bool = false
    /// 已重载次数（仅真正重开连接时自增）
    @Published private(set) var reloadCount: Int = 0
    /// 对外状态快照（主线程更新；供状态 UI 与 /sync/status 读取）
    @Published private(set) var status = LiveStatusSnapshot()

    /// 热重载完成信号（主线程发送）。订阅方按 `contentChanged` 过滤后再刷新数据。
    private let reloadSubject = PassthroughSubject<LiveReloadSummary, Never>()
    var reloadPublisher: AnyPublisher<LiveReloadSummary, Never> { reloadSubject.eraseToAnyPublisher() }

    // MARK: 内部状态（**只在 queue 上访问**）

    private let queue = DispatchQueue(label: "com.sunck.kline.live.db.serial")
    private var db: OpaquePointer?
    private var available = false
    private var fp: LiveDBFingerprint?
    /// 最近一次**已发布/已生效**的内容哈希：内容变化判定以此为准（而不是当前文件指纹 fp）。
    /// 这样「内部写入后先刷新 fp（避免 5 分钟轮询误判为外部写入）→ 再由 reloadAsync 统一发布」
    /// 仍能正确判定为一次内容变化。
    private var appliedHash: String?
    /// 周期名（daily/weekly/…）→ 本地真实表名（live_daily / 兼容旧的无前缀命名）
    private var liveTableNames: [String: String] = [:]
    /// 增量库覆盖的 file 集合（来自 live_meta，用于精确失效行缓存）
    private var covered: Set<String> = []
    /// table → file → 切片（含「已查过、确无增量行」的空切片，避免重复走 SQL）
    private var cache: [String: [String: LiveSlice]] = [:]
    private var metaCount = 0
    private var dailyCount = 0
    private var latestDate = 0
    private var earliestDate = 0

    // MARK: 观察器状态（**只在主线程访问**）

    private var timer: Timer?
    private var isWatching = false
    private var foregroundObserver: NSObjectProtocol?

    private init() {
        // 启动即异步尝试打开，不阻塞调用方线程
        queue.async { [weak self] in
            guard let self = self else { return }
            let summary = self._reloadLocked(reason: "启动首次打开")
            self._publishSummary(summary, notify: false)
        }
    }

    // MARK: - 取数：某 file 在某周期表的全部增量行

    /// 某 file（如 `SH#600000`）在某周期表上的全部增量行（date 降序）。
    /// - 增量库不可用 / 表名不合法（不在 `periodTables` 内）→ 返回 nil（调用方走纯主库路径）；
    /// - 该 file 无增量行 / 本地无该表 → 返回空切片（`isEmpty == true`）。
    func slice(file: String, table: String) -> LiveSlice? {
        guard !file.isEmpty, Self.periodTables.contains(table) else { return nil }
        return queue.sync {
            guard available, db != nil else { return nil }
            return _sliceLocked(file: file, table: table)
        }
    }

    /// 增量库覆盖的全部 `file`（用于「只重取受影响的行」）；不可用或为空集合 → 返回空集合
    func coveredFiles() -> Set<String> {
        queue.sync { covered }
    }

    /// 最近一次计算 / 重载得到的完整指纹（含 sha256）；未找到文件时 nil
    func currentFingerprint() -> LiveDBFingerprint? {
        queue.sync { fp }
    }

    /// 五表 + meta 的全量快照（在自身队列上取出，供 MainDBMerger 回写主库；不可用时为空快照）
    func allIncrementRows() -> LiveIncrementSnapshot {
        queue.sync { _allIncrementRowsLocked() }
    }

    /// 本地增量库日线里最新的 `limit` 个**不同**交易日（date 降序）；数据库不可用时返回空数组
    func newestDates(limit: Int) -> [Int] {
        queue.sync { _newestDatesLocked(limit: limit) }
    }

    // MARK: - 写入：当日K线 / 周期聚合 / 裁剪冗余（**全部在自身队列上**）

    /// 直接写入「当日K线」（内存里的清单日更 / 补缺口取数结果，非 sqlite 分片文件）：
    /// **先与库内逐字段比对，只写真正变化 / 新增的行**（浮点容差 1e-6），单事务内
    /// `live_meta` 补缺失标的（`INSERT OR IGNORE`）+ `live_daily` 按 `(file, date)` UPSERT。
    /// 本地增量库不存在时按既有 schema 新建。
    /// - Parameter periodBars: 可选「当期季/年 bar」（键 = `quarterly` / `yearly`，由调用方用
    ///   **主库当期 bar ⊕ 新日线** 合并得到），在同一事务内 UPSERT 进 `live_quarterly` / `live_yearly`；
    ///   同样只写与库内不一致的行。默认空 → 行为与改动前完全一致。
    /// 与库内完全一致时不写任何行、不开事务，也**不**走热刷新（库文件 sha256 不变 → 不自增 `dataVersion`）。
    /// 确有变化时才刷新缓存与自身指纹（随后的 `reloadAsync` 才判定内容是否真变化）。
    /// completion 在主线程回调。
    func upsertDaily(metas: [LiveUpsertMeta], bars: [LiveUpsertBar],
                     periodBars: [String: [LiveUpsertBar]] = [:], updatedAt: Int,
                     completion: @escaping (LiveMergeResult) -> Void) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let result = self._upsertDailyViaEngineLocked(metas: metas, bars: bars,
                                                 periodBars: periodBars, updatedAt: updatedAt)
            // 无变化时 metaRows / dailyRows 均为 0：库文件未变，跳过刷新（否则会白走一次指纹比对链路）
            if result.ok && (result.metaRows > 0 || result.dailyRows > 0
                             || result.quarterlyRows > 0 || result.yearlyRows > 0) {
                self._refreshAfterInternalWriteLocked(reason: "外部写入·清单日更")
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// 裁剪本地增量库（单事务）：
    /// - 日线：删除 `date <= beforeDate` 的行（主库已有 → 冗余，**行为与改动前一致**）；
    /// - 周/月/季/年：bar 的 `date` = 该周期**首个交易日**，只保留**当期**（`date >= 当期日历起始`），
    ///   更早周期删掉（否则旧 bar 会在主库更新后遮蔽主库正确值）。
    /// completion 在主线程回调。
    func trim(beforeDate: Int, completion: @escaping (LiveTrimResult) -> Void) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let result = self._trimViaEngineLocked(beforeDate: beforeDate)
            if result.ok && result.deletedRows > 0 { self._refreshAfterInternalWriteLocked(reason: "内部裁剪") }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// 用「增量库日线 ∪ 主库日线」重算**当期**周/月 bar，写回 `live_weekly` / `live_monthly`。
    ///
    /// 周/月线在设备侧从日线聚合（增量库只存日线）。口径与季/年线一致：
    /// bar 的 `date` = 该周期**首个交易日**（当期窗口内最早一根日线），`open` 取首行、
    /// `high/low` 取极值、`close` 取末行、`vol/amo` 累加。
    /// **每次都按当期窗口全量重算**（不在旧值上累加）→ 天然幂等，一次补多天 / 重复跑结果相同。
    /// 只保留**当期**：更早的周/月 bar 一律删除（历史周期由主库提供，留着会遮蔽主库正确值）。
    /// - Parameters:
    ///   - referenceDate: 参考交易日（本轮写入的最新交易日）；<= 0 → 直接跳过
    ///   - mainDaily: 主库日线（键 = file，date 升序），由调用方在 `DatabaseManager.dbQueue`
    ///     上**预先读好**再传入。本类队列内**绝不**回调 DatabaseManager（硬约束：禁止跨队列嵌套）。
    /// completion 在主线程回调。
    func rebuildCurrentPeriodBars(referenceDate: Int, mainDaily: [String: [KlineItem]],
                                  completion: @escaping (LiveMergeResult) -> Void) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let result = self._rebuildCurrentPeriodBarsLocked(referenceDate: referenceDate, mainDaily: mainDaily)
            if result.ok && (result.weeklyRows > 0 || result.monthlyRows > 0) {
                self._refreshAfterInternalWriteLocked(reason: "本地聚合·当期周月")
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// 补齐「主库覆盖不到的周期 bar」：重算 `mainLatest` 所在周期桶**及其之后全部周期桶**的
    /// 周/月 bar，写回 `live_weekly` / `live_monthly`（缺口场景专用，与 `rebuildCurrentPeriodBars` 互补）。
    ///
    /// 为什么要单独一个方法（`rebuildCurrentPeriodBars` 不够用）：
    ///   ① 它只重算 `referenceDate` 所在**当期**一根，补不了区间内的**多根**
    ///      （实测缺口 20260831~20260930 跨 **5 个周** + **2 个月**）；
    ///   ② 它算不出**被截断的当期**：主库止于 20260828，而 20260831 仍是 8 月的交易日
    ///      → 主库的 8 月月线只有 `close = 0828 收盘`，必须用「主库 8/1~8/28 ∪ 增量库 8/31」重算。
    ///
    /// 口径完全沿用 `rebuildCurrentPeriodBars`（bar 的 `date` = 该周期首个交易日、
    /// `open` 取首行、`high/low` 取极值、`close` 取末行、`vol/amo` 累加），
    /// 因为**主库就是这个约定**（实测主库 weekly `20260506`/`20260407` 都落在节后首个交易日）。
    ///
    /// 裁剪边界也一并改为「锚桶起始日」：只删**早于** `mainLatest` 所在周期桶的 bar
    /// （那些主库有完整 bar），锚桶及其之后全部保留在增量库（主库那一份是被截断的）。
    /// - Parameters:
    ///   - mainLatest: 主库最新交易日（= 缺口起点）
    ///   - referenceDate: 补到哪一天（一般 = 今日）
    ///   - mainDaily: 主库日线（键 = file，date 升序），**必须覆盖 `[周锚桶起始日, mainLatest]`**；
    ///     由调用方在 `DatabaseManager.dbQueue` 上预先读好再传入（硬约束：禁止跨队列嵌套）
    ///   - mainPeriodBars: 主库**当期基期 bar**（`["quarterly": file→bar, "yearly": file→bar]`）。
    ///     季/年**不读整年日线**（那是 160 个交易日 × 3600 只 ≈ 57 万行），而是取主库该桶那一根快照
    ///     再叠加缺口日线 —— 与 [WatchlistSyncManager.mergePeriodBar] 同一口径。
    /// completion 在主线程回调。
    func rebuildGapPeriods(mainLatest: Int, referenceDate: Int,
                           anchorByFile: [String: Int] = [:],
                           mainDaily: [String: [KlineItem]],
                           mainPeriodBars: [String: [String: KlineItem]],
                           completion: @escaping (LiveMergeResult) -> Void) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let result = self._rebuildGapPeriodsLocked(mainLatest: mainLatest,
                                                       referenceDate: referenceDate,
                                                       anchorByFile: anchorByFile,
                                                       mainDaily: mainDaily,
                                                       mainPeriodBars: mainPeriodBars)
            if result.ok && (result.weeklyRows > 0 || result.monthlyRows > 0
                             || result.quarterlyRows > 0 || result.yearlyRows > 0) {
                self._refreshAfterInternalWriteLocked(reason: "本地聚合·缺口周月季年")
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    // MARK: - 重载与指纹检查

    /// 清缓存、关旧连接、重开、重算指纹、更新 isAvailable，并返回重载摘要（同步，供日志 / 手动调用）
    @discardableResult
    func reload() -> LiveReloadSummary {
        let summary = queue.sync { _reloadLocked(reason: "手动 reload") }
        _publishSummary(summary, notify: true)
        return summary
    }

    /// 异步重载（外部写入 / 内部写入收尾后调用）；completion 在主线程回调
    func reloadAsync(completion: ((LiveReloadSummary) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let summary = self._reloadLocked(reason: "异步 reload")
            self._publishSummary(summary, notify: true)
            if let completion = completion {
                DispatchQueue.main.async { completion(summary) }
            }
        }
    }

    /// 立即做一次指纹检查（异步；指纹未变则什么都不做，不重开连接、不清缓存）
    func checkForChanges(reason: String = "手动检查") {
        queue.async { [weak self] in
            guard let self = self else { return }
            _ = self._checkLocked(reason: reason)
        }
    }

    /// 外部（USB / 局域网）写入完成后调用，立即检查指纹并按需热刷新
    func notifyExternalWrite() {
        DebugLogger.shared.log("[Live] 收到外部写入通知 → 立即检查指纹")
        checkForChanges(reason: "外部写入")
    }

    /// 关闭增量库连接并删除文件（PC 推送「沙盒无增量库 = 清空设备增量库」语义）。
    /// 关闭 → 删 tdx_live.db(-wal/-shm) 与 manifest → 走既有重载路径降级「仅主库」并发布
    /// 内容变化（订阅方自增 dataVersion / 清指标缓存，立即生效，无需重启）；
    /// 之后的写入按既有「本地增量库不存在时按 schema 新建」路径重建。
    /// completion 在主线程回调，参数为实际删除的文件名列表。
    func closeAndRemove(completion: (([String]) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self = self else { return }
            _closeLocked()
            let fm = FileManager.default
            let dbPath = Self.writableDBPath
            let candidates = [dbPath, dbPath + "-wal", dbPath + "-shm",
                              (dbPath as NSString).deletingLastPathComponent + "/tdx_live.manifest.json"]
            var removed: [String] = []
            for candidate in candidates where fm.fileExists(atPath: candidate) {
                try? fm.removeItem(atPath: candidate)
                removed.append((candidate as NSString).lastPathComponent)
            }
            DebugLogger.shared.log("[Live] 收到清空请求 → 已删除: \(removed.joined(separator: ", "))")
            let summary = _reloadLocked(reason: "PC 推送清空增量库")
            _publishSummary(summary, notify: true)
            if let completion = completion {
                DispatchQueue.main.async { completion(removed) }
            }
        }
    }

    // MARK: - 前台监视

    /// 前台每 interval 秒检查一次指纹；另在回前台时立即检查一次（幂等，重复调用只生效一次）
    func startWatching(interval: TimeInterval = 300) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.isWatching else { return }
            self.isWatching = true
            self.scheduleTimer(interval: interval)
            self.observeForeground()
            DebugLogger.shared.log("[Live] 指纹监视启动 interval=\(Int(interval))s path=\(Self.writableDBPath)")
        }
    }

    private func scheduleTimer(interval: TimeInterval) {
        timer?.invalidate()
        // Timer 只在前台 run loop 上走，App 切后台自然停摆；回前台由通知补一次检查
        let t = Timer.scheduledTimer(withTimeInterval: Swift.max(5, interval), repeats: true) { [weak self] _ in
            self?.checkForChanges(reason: "定时指纹检查")
        }
        t.tolerance = 5
        timer = t
    }

    private func observeForeground() {
        guard foregroundObserver == nil else { return }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main) { [weak self] _ in
            self?.checkForChanges(reason: "回前台指纹检查")
        }
    }

    // MARK: - 实现（以下 `_xxxLocked` 均需已在 queue 上执行）

    /// 指纹检查：快速键未变 → 直接返回；变了 → 精算 sha256，内容确实变化才重载
    @discardableResult
    private func _checkLocked(reason: String) -> Bool {
        let path = Self.writableDBPath
        let quick = Self.quickKey(ofPath: path)
        if let quick = quick, let cur = fp,
           cur.size == quick.size, abs(cur.mtime - quick.mtime) < 0.0001 {
            return false        // 指纹未变：什么都不做
        }
        if quick == nil, fp == nil, !available {
            return false        // 一直没有增量库：什么都不做
        }
        // 时间戳变了 → 精算内容指纹，避免「仅仅重新拷贝了同一份文件」触发全 App 重查
        let full = Self.fullFingerprint(ofPath: path)
        if let full = full, let cur = fp, cur.sha256 != nil, full.sha256 == cur.sha256 {
            fp = full           // 只更新 size/mtime，不动连接、不清缓存
            DebugLogger.shared.log("[Live] 指纹时间戳变化但内容一致（sha256 未变）→ 跳过热重载 reason=\(reason)")
            return false
        }
        let summary = _reloadLocked(reason: reason)
        _publishSummary(summary, notify: true)
        return true
    }

    /// 关旧连接 + 清缓存 + 重开 + 重算指纹/行数，全部在 queue 上完成
    private func _reloadLocked(reason: String) -> LiveReloadSummary {
        let t0 = Date()
        var s = LiveReloadSummary(reason: reason)
        s.wasAvailable = available
        s.metaCountBefore = metaCount
        s.dailyCountBefore = dailyCount
        s.latestDateBefore = latestDate
        s.earliestDateBefore = earliestDate
        s.fingerprintBefore = fp?.display ?? "-"
        let previousKnown = (fp != nil) || available
        // 内容变化判定以「最近一次已发布内容」为准（fp 可能已被内部写入刷新，见 upsertDaily/trim）
        let oldHash = appliedHash ?? fp?.sha256

        // 1) 清缓存 + 关旧连接
        _closeLocked()
        cache.removeAll()
        covered.removeAll()
        liveTableNames.removeAll()
        metaCount = 0
        dailyCount = 0
        latestDate = 0
        earliestDate = 0

        // 2) 重算指纹
        let path = Self.writableDBPath
        let newFP = Self.fullFingerprint(ofPath: path)
        fp = newFP

        guard let newFP = newFP else {
            s.isAvailable = false
            s.fingerprintAfter = "-"
            s.contentChanged = previousKnown && s.wasAvailable
            appliedHash = nil
            s.elapsed = Date().timeIntervalSince(t0)
            DebugLogger.shared.log("[Live] 增量库不存在 → 降级「仅主库」 path=\(path) 耗时=\(Self.ms(s.elapsed))")
            return s
        }

        // 3) 重开连接（默认可读写：USB/LAN 整文件替换后仍可被内部合并/裁剪写回）
        var handle: OpaquePointer?
        if sqlite3_open(path, &handle) != SQLITE_OK || handle == nil {
            if handle != nil { sqlite3_close(handle) }
            s.isAvailable = false
            s.fingerprintAfter = newFP.display
            s.contentChanged = previousKnown && (s.wasAvailable || oldHash != newFP.sha256)
            appliedHash = nil
            s.elapsed = Date().timeIntervalSince(t0)
            DebugLogger.shared.log("[Live] 增量库打不开 → 降级「仅主库」 path=\(path)")
            return s
        }
        sqlite3_exec(handle, "PRAGMA journal_mode=DELETE;", nil, nil, nil)

        // 4) 校验契约（必须有 live_meta）
        guard _hasTableLocked(handle!, "live_meta") else {
            sqlite3_close(handle)
            s.isAvailable = false
            s.fingerprintAfter = newFP.display
            s.contentChanged = previousKnown && (s.wasAvailable || oldHash != newFP.sha256)
            appliedHash = nil
            s.elapsed = Date().timeIntervalSince(t0)
            DebugLogger.shared.log("[Live] 增量库缺 live_meta 表 → 降级「仅主库」 path=\(path)")
            return s
        }

        // 4b) 旧版结构（v2 及更早：`live_meta` 以 `code` 为键、无 `file` 列）→ 视为不可用。
        // 读路径若不放行这一步，查询会按 `WHERE file = ?` prepare 失败并静默返回空切片，
        // 结果就是"看起来加载成功（覆盖/行数都有），实际一条都没合并"——必须显式拦下。
        // 真正的重建交给写入路径 `_ensureWritableSchemaLocked`（下一次写入（当日K线 / 周期聚合）时 DROP 重建，无数据损失）。
        if _hasLegacySchemaLocked(handle!) {
            sqlite3_close(handle)
            s.isAvailable = false
            s.fingerprintAfter = newFP.display
            s.contentChanged = previousKnown && (s.wasAvailable || oldHash != newFP.sha256)
            appliedHash = nil
            s.elapsed = Date().timeIntervalSince(t0)
            DebugLogger.shared.log("[Live] 增量库为旧版（code 键）结构 → 视为不可用，待下次写入时重建为 file 键 path=\(path)")
            return s
        }

        db = handle
        available = true
        _loadLiveTableNamesLocked(handle!)
        _loadCoveredLocked()
        _refreshStatsLocked(handle!)
        appliedHash = newFP.sha256

        s.isAvailable = true
        s.metaCountAfter = metaCount
        s.dailyCountAfter = dailyCount
        s.latestDateAfter = latestDate
        s.earliestDateAfter = earliestDate
        s.fingerprintAfter = newFP.display
        s.contentChanged = previousKnown && (!s.wasAvailable || oldHash != newFP.sha256)
        s.elapsed = Date().timeIntervalSince(t0)

        DebugLogger.shared.log("[Live] 重载完成 reason=\(reason) 覆盖=\(metaCount)只/日线\(dailyCount)行 区间=\(earliestDate == 0 ? "-" : String(earliestDate))~\(latestDate == 0 ? "-" : String(latestDate)) 耗时=\(Self.ms(s.elapsed)) 指纹 \(s.fingerprintBefore) → \(s.fingerprintAfter) 内容变化=\(s.contentChanged)")
        return s
    }

    private func _closeLocked() {
        if let db = db {
            sqlite3_close(db)
            self.db = nil
        }
        available = false
    }

    /// 某 file 在某表的切片（走 cache；未命中则查一次并把结果（含空结果）写回 cache）
    private func _sliceLocked(file: String, table: String) -> LiveSlice {
        if let hit = cache[table]?[file] { return hit }

        var slice = LiveSlice()
        // 本地增量库表名带 `live_` 前缀（periodTables 里的 daily → live_daily）
        guard let localTable = _localTableNameLocked(table) else {
            cache[table, default: [:]][file] = slice
            return slice
        }
        let query = "SELECT date, open, high, low, close, vol, amo FROM \(localTable) WHERE file = ? ORDER BY date DESC;"
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK {
            sqlite3_bind_text(statement, 1, file, -1, SQLITE_TRANSIENT)
            while sqlite3_step(statement) == SQLITE_ROW {
                let date = Int(sqlite3_column_int64(statement, 0))
                let open = sqlite3_column_double(statement, 1)
                let high = sqlite3_column_double(statement, 2)
                let low = sqlite3_column_double(statement, 3)
                let close = sqlite3_column_double(statement, 4)
                let vol = sqlite3_column_type(statement, 5) == SQLITE_FLOAT ? sqlite3_column_double(statement, 5) : 0
                let amo = sqlite3_column_type(statement, 6) == SQLITE_FLOAT ? sqlite3_column_double(statement, 6) : 0
                slice.items.append(KlineItem(date: date, open: open, high: high, low: low,
                                             close: close, volume: vol, turnover: amo))
            }
            sqlite3_finalize(statement)
        }
        if let newest = slice.items.first, let oldest = slice.items.last {
            slice.maxDate = newest.date
            slice.minDate = oldest.date
        }
        cache[table, default: [:]][file] = slice
        return slice
    }

    /// 读 live_meta 的全部 file（覆盖集合）
    private func _loadCoveredLocked() {
        guard let db = db else { return }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT file FROM live_meta;", -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        var set = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 0) {
                set.insert(String(cString: text))
            }
        }
        covered = set
    }

    private func _hasTableLocked(_ handle: OpaquePointer, _ name: String) -> Bool {
        var statement: OpaquePointer?
        let query = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ? LIMIT 1;"
        guard sqlite3_prepare_v2(handle, query, -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, name, -1, SQLITE_TRANSIENT)
        return sqlite3_step(statement) == SQLITE_ROW
    }

    /// 取单值整数（表不存在 / 全 NULL 均返回 0）
    private func _scalarLocked(_ handle: OpaquePointer, sql: String) -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              sqlite3_column_type(statement, 0) != SQLITE_NULL else { return 0 }
        return Int(sqlite3_column_int64(statement, 0))
    }

    /// 刷新行数 / 日期区间统计（仅供状态展示与日志）。
    /// 链路 6 调试开关关闭时跳过全表 COUNT / MAX / MIN 扫描（置 0，不影响取数与合并逻辑）。
    private func _refreshStatsLocked(_ handle: OpaquePointer) {
        guard DebugPerfSwitches.chain6LiveScanEnabled else {
            metaCount = 0
            dailyCount = 0
            latestDate = 0
            earliestDate = 0
            return
        }
        metaCount = _scalarLocked(handle, sql: "SELECT COUNT(*) FROM live_meta;")
        dailyCount = _scalarLocked(handle, sql: "SELECT COUNT(*) FROM live_daily;")
        latestDate = _scalarLocked(handle, sql: "SELECT MAX(date) FROM live_daily;")
        earliestDate = _scalarLocked(handle, sql: "SELECT MIN(date) FROM live_daily;")
    }

    // MARK: - 表名映射 / 写入实现（以下均需已在 queue 上执行）

    /// 周期名（daily/weekly/…）→ 本地真实表名；本地库不含该表时返回 nil
    /// （优先 `live_<period>`，兼容早期无前缀命名）
    private func _localTableNameLocked(_ table: String) -> String? {
        if let cached = liveTableNames[table] { return cached }
        guard let handle = db else { return nil }
        let name: String?
        if _hasTableLocked(handle, "live_" + table) { name = "live_" + table }
        else if _hasTableLocked(handle, table) { name = table }
        else { name = nil }
        liveTableNames[table] = name
        return name
    }

    /// 一次性解析各周期表的本地表名（重载 / 新建后调用）
    private func _loadLiveTableNamesLocked(_ handle: OpaquePointer) {
        var map: [String: String] = [:]
        for t in Self.periodTables {
            if _hasTableLocked(handle, "live_" + t) { map[t] = "live_" + t }
            else if _hasTableLocked(handle, t) { map[t] = t }
        }
        liveTableNames = map
    }

    /// 取文本列（NULL → 空串）
    private func _textColumnLocked(_ statement: OpaquePointer?, _ index: Int32) -> String {
        guard let c = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: c)
    }

    /// 确保本地增量库可写并已打开：不存在则新建（含 schema）；半成品 / 旧版结构就地重建
    private func _ensureWritableOpenLocked() -> Bool {
        if let handle = db { return _ensureWritableSchemaLocked(handle) }
        let path = Self.writableDBPath
        var handle: OpaquePointer?
        guard sqlite3_open(path, &handle) == SQLITE_OK, let opened = handle else {
            if handle != nil { sqlite3_close(handle) }
            return false
        }
        sqlite3_exec(opened, "PRAGMA journal_mode=DELETE;", nil, nil, nil)
        guard _ensureWritableSchemaLocked(opened) else {
            sqlite3_close(opened)
            return false
        }
        db = opened
        available = true
        _loadLiveTableNamesLocked(opened)
        return true
    }

    /// 确保表结构是 v3（键为 `file`、五张周期表）：
    /// - **旧版 `code` 键**（v2 及更早）→ 丢弃重建：增量内容可由设备侧取数完全重建，无数据损失；
    /// - 其余情况一律再执行一次 `schemaSQL`（全为 `CREATE TABLE IF NOT EXISTS`，幂等）→
    ///   补齐老库缺失的新周期表（`live_quarterly` / `live_yearly`），否则写入会因缺表整体回滚。
    private func _ensureWritableSchemaLocked(_ handle: OpaquePointer) -> Bool {
        if _hasTableLocked(handle, "live_meta") && _hasLegacySchemaLocked(handle) {
            DebugLogger.shared.log("[Live] 检测到旧版（code 键）增量库 → 重建为 v3（file 键）表结构")
            guard sqlite3_exec(handle, Self.dropLegacySQL, nil, nil, nil) == SQLITE_OK else { return false }
        }
        return sqlite3_exec(handle, Self.schemaSQL, nil, nil, nil) == SQLITE_OK
    }

    /// `live_meta` 是否为旧版结构（无 `file` 列 → code 键）
    private func _hasLegacySchemaLocked(_ handle: OpaquePointer) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA table_info(live_meta);", -1, &statement, nil) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let c = sqlite3_column_text(statement, 1) else { continue }
            if String(cString: c) == "file" { return false }
        }
        return true
    }

    /// 清单日更当日K线 → 本地增量库：**先比对后写入**（单事务），全程预处理语句 + 绑定（不拼字符串 SQL），
    /// 任一步失败整体回滚。与库内完全一致（浮点容差 `upsertEpsilon`）时不写任何行、不开事务。
    /// `periodBars`（键 = `quarterly`/`yearly`）为「当期季/年 bar」，在同一事务内 UPSERT。
    /// **完整对拍 oracle**：写前比对 + 写语句（可对任意已打开的增量库 handle 执行）。
    /// ⚠️ 自 §11.34 起生产由引擎承接**整块**（`live_upsert_daily`：比对 + 写）；
    /// 本函数保留为单测对拍 oracle（`DbWriteParityTests` 同输入临时库双跑）。
    static func upsertFullOracle(handle: OpaquePointer,
                                 metas: [LiveUpsertMeta], bars: [LiveUpsertBar],
                                 periodBars: [String: [LiveUpsertBar]],
                                 updatedAt: Int) -> LiveMergeResult {
        var r = LiveMergeResult()
        guard !metas.isEmpty || !bars.isEmpty || !periodBars.isEmpty else {
            r.message = "无数据可写入"
            return r
        }

        // ① 写前判定：只保留「库里没有该 (file,date)」或「任一字段不同」的日线、live_meta 尚不存在的标的，
        //    以及库内不一致的当期季/年 bar。重复写入同一快照 → 全部为空 → 直接返回（不写库、不刷新，库文件 sha256 不变）
        let changedBars = bars.filter { !Self.rowIdentical(handle, table: "live_daily", bar: $0) }
        let newMetas = metas.filter { !Self.metaExists(handle, file: $0.file) }
        var changedPeriodBars: [(table: String, bars: [LiveUpsertBar])] = []
        for period in ["quarterly", "yearly"] {
            guard let rows = periodBars[period], !rows.isEmpty,
                  let table = Self.localTableName(handle: handle, table: period) else { continue }
            let changed = rows.filter { !Self.rowIdentical(handle, table: table, bar: $0) }
            if !changed.isEmpty { changedPeriodBars.append((table: table, bars: changed)) }
        }
        let periodRowCount = periodBars.values.reduce(0) { $0 + $1.count }
        guard !changedBars.isEmpty || !newMetas.isEmpty || !changedPeriodBars.isEmpty else {
            r.ok = true
            r.message = "无变化：日线 \(bars.count) 行 / meta \(metas.count) 条 / 当期季年 \(periodRowCount) 行均与库内一致 → 跳过写入"
            return r
        }

        return Self.upsertWriteOracle(handle: handle,
                                      newMetas: newMetas,
                                      changedBars: changedBars,
                                      changedPeriodBars: changedPeriodBars,
                                      updatedAt: updatedAt,
                                      periodRowCount: periodRowCount,
                                      totalMetaCount: metas.count,
                                      totalBarCount: bars.count)
    }

    /// 增量库行级**写语句块**（可对任意已打开的增量库 handle 执行）。
    /// ⚠️ S5（§11.33）起生产不再调用——写语句由 `db_write.py` 的 `live_upsert_daily` 承接；
    /// 本函数保留为**单测对拍 oracle**（`KlineTests/DbWriteParityTests` 在同输入临时库上双跑比对）。
    static func upsertWriteOracle(handle: OpaquePointer,
                                  newMetas: [LiveUpsertMeta],
                                  changedBars: [LiveUpsertBar],
                                  changedPeriodBars: [(table: String, bars: [LiveUpsertBar])],
                                  updatedAt: Int,
                                  periodRowCount: Int,
                                  totalMetaCount: Int,
                                  totalBarCount: Int) -> LiveMergeResult {
        var r = LiveMergeResult()
        guard sqlite3_exec(handle, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            r.message = "开启事务失败：\(String(cString: sqlite3_errmsg(handle)))"
            return r
        }
        var failed: String?

        // ② meta：补缺失标的（`INSERT OR IGNORE`：已存在的不改写，字段顺序 file,code,name,type,updated_at）
        if !newMetas.isEmpty {
            var statement: OpaquePointer?
            let sql = "INSERT OR IGNORE INTO live_meta(file,code,name,type,updated_at) VALUES(?,?,?,?,?);"
            if sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK {
                for m in newMetas {
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                    sqlite3_bind_text(statement, 1, m.file, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(statement, 2, m.code, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(statement, 3, m.name, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(statement, 4, m.type, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_int64(statement, 5, Int64(updatedAt))
                    guard sqlite3_step(statement) == SQLITE_DONE else {
                        failed = "live_meta：\(String(cString: sqlite3_errmsg(handle)))"
                        break
                    }
                    r.metaRows += Int(sqlite3_changes(handle))
                }
                sqlite3_finalize(statement)
            } else {
                failed = "live_meta 准备失败：\(String(cString: sqlite3_errmsg(handle)))"
            }
        }

        // ③ 日线：按 (file,date) UPSERT（同 date 以本次为准；字段顺序与周期表一致）
        if failed == nil && !changedBars.isEmpty {
            var statement: OpaquePointer?
            let sql = "INSERT OR REPLACE INTO live_daily(file,date,open,high,low,close,vol,amo) "
                    + "VALUES(?,?,?,?,?,?,?,?);"
            if sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK {
                for b in changedBars {
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                    sqlite3_bind_text(statement, 1, b.file, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_int64(statement, 2, Int64(b.date))
                    sqlite3_bind_double(statement, 3, b.open)
                    sqlite3_bind_double(statement, 4, b.high)
                    sqlite3_bind_double(statement, 5, b.low)
                    sqlite3_bind_double(statement, 6, b.close)
                    sqlite3_bind_double(statement, 7, b.vol)
                    sqlite3_bind_double(statement, 8, b.amo)
                    guard sqlite3_step(statement) == SQLITE_DONE else {
                        failed = "live_daily：\(String(cString: sqlite3_errmsg(handle)))"
                        break
                    }
                    r.dailyRows += Int(sqlite3_changes(handle))
                }
                sqlite3_finalize(statement)
            } else {
                failed = "live_daily 准备失败：\(String(cString: sqlite3_errmsg(handle)))"
            }
        }

        // ④ 当期季/年 bar：同一事务内按 (file,date) UPSERT（字段顺序与日线一致）
        if failed == nil {
            for item in changedPeriodBars {
                var statement: OpaquePointer?
                let sql = "INSERT OR REPLACE INTO \(item.table)(file,date,open,high,low,close,vol,amo) "
                        + "VALUES(?,?,?,?,?,?,?,?);"
                if sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK {
                    for b in item.bars {
                        sqlite3_reset(statement)
                        sqlite3_clear_bindings(statement)
                        sqlite3_bind_text(statement, 1, b.file, -1, SQLITE_TRANSIENT)
                        sqlite3_bind_int64(statement, 2, Int64(b.date))
                        sqlite3_bind_double(statement, 3, b.open)
                        sqlite3_bind_double(statement, 4, b.high)
                        sqlite3_bind_double(statement, 5, b.low)
                        sqlite3_bind_double(statement, 6, b.close)
                        sqlite3_bind_double(statement, 7, b.vol)
                        sqlite3_bind_double(statement, 8, b.amo)
                        guard sqlite3_step(statement) == SQLITE_DONE else {
                            failed = "\(item.table)：\(String(cString: sqlite3_errmsg(handle)))"
                            break
                        }
                        let n = Int(sqlite3_changes(handle))
                        if item.table == "live_quarterly" { r.quarterlyRows += n } else { r.yearlyRows += n }
                    }
                    sqlite3_finalize(statement)
                } else {
                    failed = "\(item.table) 准备失败：\(String(cString: sqlite3_errmsg(handle)))"
                }
                if failed != nil { break }
            }
        }

        if let failed = failed {
            sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
            r.message = "写入失败（已回滚）\(failed)"
            return r
        }
        guard sqlite3_exec(handle, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
            sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
            r.message = "提交失败（已回滚）：\(String(cString: sqlite3_errmsg(handle)))"
            return r
        }
        r.ok = true
        r.coveredFiles = Self.liveMetaRowCount(handle)
        r.message = "写入完成 meta新增=\(r.metaRows) 条 / daily变化=\(r.dailyRows) 行"
            + " / 季\(r.quarterlyRows)行·年\(r.yearlyRows)行"
            + "（传入 meta \(totalMetaCount) 条 / 日线 \(totalBarCount) 行 / 当期季年 \(periodRowCount) 行，其余与库内一致已跳过）覆盖=\(r.coveredFiles)只"
        return r
    }

    /// `live_meta` 行数（静态版，供 oracle 使用）。
    private static func liveMetaRowCount(_ handle: OpaquePointer) -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM live_meta;", -1, &statement, nil) == SQLITE_OK,
              let statement else { return 0 }
        defer { sqlite3_finalize(statement) }
        return sqlite3_step(statement) == SQLITE_ROW ? Int(sqlite3_column_int64(statement, 0)) : 0
    }

    /// S5（§11.34）生产路径：**写前比对 + 写语句整块下沉** `db_write.py` 的 `live_upsert_daily`。
    /// Swift 只负责打开连接 + 保证 schema（v3 迁移）+ 投影结果；**生产不再做任何 SELECT 比对**。
    private func _upsertDailyViaEngineLocked(metas: [LiveUpsertMeta], bars: [LiveUpsertBar],
                                             periodBars: [String: [LiveUpsertBar]],
                                             updatedAt: Int) -> LiveMergeResult {
        var r = LiveMergeResult()
        guard _ensureWritableOpenLocked() else {
            r.message = "本地增量库不可写（打开失败）"
            return r
        }
        let outcome = DbWriteBridge.liveUpsertDaily(
            dbPath: Self.writableDBPath,
            metas: metas.map { Self.metaJSON($0) },
            metaUpdatedAt: updatedAt,
            bars: bars.map { Self.barJSON($0) },
            periodBars: periodBars.mapValues { rows in rows.map { Self.barJSON($0) } })
        switch outcome {
        case .failure(let f):
            r.message = "写入失败（引擎）：\(f)"
            return r
        case .success(let o):
            r.ok = o.ok
            r.metaRows = o.metaRows
            r.dailyRows = o.dailyRows
            r.quarterlyRows = o.quarterlyRows
            r.yearlyRows = o.yearlyRows
            r.coveredFiles = o.coveredFiles
            r.message = o.message
            return r
        }
    }

    /// 增量 meta → 引擎入参 JSON（键名与 `db_write.py` 契约一致）。
    private static func metaJSON(_ m: LiveUpsertMeta) -> [String: Any] {
        ["file": m.file, "code": m.code, "name": m.name, "type": m.type]
    }

    /// 增量 bar → 引擎入参 JSON（键名与 `db_write.py` 契约一致）。
    private static func barJSON(_ b: LiveUpsertBar) -> [String: Any] {
        ["file": b.file, "date": b.date, "open": b.open, "high": b.high,
         "low": b.low, "close": b.close, "vol": b.vol, "amo": b.amo]
    }

    /// 浮点比对容差：仅用于「这次要不要写」，不影响写入值的精度
    private static let upsertEpsilon: Double = 1e-6

    /// 某周期表是否已有该 `(file,date)` 且 6 个数值字段与传入值一致（容差 `upsertEpsilon`）。
    /// 无该行 / 值不同 / 查询失败 → false（视为需要写入）。
    static func rowIdentical(_ handle: OpaquePointer, table: String, bar: LiveUpsertBar) -> Bool {
        var statement: OpaquePointer?
        let sql = "SELECT open,high,low,close,vol,amo FROM \(table) WHERE file = ? AND date = ?;"
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, bar.file, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(statement, 2, Int64(bar.date))
        guard sqlite3_step(statement) == SQLITE_ROW else { return false }
        return Self.nearlyEqual(sqlite3_column_double(statement, 0), bar.open)
            && Self.nearlyEqual(sqlite3_column_double(statement, 1), bar.high)
            && Self.nearlyEqual(sqlite3_column_double(statement, 2), bar.low)
            && Self.nearlyEqual(sqlite3_column_double(statement, 3), bar.close)
            && Self.nearlyEqual(sqlite3_column_double(statement, 4), bar.vol)
            && Self.nearlyEqual(sqlite3_column_double(statement, 5), bar.amo)
    }

    /// live_meta 是否已有该 file（新增判断：已有 → 不再写，避免页面变更）
    static func metaExists(_ handle: OpaquePointer, file: String) -> Bool {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT 1 FROM live_meta WHERE file = ? LIMIT 1;", -1, &statement, nil) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, file, -1, SQLITE_TRANSIENT)
        return sqlite3_step(statement) == SQLITE_ROW
    }

    private static func nearlyEqual(_ a: Double, _ b: Double) -> Bool {
        abs(a - b) < upsertEpsilon
    }

    /// 表名解析的**静态版**（无实例缓存）：`live_<t>` 优先，回落旧版无前缀 `<t>`，都没有 → nil。
    /// 与 `db_write.py` 的 `_live_table_name` 同口径（对拍由 `DbWriteParityTests` 守）。
    static func localTableName(handle: OpaquePointer, table: String) -> String? {
        func exists(_ name: String) -> Bool {
            var statement: OpaquePointer?
            let sql = "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?;"
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
                  let statement else { return false }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, name, -1, SQLITE_TRANSIENT)
            return sqlite3_step(statement) == SQLITE_ROW
        }
        if exists("live_" + table) { return "live_" + table }
        if exists(table) { return table }
        return nil
    }

    /// 裁剪增量库（单事务；表不存在则跳过）：
    /// - 日线：`DELETE ... WHERE date <= beforeDate`（主库已有 → 冗余，**行为与改动前一致**）；
    /// - 周/月/季/年：**周期感知**，只保留当期 bar（`DELETE ... WHERE date < 当期日历起始`）。
    ///   这些 bar 的 `date` = 该周期**首个交易日**（如周线 `20260928`、季线 `20260701`），
    ///   远早于「最近 N 个交易日」，若按 `date <= beforeDate` 会被误删（当期 bar 丢）；
    ///   完全不裁又会累积旧周期 bar，在后续主库更新后**遮蔽**主库正确值。故按周期边界裁。
    ///   「当期」以 `max(beforeDate, 增量库日线最新交易日)` 为参考日推算
    ///   （周：本周周一；月：本月 1 日；季：当季首月 1 日；年：当年 1 月 1 日）。
    private func _trimLocked(beforeDate: Int) -> LiveTrimResult {
        var r = LiveTrimResult()
        guard let handle = db, beforeDate > 0 else {
            r.ok = true
            r.message = "无需裁剪"
            return r
        }
        guard sqlite3_exec(handle, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            r.message = "开启事务失败：\(String(cString: sqlite3_errmsg(handle)))"
            return r
        }
        // 日线：删 `date <= beforeDate`（主库已有 → 冗余，**行为与改动前一致**）。
        // 周/月/季/年：边界取 **beforeDate（= 主库最新交易日）所在周期桶的日历起始**，删 `< 该起始`。
        //   为什么**不能**再用「增量库日线最新日」当参考（改动前的写法）：
        //   主库止于 20260828、增量库已补到 20260930 时，以 20260930 为参考 → 周锚 = 20260928
        //   → 把 0831/0907/0914/0921 这 4 根**主库根本没有**的周线一并删掉（补缺口白做）。
        //   改用 beforeDate：锚桶及其之后全部保留 —— 主库那一份是**被截断**的
        //   （8 月月线只有 0801~0828），必须由增量库覆盖。
        // S5（§11.33）：**边界由 Swift 算**（周/月/季/年的「当期日历起始」= 读侧口径，见
        // `KlinePeriod.periodDateRange`），**DELETE 语句交给引擎**；两条路径共用同一批边界。
        let written = Self.trimWriteOracle(handle: handle,
                                           items: _trimBoundsLocked(beforeDate: beforeDate))
        guard written.ok else { return written }
        r.ok = true
        r.deletedRows = written.deletedRows
        r.message = "裁剪完成：删除 \(written.deletedRows) 行"
            + "（日线 date <= \(beforeDate)；周/月/季/年 < 主库最新日 \(beforeDate) 所在周期桶起始）"
        return r
    }

    /// 裁剪边界（表名 + 边界日 + 是否含等号）——表名解析与日历推算留 Swift，两条写路径共用。
    private func _trimBoundsLocked(beforeDate: Int) -> [(table: String, bound: Int, inclusive: Bool)] {
        var out: [(table: String, bound: Int, inclusive: Bool)] = []
        for period in Self.periodTables {
            guard let table = _localTableNameLocked(period) else { continue }
            let periodStart = Self.periodCalendarStart(period, referenceDate: beforeDate)
            out.append((table: table, bound: periodStart ?? beforeDate,
                        inclusive: periodStart == nil))
        }
        return out
    }

    /// 裁剪**写语句块**（单事务 DELETE，可对任意已打开的增量库 handle 执行）。
    /// ⚠️ S5 起生产由 `db_write.py` 的 `live_trim` 承接；本函数保留为**单测对拍 oracle**。
    static func trimWriteOracle(handle: OpaquePointer,
                                items: [(table: String, bound: Int, inclusive: Bool)]) -> LiveTrimResult {
        var r = LiveTrimResult()
        guard sqlite3_exec(handle, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            r.message = "开启事务失败：\(String(cString: sqlite3_errmsg(handle)))"
            return r
        }
        var total = 0
        for item in items {
            let op = item.inclusive ? "<=" : "<"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "DELETE FROM \(item.table) WHERE date \(op) ?;",
                                     -1, &statement, nil) == SQLITE_OK else {
                sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
                r.message = "准备裁剪 \(item.table) 语句失败"
                return r
            }
            sqlite3_bind_int64(statement, 1, Int64(item.bound))
            let stepOK = sqlite3_step(statement) == SQLITE_DONE
            sqlite3_finalize(statement)
            guard stepOK else {
                sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
                r.message = "裁剪 \(item.table) 失败（已回滚）：\(String(cString: sqlite3_errmsg(handle)))"
                return r
            }
            total += Int(sqlite3_changes(handle))
        }
        guard sqlite3_exec(handle, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
            sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
            r.message = "裁剪提交失败（已回滚）"
            return r
        }
        r.ok = true
        r.deletedRows = total
        return r
    }

    /// S5 生产路径：裁剪的 DELETE 交给引擎（`live_trim`）。
    /// 引擎未就绪 → ok=false（用户 2026-10-18 拍板「先不管降级」）。
    private func _trimViaEngineLocked(beforeDate: Int) -> LiveTrimResult {
        var r = LiveTrimResult()
        guard beforeDate > 0, _ensureWritableOpenLocked() else {
            r.ok = true
            r.message = "无需裁剪"
            return r
        }
        let items = _trimBoundsLocked(beforeDate: beforeDate)
        guard !items.isEmpty else {
            r.ok = true
            r.message = "无需裁剪"
            return r
        }
        let payload = items.map { ["table": $0.table, "bound": $0.bound, "inclusive": $0.inclusive] }
        switch DbWriteBridge.liveTrim(dbPath: Self.writableDBPath, beforeDate: beforeDate,
                                      items: payload) {
        case .failure(let f):
            r.message = "裁剪失败（引擎）：\(f)"
            return r
        case .success(let o):
            r.ok = o.ok
            r.deletedRows = o.deletedRows
            r.message = o.message
            return r
        }
    }

    /// 周/月/季/年线在参考日所在**当期**的日历起始日（YYYYMMDD）：
    /// 周 = 本周周一、月 = 本月 1 日、季 = 当季首月 1 日、年 = 当年 1 月 1 日。
    /// 复用 `KlinePeriod.periodDateRange` 的既有口径；日线返回 nil（走 `<= beforeDate` 老行为）。
    private static func periodCalendarStart(_ period: String, referenceDate: Int) -> Int? {
        guard referenceDate > 0 else { return nil }
        switch period {
        case "weekly":    return KlinePeriod.periodDateRange(.weekly, date: referenceDate).0
        case "monthly":   return KlinePeriod.periodDateRange(.monthly, date: referenceDate).0
        case "quarterly": return KlinePeriod.periodDateRange(.quarterly, date: referenceDate).0
        case "yearly":    return KlinePeriod.periodDateRange(.yearly, date: referenceDate).0
        default:          return nil
        }
    }

    /// 当期周/月线本地聚合（需已在 queue 上执行）。
    /// 数据源 = 增量库日线（当期窗口内）∪ 主库日线，**同 date 以增量库为准**；
    /// 逐 file × 周期重算当期 bar，单事务「清掉非当期 → UPSERT」。
    private func _rebuildCurrentPeriodBarsLocked(referenceDate: Int,
                                                 mainDaily: [String: [KlineItem]]) -> LiveMergeResult {
        var r = LiveMergeResult()
        guard _ensureWritableOpenLocked(), let handle = db else {
            r.message = "本地增量库不可写（打开失败）"
            return r
        }
        guard referenceDate > 0 else {
            r.ok = true
            r.message = "无参考交易日 → 跳过当期周/月聚合"
            return r
        }
        guard let weeklyTable = _localTableNameLocked("weekly"),
              let monthlyTable = _localTableNameLocked("monthly") else {
            r.ok = true
            r.message = "本地缺 weekly/monthly 表 → 跳过当期周/月聚合"
            return r
        }
        let weekStart = KlinePeriod.periodDateRange(.weekly, date: referenceDate).0
        let monthStart = KlinePeriod.periodDateRange(.monthly, date: referenceDate).0
        let liveDaily = _dailyRowsLocked(handle, from: Swift.min(weekStart, monthStart), to: referenceDate)
        var files = Set(liveDaily.keys)
        files.formUnion(mainDaily.keys)

        // ① 逐 file 汇总「并集日线」（date 升序）→ 重算当期周/月 bar
        var bars: [String: [LiveUpsertBar]] = [:]
        for file in files {
            var byDate: [Int: LiveIncrementRow] = [:]
            for m in mainDaily[file] ?? [] {
                byDate[m.date] = LiveIncrementRow(file: file, date: m.date, open: m.open, high: m.high,
                                                  low: m.low, close: m.close, vol: m.volume, amo: m.turnover)
            }
            for l in liveDaily[file] ?? [] { byDate[l.date] = l }
            let rows = byDate.values.sorted { $0.date < $1.date }
            guard !rows.isEmpty else { continue }
            for (period, start) in [("weekly", weekStart), ("monthly", monthStart)] {
                let win = rows.filter { $0.date >= start }
                guard let first = win.first, let last = win.last else { continue }
                var high = first.high, low = first.low, vol = 0.0, amo = 0.0
                for row in win {
                    high = Swift.max(high, row.high)
                    low = Swift.min(low, row.low)
                    vol += row.vol
                    amo += row.amo
                }
                bars[period, default: []].append(
                    LiveUpsertBar(file: file, date: first.date, open: first.open, high: high, low: low,
                                  close: last.close, vol: vol, amo: amo))
            }
        }

        // ② 单事务：清掉非当期 bar → UPSERT（只写与库内不一致的行，重复跑不写库）
        guard sqlite3_exec(handle, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            r.message = "开启事务失败：\(String(cString: sqlite3_errmsg(handle)))"
            return r
        }
        var failed: String?
        var deleted = 0
        var weeklyRows = 0
        var monthlyRows = 0
        for (period, table, start) in [("weekly", weeklyTable, weekStart), ("monthly", monthlyTable, monthStart)] {
            // 历史周期由主库提供：留在增量库会在主库更新后遮蔽主库正确值
            guard sqlite3_exec(handle, "DELETE FROM \(table) WHERE date < \(start);", nil, nil, nil) == SQLITE_OK else {
                failed = "清理 \(table)：\(String(cString: sqlite3_errmsg(handle)))"
                break
            }
            deleted += Int(sqlite3_changes(handle))
            var statement: OpaquePointer?
            let sql = "INSERT OR REPLACE INTO \(table)(file,date,open,high,low,close,vol,amo) VALUES(?,?,?,?,?,?,?,?);"
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
                failed = "准备写入 \(table) 失败：\(String(cString: sqlite3_errmsg(handle)))"
                break
            }
            var written = 0
            for bar in bars[period] ?? [] where !Self.rowIdentical(handle, table: table, bar: bar) {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                sqlite3_bind_text(statement, 1, bar.file, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(statement, 2, Int64(bar.date))
                sqlite3_bind_double(statement, 3, bar.open)
                sqlite3_bind_double(statement, 4, bar.high)
                sqlite3_bind_double(statement, 5, bar.low)
                sqlite3_bind_double(statement, 6, bar.close)
                sqlite3_bind_double(statement, 7, bar.vol)
                sqlite3_bind_double(statement, 8, bar.amo)
                guard sqlite3_step(statement) == SQLITE_DONE else {
                    failed = "写入 \(table) 失败：\(String(cString: sqlite3_errmsg(handle)))"
                    break
                }
                written += 1
            }
            sqlite3_finalize(statement)
            if failed != nil { break }
            if period == "weekly" { weeklyRows = written } else { monthlyRows = written }
        }
        if let failed = failed {
            sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
            r.message = "当期周/月聚合失败（已回滚）：\(failed)"
            return r
        }
        guard sqlite3_exec(handle, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
            sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
            r.message = "当期周/月聚合提交失败（已回滚）：\(String(cString: sqlite3_errmsg(handle)))"
            return r
        }
        r.ok = true
        r.weeklyRows = weeklyRows
        r.monthlyRows = monthlyRows
        r.coveredFiles = _scalarLocked(handle, sql: "SELECT COUNT(*) FROM live_meta;")
        r.message = "当期周/月聚合完成（参考日 \(referenceDate) 周起始 \(weekStart) 月起始 \(monthStart)）："
            + "周线写 \(weeklyRows) 行 / 月线写 \(monthlyRows) 行（候选 \(files.count) 只，清理非当期 \(deleted) 行）"
        return r
    }

    /// 缺口区间的**周/月/季/年**聚合（需已在 queue 上执行）。与 `_rebuildCurrentPeriodBarsLocked` 的区别：
    /// 以 **`mainLatest` 所在周期桶的日历起始** 为锚，把锚桶及其之后**所有**周期桶逐桶重算
    /// （不是只算一根）。数据源两类：
    ///   - 周/月：日线桶内聚合，输入 = 「主库日线 ∪ 增量库日线，同 date 以增量库为准」；
    ///   - 季/年：**不读整年日线**。锚桶那一根取主库的**当期基期 bar**（导入时点快照，只聚到
    ///     `mainLatest`）再**叠加**桶内缺口日线；锚桶之后的桶若出现（跨季/跨年）没有基期，
    ///     就纯用缺口日线聚合 —— 那些行本来就在增量库里，无需碰主库。
    /// 合并口径与 [WatchlistSyncManager.mergePeriodBar] 一致：`open` 取基期、`high/low` 取极值、
    /// `close` 取末行、`vol/amo` 累加，bar 的 `date` 取基期（= 该周期首个交易日）。
    /// 单事务「整表清空后按桶重写」。
    private func _rebuildGapPeriodsLocked(mainLatest: Int, referenceDate: Int,
                                          anchorByFile: [String: Int],
                                          mainDaily: [String: [KlineItem]],
                                          mainPeriodBars: [String: [String: KlineItem]]) -> LiveMergeResult {
        var r = LiveMergeResult()
        guard _ensureWritableOpenLocked(), let handle = db else {
            r.message = "本地增量库不可写（打开失败）"
            return r
        }
        // §11.46：锚点改为**按 file 各自锚点日**（`anchorByFile`）；缺省仍用全局 `mainLatest`（旧行为）
        let minAnchor = anchorByFile.values.min() ?? mainLatest
        guard mainLatest > 0, minAnchor > 0, referenceDate >= minAnchor else {
            r.ok = true
            r.message = "无缺口区间（主库 \(mainLatest) / 参考日 \(referenceDate)）→ 跳过周期桶聚合"
            return r
        }
        guard let weeklyTable = _localTableNameLocked("weekly"),
              let monthlyTable = _localTableNameLocked("monthly"),
              let quarterlyTable = _localTableNameLocked("quarterly"),
              let yearlyTable = _localTableNameLocked("yearly") else {
            r.ok = true
            r.message = "本地缺周/月/季/年表 → 跳过周期桶聚合"
            return r
        }
        // 增量库日线的读取下界 = **最落后锚点所在的年起始**（各 file 的桶都不早于它）
        guard let lo = Self.periodCalendarStart("yearly", referenceDate: minAnchor) else {
            r.ok = true
            r.message = "锚桶起始日解析失败 → 跳过周期桶聚合"
            return r
        }

        // ① 逐 file：并集日线（date 升序）→ 按周期桶分组 → 逐桶算 bar
        let liveDaily = _dailyRowsLocked(handle, from: lo, to: referenceDate)
        var files = Set(liveDaily.keys)
        files.formUnion(mainDaily.keys)
        if let q = mainPeriodBars["quarterly"] { files.formUnion(q.keys) }
        if let y = mainPeriodBars["yearly"] { files.formUnion(y.keys) }
        var bars: [String: [LiveUpsertBar]] = [:]
        for file in files {
            // §11.46：**该 file 自己的锚点日** → 4 个周期桶起始（周 = 周一、月 = 1 日、
            // 季 = 当季首月 1 日、年 = 当年 1 月 1 日）；缺省回退全局 mainLatest（旧行为）
            let anchorDay = anchorByFile[file] ?? mainLatest
            guard let wA = Self.periodCalendarStart("weekly", referenceDate: anchorDay),
                  let mA = Self.periodCalendarStart("monthly", referenceDate: anchorDay),
                  let qA = Self.periodCalendarStart("quarterly", referenceDate: anchorDay),
                  let yA = Self.periodCalendarStart("yearly", referenceDate: anchorDay) else { continue }
            let anchors: [(period: String, table: String, start: Int)] = [
                ("weekly", weeklyTable, wA), ("monthly", monthlyTable, mA),
                ("quarterly", quarterlyTable, qA), ("yearly", yearlyTable, yA),
            ]
            var byDate: [Int: LiveIncrementRow] = [:]
            for m in mainDaily[file] ?? [] {
                byDate[m.date] = LiveIncrementRow(file: file, date: m.date, open: m.open, high: m.high,
                                                  low: m.low, close: m.close, vol: m.volume, amo: m.turnover)
            }
            for l in liveDaily[file] ?? [] { byDate[l.date] = l }
            let rows = byDate.values.sorted { $0.date < $1.date }
            for anchor in anchors {
                let win = rows.filter { $0.date >= anchor.start }
                // 主库该周期的**当期基期 bar**（只有锚桶会有；季/年靠它避免读整年日线）
                let base = mainPeriodBars[anchor.period]?[file]
                let baseBucket = base.flatMap {
                    Self.periodCalendarStart(anchor.period, referenceDate: $0.date)
                }
                guard !win.isEmpty || base != nil else { continue }
                // 按「该行所属周期桶的日历起始」分组（同一桶内的日线聚成一根 bar）
                var buckets: [Int: [LiveIncrementRow]] = [:]
                for row in win {
                    guard let bucket = Self.periodCalendarStart(anchor.period, referenceDate: row.date) else { continue }
                    buckets[bucket, default: []].append(row)
                }
                // 基期桶可能**一根缺口日线都没有**（如周/月的锚桶、停牌股）→ 也要产出（值 = 基期）
                if let baseBucket = baseBucket, baseBucket >= anchor.start, buckets[baseBucket] == nil {
                    buckets[baseBucket] = []
                }
                for (bucket, group) in buckets {
                    let sorted = group.sorted { $0.date < $1.date }
                    if let base = base, baseBucket == bucket {
                        // 主库当期 bar ⊕ 缺口日线（口径同 WatchlistSyncManager.mergePeriodBar）。
                        // ⚠️ 只能叠加 `date > mainLatest` 的行：基期 bar 是「该周期起始日 → mainLatest」的
                        //    聚合快照，已经含了主库日线窗口（`0801~0828`）那些行；若把 `sorted` 全加进去
                        //    会把 8 月整月重复累加（实测季线 vol 多 1,362,394,878、年线同理），价格字段
                        //    取极值/末值不受影响，所以只看 close 是查不出这个错的。
                        let gapRows = sorted.filter { $0.date > mainLatest }
                        var high = base.high, low = base.low
                        var vol = base.volume, amo = base.turnover
                        for row in gapRows {
                            high = Swift.max(high, row.high)
                            low = Swift.min(low, row.low)
                            vol += row.vol
                            amo += row.amo
                        }
                        bars[anchor.period, default: []].append(
                            LiveUpsertBar(file: file, date: base.date, open: base.open, high: high, low: low,
                                          close: gapRows.last?.close ?? base.close, vol: vol, amo: amo))
                    } else {
                        guard let first = sorted.first, let last = sorted.last else { continue }
                        var high = first.high, low = first.low, vol = 0.0, amo = 0.0
                        for row in sorted {
                            high = Swift.max(high, row.high)
                            low = Swift.min(low, row.low)
                            vol += row.vol
                            amo += row.amo
                        }
                        // bar 的 date = 该周期**首个交易日**（主库同约定）
                        bars[anchor.period, default: []].append(
                            LiveUpsertBar(file: file, date: first.date, open: first.open, high: high, low: low,
                                          close: last.close, vol: vol, amo: amo))
                    }
                }
            }
        }

        // ② 单事务：**整表清空后按桶重写**（只留下本次重算的锚桶及之后各桶）。
        //   为什么是整表而不是 `date < 锚桶起始`：
        //   历史上生成端给「当期」bar 的 date 用的是**当天**（实测 live_weekly 曾全是 20260930），
        //   而正确约定是「周期内首个交易日」（20260928）。若只删锚桶之前，
        //   那根 date=20260930 的陈旧行会与本次重算出的 date=20260928 **并存**
        //   → 查询层 merge 按 date 去重，两根都在 → 同一周显示两根。
        //   锚桶之前的 bar 对应主库完整区间（本就该由 trim 清掉），一并清除同样无害。
        guard sqlite3_exec(handle, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            r.message = "开启事务失败：\(String(cString: sqlite3_errmsg(handle)))"
            return r
        }
        var failed: String?
        var deleted = 0
        var weeklyRows = 0
        var monthlyRows = 0
        var quarterlyRows = 0
        var yearlyRows = 0
        // 写阶段只需「周期名 + 表名」（桶起始日已按 file 各自算完，结果落在 `bars[period]` 里）
        let writeTargets: [(period: String, table: String)] = [
            ("weekly", weeklyTable), ("monthly", monthlyTable),
            ("quarterly", quarterlyTable), ("yearly", yearlyTable),
        ]
        for anchor in writeTargets {
            guard sqlite3_exec(handle, "DELETE FROM \(anchor.table);",
                               nil, nil, nil) == SQLITE_OK else {
                failed = "清理 \(anchor.table)：\(String(cString: sqlite3_errmsg(handle)))"
                break
            }
            deleted += Int(sqlite3_changes(handle))
            var statement: OpaquePointer?
            let sql = "INSERT OR REPLACE INTO \(anchor.table)(file,date,open,high,low,close,vol,amo) VALUES(?,?,?,?,?,?,?,?);"
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
                failed = "准备写入 \(anchor.table) 失败：\(String(cString: sqlite3_errmsg(handle)))"
                break
            }
            // 表刚被清空 → 无需再比对（`rowIdentical` 恒为 false），直接全量写入
            var written = 0
            for bar in bars[anchor.period] ?? [] {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                sqlite3_bind_text(statement, 1, bar.file, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(statement, 2, Int64(bar.date))
                sqlite3_bind_double(statement, 3, bar.open)
                sqlite3_bind_double(statement, 4, bar.high)
                sqlite3_bind_double(statement, 5, bar.low)
                sqlite3_bind_double(statement, 6, bar.close)
                sqlite3_bind_double(statement, 7, bar.vol)
                sqlite3_bind_double(statement, 8, bar.amo)
                guard sqlite3_step(statement) == SQLITE_DONE else {
                    failed = "写入 \(anchor.table) 失败：\(String(cString: sqlite3_errmsg(handle)))"
                    break
                }
                written += 1
            }
            sqlite3_finalize(statement)
            if failed != nil { break }
            switch anchor.period {
            case "weekly":    weeklyRows = written
            case "monthly":   monthlyRows = written
            case "quarterly": quarterlyRows = written
            default:          yearlyRows = written
            }
        }
        if let failed = failed {
            sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
            r.message = "缺口周期聚合失败（已回滚）：\(failed)"
            return r
        }
        guard sqlite3_exec(handle, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
            sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
            r.message = "缺口周期聚合提交失败（已回滚）：\(String(cString: sqlite3_errmsg(handle)))"
            return r
        }
        r.ok = true
        r.weeklyRows = weeklyRows
        r.monthlyRows = monthlyRows
        r.quarterlyRows = quarterlyRows
        r.yearlyRows = yearlyRows
        r.coveredFiles = _scalarLocked(handle, sql: "SELECT COUNT(*) FROM live_meta;")
        r.message = "缺口周期聚合完成（主库最新 \(mainLatest) 参考日 \(referenceDate)"
            + " 锚 逐只 \(minAnchor)~\(anchorByFile.values.max() ?? mainLatest)）："
            + "周线 \(weeklyRows) / 月线 \(monthlyRows) / 季线 \(quarterlyRows) / 年线 \(yearlyRows) 行"
            + "（候选 \(files.count) 只，清空旧 bar \(deleted) 行）"
        return r
    }

    /// 读日线在 `[from, to]` 区间内的行，按 `file` 分组（每组 date 升序）；无表 / 区间非法 → 空
    private func _dailyRowsLocked(_ handle: OpaquePointer, from: Int, to: Int) -> [String: [LiveIncrementRow]] {
        guard from > 0, to >= from, let table = _localTableNameLocked("daily") else { return [:] }
        var statement: OpaquePointer?
        let sql = "SELECT file,date,open,high,low,close,vol,amo FROM \(table) "
            + "WHERE date >= ? AND date <= ? ORDER BY file, date ASC;"
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(from))
        sqlite3_bind_int64(statement, 2, Int64(to))
        var out: [String: [LiveIncrementRow]] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            let row = LiveIncrementRow(file: _textColumnLocked(statement, 0),
                                       date: Int(sqlite3_column_int64(statement, 1)),
                                       open: sqlite3_column_double(statement, 2),
                                       high: sqlite3_column_double(statement, 3),
                                       low: sqlite3_column_double(statement, 4),
                                       close: sqlite3_column_double(statement, 5),
                                       vol: sqlite3_column_double(statement, 6),
                                       amo: sqlite3_column_double(statement, 7))
            out[row.file, default: []].append(row)
        }
        return out
    }

    /// 一次读全五表（供 MainDBMerger 在主库侧回写；避免跨队列嵌套）
    private func _allIncrementRowsLocked() -> LiveIncrementSnapshot {
        var snap = LiveIncrementSnapshot()
        guard let handle = db else { return snap }
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(handle, "SELECT file,code,name,type FROM live_meta;", -1, &statement, nil) == SQLITE_OK {
            while sqlite3_step(statement) == SQLITE_ROW {
                snap.meta.append(LiveIncrementMeta(file: _textColumnLocked(statement, 0),
                                                   code: _textColumnLocked(statement, 1),
                                                   name: _textColumnLocked(statement, 2),
                                                   type: _textColumnLocked(statement, 3)))
            }
            sqlite3_finalize(statement)
        }
        snap.daily = _readRowsLocked(handle, period: "daily")
        snap.weekly = _readRowsLocked(handle, period: "weekly")
        snap.monthly = _readRowsLocked(handle, period: "monthly")
        snap.quarterly = _readRowsLocked(handle, period: "quarterly")
        snap.yearly = _readRowsLocked(handle, period: "yearly")
        return snap
    }

    /// 读某周期表全部行（无该表 → 空数组）
    private func _readRowsLocked(_ handle: OpaquePointer, period: String) -> [LiveIncrementRow] {
        guard let table = _localTableNameLocked(period) else { return [] }
        var statement: OpaquePointer?
        let sql = "SELECT file,date,open,high,low,close,vol,amo FROM \(table) ORDER BY date ASC;"
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        var rows: [LiveIncrementRow] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(LiveIncrementRow(
                file: _textColumnLocked(statement, 0),
                date: Int(sqlite3_column_int64(statement, 1)),
                open: sqlite3_column_double(statement, 2),
                high: sqlite3_column_double(statement, 3),
                low: sqlite3_column_double(statement, 4),
                close: sqlite3_column_double(statement, 5),
                vol: sqlite3_column_double(statement, 6),
                amo: sqlite3_column_double(statement, 7)))
        }
        return rows
    }

    /// 最新 limit 个不同交易日（date 降序）
    private func _newestDatesLocked(limit: Int) -> [Int] {
        guard let handle = db, limit > 0, let table = _localTableNameLocked("daily") else { return [] }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT DISTINCT date FROM \(table) ORDER BY date DESC LIMIT ?;",
                                 -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(limit))
        var out: [Int] = []
        while sqlite3_step(statement) == SQLITE_ROW { out.append(Int(sqlite3_column_int64(statement, 0))) }
        return out
    }

    /// 内部写入（当日K线 / 周期聚合 / 裁剪）之后刷新缓存、行数与**自身指纹**：
    /// 刷新 fp 是为了不让 5 分钟指纹轮询把自己的写入当成「外部写入」再触发一次重载；
    /// 内容变化判定另用 `appliedHash`（此处**不更新**，留给随后的 reloadAsync 统一发布）。
    private func _refreshAfterInternalWriteLocked(reason: String) {
        guard let handle = db else { return }
        cache.removeAll()
        _loadCoveredLocked()
        _loadLiveTableNamesLocked(handle)
        _refreshStatsLocked(handle)
        // 只有「写入前已发布过内容」时才刷新 fp（用于抑制 5 分钟轮询误判为外部写入）；
        // 首次新建 / 修复损坏库时保留旧（nil）指纹，让随后的 reloadAsync 能侦测到「不可用 → 可用」的变化。
        if appliedHash != nil {
            fp = Self.fullFingerprint(ofPath: Self.writableDBPath)
        }
        let meta = metaCount, daily = dailyCount, latest = latestDate, earliest = earliestDate
        let fpDisplay = fp?.display ?? "-"
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let snapshot = LiveStatusSnapshot(
                isAvailable: true,
                fingerprint: fpDisplay,
                metaCount: meta,
                dailyCount: daily,
                latestDate: latest,
                earliestDate: earliest,
                reloadCount: self.reloadCount,
                path: Self.writableDBPath)
            if self.status.fingerprint != snapshot.fingerprint || self.status.metaCount != snapshot.metaCount {
                self.status = snapshot
            }
            DebugLogger.shared.log("[Live] \(reason)：覆盖=\(meta)只/日线\(daily)行 区间=\(earliest == 0 ? "-" : String(earliest))~\(latest == 0 ? "-" : String(latest)) 指纹=\(fpDisplay)（已同步 fp，待 reload 统一发布）")
        }
    }

    // MARK: - 主线程发布

    /// 把摘要发布到主线程（@Published 信号 + 热重载通知）
    private func _publishSummary(_ summary: LiveReloadSummary, notify: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.isAvailable != summary.isAvailable { self.isAvailable = summary.isAvailable }
            if self.fingerprint != summary.fingerprintAfter { self.fingerprint = summary.fingerprintAfter }
            if notify { self.reloadCount += 1 }
            self.status = LiveStatusSnapshot(
                isAvailable: summary.isAvailable,
                fingerprint: summary.fingerprintAfter,
                metaCount: summary.metaCountAfter,
                dailyCount: summary.dailyCountAfter,
                latestDate: summary.latestDateAfter,
                earliestDate: summary.earliestDateAfter,
                reloadCount: self.reloadCount,
                path: Self.writableDBPath)
            guard notify else { return }
            self.reloadSubject.send(summary)
        }
    }

    /// 当前状态 JSON（**须在主线程调用**，避免与状态写入竞争）
    func currentStatusJSON() -> String {
        let s = status
        return "{\"available\":\(s.isAvailable ? "true" : "false")"
            + ",\"fingerprint\":\"\(s.fingerprint)\""
            + ",\"metaCount\":\(s.metaCount)"
            + ",\"dailyCount\":\(s.dailyCount)"
            + ",\"latestDate\":\(s.latestDate)"
            + ",\"earliestDate\":\(s.earliestDate)"
            + ",\"reloadCount\":\(s.reloadCount)"
            + ",\"path\":\"\(s.path)\"}"
    }

    // MARK: - 指纹工具

    /// 快速键：只读文件属性（每次定时检查走这里，不读文件内容）
    private static func quickKey(ofPath path: String) -> (size: Int64, mtime: TimeInterval)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return (size, mtime)
    }

    /// 完整指纹：(size, mtime) + 内容 sha256（mmap 读取，避免整file进内存）
    /// 链路 6 调试开关关闭时跳过整文件 SHA-256，改用 size/mtime 合成快速指纹（重启后生效）。
    private static func fullFingerprint(ofPath path: String) -> LiveDBFingerprint? {
        guard let quick = quickKey(ofPath: path) else { return nil }
        var result = LiveDBFingerprint(size: quick.size, mtime: quick.mtime, sha256: nil)
        guard DebugPerfSwitches.chain6LiveScanEnabled else {
            result.sha256 = "quick-\(quick.size)-\(Int(quick.mtime))"
            return result
        }
        if let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) {
            result.sha256 = sha256Hex(data)
        }
        return result
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func ms(_ interval: TimeInterval) -> String {
        String(format: "%.0fms", interval * 1000)
    }
}