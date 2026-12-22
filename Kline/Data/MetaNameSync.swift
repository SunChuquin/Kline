//
//  MetaNameSync.swift
//  Kline
//
//  每日首次打开 App：后台通过腾讯批量行情接口刷新全部标的名称（只更新主库 meta.name）。
//  设计约束：
//  1) 沙盒持久化：Documents/meta_name_sync.json 记录最近一次成功执行日期（YYYYMMDD）与统计，
//     同日不再重复执行；
//  2) 联网检查：执行前先用 NWPathMonitor 在后台探测联网状态（最多等 1.5s），未联网直接跳过，
//     不发任何网络请求、不阻塞主线程；
//  3) 批量取名称：https://qt.gtimg.cn/q=sh600000,sz000001,...（GBK），每批 80 只、6 并发、失败重试 1 次；
//  4) 仅名称真实变化才事务更新主库 meta.name（SQL 带 id + file + oldName 条件防主库重排误写）；
//     无名称变更不写库；更新后同步刷新内存 metaList 与行情行缓存文本，不触发 K 线重算。
//

import Foundation
import UIKit
import Combine
import Network
import CoreFoundation
import SQLite3

// MARK: - 对外数据契约

/// 一条 meta.name 变更（oldName 用于 SQL 条件校验，避免主库替换后 meta.id 重排误写）
nonisolated struct MetaNameChange: Sendable {
    let id: Int
    let file: String
    let oldName: String
    let newName: String
}

/// Documents/meta_name_sync.json 持久化结构
nonisolated struct MetaNameSyncState: Codable, Sendable {
    var lastRunDate: String
    var lastRunAt: String
    var checked: Int
    var fetched: Int
    var updated: Int
    var failedBatches: Int
    var batches: Int
    var notes: String?
}

// MARK: - 每日名称同步

@MainActor
enum MetaNameSync {

    // MARK: 主线程生命周期状态

    private static var started = false
    private static var dbReadyCancellable: AnyCancellable?
    private static var foregroundObserver: NSObjectProtocol?

    /// 启动每日名称同步（幂等）：等待主库就绪后触发一次；回前台也检查（跨天保活场景）由每日记录去重
    static func start() {
        guard !started else { return }
        started = true
        if DatabaseManager.shared.isLoaded {
            workQueue.async { runDailyIfNeeded(reason: "启动") }
        } else {
            dbReadyCancellable = DatabaseManager.shared.$isLoaded
                .filter { $0 }
                .first()
                .receive(on: DispatchQueue.main)
                .sink { _ in
                    workQueue.async { runDailyIfNeeded(reason: "主库就绪") }
                }
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main) { _ in
                workQueue.async { runDailyIfNeeded(reason: "回前台") }
            }
    }

    // MARK: 后台执行（nonisolated）

    nonisolated private static let workQueue = DispatchQueue(label: "com.sunck.kline.metanamesync",
                                                             qos: .utility)

    nonisolated private static let stateFileName = "meta_name_sync.json"

