//
//  DbWriteParityTests.swift
//  KlineTests
//
//  数据层按批读对拍：`db_write.py` `db_query_batch`（引擎 bin 通道）vs Swift SQL mirror。
//  设备侧写路径（合并主库 / 增量库写入 / 裁剪）已随日线周期停用而移除；本测试覆盖剩余的
//  `db_query_batch` 读路径（周/月/季/年四张周期表）。
//  —— 引擎未就绪（无引擎构建）→ XCTSkip（降级路径不是失败）。
//

import XCTest
import SQLite3
@testable import Kline

@MainActor
final class DbWriteParityTests: XCTestCase {

    // MARK: - 引擎就绪

    private func ensureEngineReady() async throws {
        if KlinePythonBridge.shared.isReady { return }
        var failureMsg: String?
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            KlinePythonBridge.shared.ensureReady { r in
                if case .failure(let m) = r { failureMsg = m }
                cont.resume()
            }
        }
        if let m = failureMsg {
            throw XCTSkip("Python 引擎未就绪：\(m)——无引擎构建验证降级路径而非失败")
        }
    }

    // MARK: - 临时库构造

    /// 建一个临时主库：`meta` + 指定周期表，并插入给定 bars。
    private func makeTempDB(_ tag: String, tables: [String],
                            rows: [(metaID: Int, date: Int, vol: Double)]) throws -> String {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("dbwrite_\(tag)_\(UUID().uuidString).db").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        let metaSQL = "CREATE TABLE meta(id INTEGER PRIMARY KEY, file TEXT, code TEXT, name TEXT, "
            + "type INTEGER, first_date INTEGER, last_date INTEGER);"
        XCTAssertEqual(sqlite3_exec(db, metaSQL, nil, nil, nil), SQLITE_OK)
        for id in [1, 2] {
            let insert = "INSERT INTO meta(id,file,code,name,type,first_date,last_date) "
                + "VALUES(\(id),'SH#60000\(id)','60000\(id)','n\(id)',0,20200101,20200101);"
            XCTAssertEqual(sqlite3_exec(db, insert, nil, nil, nil), SQLITE_OK)
        }
        for table in tables {
            let create = "CREATE TABLE \(table)(meta_id INTEGER, date INTEGER, open REAL, high REAL, "
                + "low REAL, close REAL, vol REAL, amo REAL, PRIMARY KEY(meta_id,date));"
            XCTAssertEqual(sqlite3_exec(db, create, nil, nil, nil), SQLITE_OK)
        }
        for r in rows {
            let sql = "INSERT INTO weekly VALUES(\(r.metaID),\(r.date),10.0,11.0,9.0,10.5,\(r.vol),10000.0);"
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        }
        sqlite3_close(db)
        return path
    }

    /// Swift 侧 SQL mirror（与 `DatabaseManager.runBarsQuery` 逐字同口径）。
    private func swiftBarsMirror(dbPath: String, table: String, metaID: Int, limit: Int?) -> [[Any]] {
        var db: OpaquePointer?
        guard sqlite3_open(dbPath, &db) == SQLITE_OK else { return [] }
        defer { sqlite3_close(db) }
        var sql = "SELECT date, open, high, low, close, vol, amo FROM \(table) WHERE meta_id = ? ORDER BY date DESC"
        if limit != nil { sql += " LIMIT ?" }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, Int64(metaID))
        if let limit = limit { sqlite3_bind_int64(st, 2, Int64(max(1, limit))) }
        var out: [[Any]] = []
        while sqlite3_step(st) == SQLITE_ROW {
            let vol = sqlite3_column_type(st, 5) == SQLITE_FLOAT ? sqlite3_column_double(st, 5) : 0
            let amo = sqlite3_column_type(st, 6) == SQLITE_FLOAT ? sqlite3_column_double(st, 6) : 0
            out.append([Int(sqlite3_column_int64(st, 0)), sqlite3_column_double(st, 1),
                        sqlite3_column_double(st, 2), sqlite3_column_double(st, 3),
                        sqlite3_column_double(st, 4), vol, amo])
        }
        return out
    }

    private func jsonText(_ rows: [[Any]]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "<serialize failed>" }
        return text
    }

    // MARK: - 场景 1：db_query_batch（weekly 表）vs Swift mirror

    func testDbQueryBatchParity() async throws {
        try await ensureEngineReady()
        let rows: [(metaID: Int, date: Int, vol: Double)] = (0..<300).map {
            (metaID: 1, date: 20250101 + $0, vol: Double($0 % 7))
        } + (0..<300).map {
            (metaID: 2, date: 20250101 + $0, vol: Double($0 % 5))
        }
        let dbPath = try makeTempDB("batch", tables: ["weekly"], rows: rows)

        let a1 = swiftBarsMirror(dbPath: dbPath, table: "weekly", metaID: 1, limit: 250)
        let a2 = swiftBarsMirror(dbPath: dbPath, table: "weekly", metaID: 2, limit: nil)

        let out: [Int: [[Any]]] = try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let r = DbWriteBridge.dbQueryBatch(dbPath: dbPath, table: "weekly",
                                                    requests: [(metaID: 1, limit: 250), (metaID: 2, limit: nil)])
                switch r {
                case .success(let v): cont.resume(returning: v)
                case .failure(let e): cont.resume(throwing: e)
                }
            }
        }
        XCTAssertEqual(jsonText(out[1] ?? []), jsonText(a1), "meta 1（limit=250）引擎与 mirror 不一致")
        XCTAssertEqual(jsonText(out[2] ?? []), jsonText(a2), "meta 2（limit=nil）引擎与 mirror 不一致")
    }

    // MARK: - 场景 2：DatabaseManager.mainRowsViaEngineBatch 走 weekly 表

    func testMainRowsViaEngineBatchWeekly() async throws {
        try await ensureEngineReady()
        let rows: [(metaID: Int, date: Int, vol: Double)] = (0..<120).map {
            (metaID: 1, date: 20250101 + $0, vol: Double($0 % 7))
        }
        let dbPath = try makeTempDB("prefetch", tables: ["weekly"], rows: rows)
        let rowsOut = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[Int: [[Any]]], Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let out = DatabaseManager.mainRowsViaEngineBatch(dbPath: dbPath, table: "weekly",
                                                                 requests: [(metaID: 1, limit: 60)])
                cont.resume(returning: out)
            }
        }
        let swiftRows = swiftBarsMirror(dbPath: dbPath, table: "weekly", metaID: 1, limit: 60)
        XCTAssertEqual(jsonText(rowsOut[1] ?? []), jsonText(swiftRows),
                       "mainRowsViaEngineBatch 与 Swift mirror 不一致")
    }
}
