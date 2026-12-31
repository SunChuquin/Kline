//
//  Database.swift
//  IndicatorCacheBuilder
//
//  只读 SQLite 访问：镜像 iOS DatabaseManager.fetchPeriodTable / runBarsQuery /
//  semanticKlineFingerprint 的 SQL 与取值语义。
//

import Foundation
import SQLite3

struct KlineItem {
    let date: Int
    let open: Double
    let high: Double
    let low: Double
    let close: Double
    let volume: Double
    let turnover: Double
}

final class Database {
    private var db: OpaquePointer?

    init(path: String) throws {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY, nil)
        guard rc == SQLITE_OK, let h = handle else {
            if handle != nil { sqlite3_close(handle) }
            throw CLIError("无法打开数据库：\(path)")
        }
        db = h
        sqlite3_busy_timeout(h, 5000)
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    func close() {
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
    }

    /// meta 表全部行（id 升序）
    func metaRows() -> [(id: Int, type: String)] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, type FROM meta ORDER BY id;", -1, &stmt, nil) == SQLITE_OK else {
            return []
        }
        defer { sqlite3_finalize(stmt) }
        var out: [(id: Int, type: String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = Int(sqlite3_column_int64(stmt, 0))
            let type: String
            if let c = sqlite3_column_text(stmt, 1) {
                type = String(cString: c)
            } else {
                type = ""
            }
            out.append((id, type))
        }
        return out
    }

    /// 指定周期表内行数最多的标的（用于生成共享指标线模板时取得最完整的输出线集合）
    func metaIdWithMostRows(table: String) -> Int? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        let sql = "SELECT meta_id FROM \(table) GROUP BY meta_id ORDER BY COUNT(*) DESC, meta_id ASC LIMIT 1;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// 主库基线日期回落：meta 最大 last_date
    func maxLastDate() -> Int {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(last_date), 0) FROM meta;", -1, &stmt, nil) == SQLITE_OK else {
            return 0
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// 与 DatabaseManager.semanticKlineFingerprint() 逐字一致的语义指纹
    func semanticKlineFingerprint() -> String {
        guard let db else { return "db-unavailable" }
        func scalar(_ sql: String) -> String {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return "?" }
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

    /// 读取指定标的某周期全量 K 线（升序；字段语义与 iOS fetchPeriodTable/runBarsQuery 一致）
    func fetchBars(metaId: Int, table: String) -> [KlineItem] {
        guard let db else { return [] }
        let query = "SELECT date, open, high, low, close, vol, amo FROM \(table) WHERE meta_id = ? ORDER BY date DESC;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else {
            return []
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(metaId))
        var results: [KlineItem] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let date = Int(sqlite3_column_int64(statement, 0))
            let open = sqlite3_column_double(statement, 1)
            let high = sqlite3_column_double(statement, 2)
            let low = sqlite3_column_double(statement, 3)
            let close = sqlite3_column_double(statement, 4)
            let vol = sqlite3_column_type(statement, 5) == SQLITE_FLOAT ? sqlite3_column_double(statement, 5) : 0
            let amo = sqlite3_column_type(statement, 6) == SQLITE_FLOAT ? sqlite3_column_double(statement, 6) : 0
            results.append(KlineItem(date: date, open: open, high: high, low: low, close: close,
                                     volume: vol, turnover: amo))
        }
        return results.sorted { $0.date < $1.date }
    }
}