    nonisolated private static var stateURL: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent(stateFileName)
    }

    nonisolated private static func todayString() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd"
        return f.string(from: Date())
    }

    nonisolated private static func loadState() -> MetaNameSyncState? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return try? JSONDecoder().decode(MetaNameSyncState.self, from: data)
    }

    @discardableResult
    nonisolated private static func saveState(_ state: MetaNameSyncState) -> Bool {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(state) else { return false }
        do {
            try data.write(to: stateURL, options: .atomic)
            return true
        } catch {
            DebugLogger.shared.log("[MetaNameSync] 写入 \(stateFileName) 失败：\(error.localizedDescription)")
            return false
        }
    }

    /// 后台综合任务：日期去重 → 联网检查 → 读 meta → 腾讯批量取名称 → 比对 → 仅变更时更新主库 → 写日期记录
    nonisolated private static func runDailyIfNeeded(reason: String) {
        let today = todayString()
        if let state = loadState(), state.lastRunDate == today {
            DebugLogger.shared.log("[MetaNameSync] 今日（\(today)）已执行，跳过（来源=\(reason)）")
            return
        }
        guard isNetworkAvailable() else {
            DebugLogger.shared.log("[MetaNameSync] 未联网/网络不可用 → 跳过今日名称更新（来源=\(reason)）")
            return
        }
        guard let rows = readMetaRows(), !rows.isEmpty else {
            DebugLogger.shared.log("[MetaNameSync] 主库 meta 尚未就绪 → 跳过（来源=\(reason)）")
            return
        }

        var targets: [(symbol: String, row: MetaNameRow)] = []
        var seen = Set<String>()
        var unsupported = 0
        for row in rows {
            guard let symbol = quoteSymbol(for: row) else {
                unsupported += 1
                continue
            }
            if seen.contains(symbol) { continue }
            seen.insert(symbol)
            targets.append((symbol, row))
        }
        guard !targets.isEmpty else {
            DebugLogger.shared.log("[MetaNameSync] 无可映射的腾讯代码（meta \(rows.count) 只均不支持）→ 跳过")
            return
        }

        let startedAt = Date()
        DebugLogger.shared.log("[MetaNameSync] 开始每日名称更新（来源=\(reason)）：meta \(rows.count) 只，腾讯可映射 \(targets.count) 只，不支持 \(unsupported) 只")
        let fetchResult = fetchAllNames(symbols: targets.map { $0.symbol })
        var changes: [MetaNameChange] = []
        var fetched = 0
        for t in targets {
            guard let newName = fetchResult.names[t.symbol], !newName.isEmpty else { continue }
            fetched += 1
            if newName != t.row.name {
                changes.append(MetaNameChange(id: t.row.id, file: t.row.file,
                                              oldName: t.row.name, newName: newName))
            }
        }
        let elapsed = String(format: "%.2f", Date().timeIntervalSince(startedAt))

        if fetched == 0 {
            DebugLogger.shared.log("[MetaNameSync] 腾讯名称拉取失败（批次 \(fetchResult.batches)，失败 \(fetchResult.failed)，耗时 \(elapsed)s）→ 不写库、不落日期记录，下次打开重试")
            return
        }

        var updatedCount = 0
        if changes.isEmpty {
            DebugLogger.shared.log("[MetaNameSync] 名称无变更（拉取 \(fetched)/\(targets.count)，失败批次 \(fetchResult.failed)，耗时 \(elapsed)s）→ 跳过写库")
        } else {
            let preview = changes.prefix(8).map { "\($0.oldName)→\($0.newName)" }.joined(separator: "，")
            DebugLogger.shared.log("[MetaNameSync] 检测到 \(changes.count) 只名称变更：\(preview)\(changes.count > 8 ? " …" : "") → 更新主库 meta.name")
            let sem = DispatchSemaphore(value: 0)
            let box = MetaNameBox<Result<Int, String>>()
            DispatchQueue.main.async {
                DatabaseManager.shared.applyMetaNameChanges(changes) { result in
                    box.set(result)
                    sem.signal()
                }
            }
            let waited = sem.wait(timeout: .now() + 25)
            guard waited == .success, let result = box.get() else {
                DebugLogger.shared.log("[MetaNameSync] 等待主库更新超时 → 不落日期记录，下次打开重试")
                return
            }
            switch result {
            case .failure(let err):
                DebugLogger.shared.log("[MetaNameSync] 更新主库 meta.name 失败：\(err) → 不落日期记录，下次打开重试")
                return
            case .success(let n):
                updatedCount = n
                DebugLogger.shared.log("[MetaNameSync] 主库 meta.name 已更新 \(n) 行（耗时 \(elapsed)s）")
            }
        }

        let state = MetaNameSyncState(
            lastRunDate: today,
            lastRunAt: ISO8601DateFormatter().string(from: Date()),
            checked: targets.count,
            fetched: fetched,
            updated: updatedCount,
            failedBatches: fetchResult.failed,
            batches: fetchResult.batches,
            notes: "unsupported=\(unsupported) elapsed=\(elapsed)s")
        if saveState(state) {
            DebugLogger.shared.log("[MetaNameSync] 今日执行记录已写入 Documents/\(stateFileName)（checked=\(targets.count) fetched=\(fetched) updated=\(updatedCount) failedBatches=\(fetchResult.failed)）")
        }
    }

    // MARK: 联网状态检查

    nonisolated private static func isNetworkAvailable(timeout: TimeInterval = 1.5) -> Bool {
        let monitor = NWPathMonitor()
        let sem = DispatchSemaphore(value: 0)
        let box = MetaNameOnceBox()
        monitor.pathUpdateHandler = { path in
            if path.status == .satisfied {
                if box.setIfFirst(true) { sem.signal() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.sunck.kline.metanamesync.path"))
        let ok = sem.wait(timeout: .now() + timeout) == .success
        monitor.cancel()
        return ok && (box.value ?? false)
    }

    // MARK: 读取主库 meta

    nonisolated private static func readMetaRows() -> [MetaNameRow]? {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let path = docs.appendingPathComponent("tdx.db").path
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let db = handle else {
            if handle != nil { sqlite3_close(handle) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, file, code, name FROM meta ORDER BY id;", -1, &stmt, nil) == SQLITE_OK else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        var rows: [MetaNameRow] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = Int(sqlite3_column_int64(stmt, 0))
            let file = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let code = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
            let name = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
            rows.append(MetaNameRow(id: id, file: file, code: code, name: name))
        }
        return rows
    }

    /// file（如 SH#600000）→ 腾讯代码（sh600000）；仅支持 SH/SZ/BJ 且代码为 6 位数字
    nonisolated private static func quoteSymbol(for row: MetaNameRow) -> String? {
        let parts = row.file.split(separator: "#", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        let mkt = parts[0].uppercased()
        guard mkt == "SH" || mkt == "SZ" || mkt == "BJ" else { return nil }
        let digits = parts[1].filter { $0.isNumber }
        guard digits.count == 6 else { return nil }
        return mkt.lowercased() + digits
    }

    // MARK: 腾讯批量取名称

    nonisolated private static func fetchAllNames(symbols: [String]) -> (names: [String: String], batches: Int, failed: Int) {
        let batchSize = 80
        var batches: [[String]] = []
        var i = 0
        while i < symbols.count {
            let end = min(i + batchSize, symbols.count)
            batches.append(Array(symbols[i..<end]))
            i = end
        }
        let collector = MetaNameCollector()
        let queue = DispatchQueue(label: "com.sunck.kline.metanamesync.fetch",
                                  qos: .utility, attributes: .concurrent)
        let group = DispatchGroup()
        for batch in batches {
            group.enter()
            queue.async {
                let got = fetchBatch(batch, timeout: 7, retries: 1)
                collector.merge(got)
                group.leave()
            }
        }
        group.wait()
        let snap = collector.snapshot()
        return (snap.names, batches.count, snap.failed)
    }

    nonisolated private static func fetchBatch(_ symbols: [String], timeout: TimeInterval, retries: Int) -> [String: String]? {
        let joined = symbols.joined(separator: ",")
        guard let url = URL(string: "https://qt.gtimg.cn/q=" + joined) else { return nil }
        for attempt in 0...retries {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.4 * Double(attempt)) }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
            req.httpMethod = "GET"
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 15_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148",
                         forHTTPHeaderField: "User-Agent")
            let sem = DispatchSemaphore(value: 0)
            let box = MetaNameBox<[String: String]?>()
            URLSession.shared.dataTask(with: req) { data, resp, err in
                var parsed: [String: String]?
                if err == nil,
                   let data = data,
                   let http = resp as? HTTPURLResponse,
                   (200..<300).contains(http.statusCode) {
                    parsed = parseTencentNames(decodeGBK(data))
                }
                box.set(parsed)
                sem.signal()
            }.resume()
            let waited = sem.wait(timeout: .now() + timeout + 3)
            if waited == .success, let outer = box.get(), let parsed = outer, !parsed.isEmpty {
                return parsed
            }
        }
        return nil
    }

    nonisolated private static func decodeGBK(_ data: Data) -> String {
        let cfEnc = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let enc = String.Encoding(rawValue: cfEnc)
        return String(data: data, encoding: enc)
            ?? String(data: data, encoding: .utf8)
            ?? String(decoding: data, as: UTF8.self)
    }

    /// 解析 qt.gtimg.cn 批量报价响应：v_sh600010="1~包钢股份~600010~..."；
    /// 仅保留有效名称（空 / 纯数字 / "-" / "--" / 含「退市」或「退」结尾拒绝）
    nonisolated private static func parseTencentNames(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for part in text.split(separator: ";") {
            let s = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard s.hasPrefix("v_"), let eq = s.firstIndex(of: "=") else { continue }
            let keyStart = s.index(s.startIndex, offsetBy: 2)
            let key = String(s[keyStart..<eq]).lowercased()
            guard key.count == 8 else { continue }
            var value = String(s[s.index(after: eq)...])
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"\r\n ;"))
            let fields = value.split(separator: "~", omittingEmptySubsequences: false)
            guard fields.count > 1 else { continue }
            let name = String(fields[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidName(name) else { continue }
            out[key] = name
        }
        return out
    }

    nonisolated private static func isValidName(_ name: String) -> Bool {
        guard !name.isEmpty, name != "-", name != "--" else { return false }
        guard !name.allSatisfy({ $0.isNumber }) else { return false }
        if name.contains("退市") || name.hasSuffix("退") { return false }
        return true
    }
}

// MARK: - 内部工具

private nonisolated struct MetaNameRow: Sendable {
    let id: Int
    let file: String
    let code: String
    let name: String
}

private nonisolated final class MetaNameBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
}

private nonisolated final class MetaNameOnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var didSet = false
    private var _value: Bool?
    func setIfFirst(_ v: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if didSet { return false }
        didSet = true
        _value = v
        return true
    }
    var value: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }
}

private nonisolated final class MetaNameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String: String] = [:]
    private var failed = 0

    func merge(_ got: [String: String]?) {
        lock.lock()
        if let got = got {
            names.merge(got) { _, new in new }
        } else {
            failed += 1
        }
        lock.unlock()
    }

    func snapshot() -> (names: [String: String], failed: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (names, failed)
    }
}
