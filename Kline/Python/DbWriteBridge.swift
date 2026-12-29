//
//  DbWriteBridge.swift
//  Kline
//
//  数据层「读路径」下沉桥：把 `db_write.py` 的 `db_query_batch`（主库 K 线按批读）封装成 Swift 调用点。
//  设备侧写库链路（合并主库 / 增量库写入 / 裁剪）已随日线周期停用而移除。
//
//  设计：
//    · 同步阻塞调用（`KlinePythonBridge.blockingCall`）——调用点在后台队列上，
//      ⚠️ `blockingCall` 内部断言禁止主线程，调用点务必在后台队列上。
//

import Foundation

enum DbWriteBridge {

    /// 调用失败分类。
    enum Failure: Error, CustomStringConvertible {
        case engineNotReady
        case badOutput
        case callError(String)

        var description: String {
            switch self {
            case .engineNotReady: return "引擎未就绪"
            case .badOutput: return "引擎输出非 JSON 对象"
            case .callError(let msg): return msg
            }
        }
    }

    /// 统一入口：跑一次 `db_write.py` op，返回 `result` 字典。
    static func run(_ op: String, _ input: [String: Any],
                    timeout: TimeInterval,
                    priority: PyTaskPriority = .normal) -> Result<[String: Any], Failure> {
        guard KlinePythonBridge.shared.isReady else { return .failure(.engineNotReady) }
        var payload = input
        payload["op"] = op
        switch KlinePythonBridge.shared.blockingCall(script: "db_write", input: payload, timeout: timeout,
                                                     priority: priority) {
        case .failure(let e):
            return .failure(.callError(String(describing: e)))
        case .success(let data):
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let ok = obj["ok"] as? Bool else {
                return .failure(.badOutput)
            }
            guard ok else {
                return .failure(.callError((obj["error"] as? String) ?? "未知错误"))
            }
            guard let result = obj["result"] as? [String: Any] else {
                return .failure(.badOutput)
            }
            return .success(result)
        }
    }

    /// 主库 K 线**按批读**（`db_query_batch`，**bin 通道**；同步阻塞，调用点在后台队列上）。
    /// 只返回**主库原始行**（各自 DESC），增量库读与 live/main 合并仍由 Swift 完成。
    static func dbQueryBatch(dbPath: String, table: String,
                             requests: [(metaID: Int, limit: Int?)],
                             maxDate: Int? = nil,
                             timeout: TimeInterval = 120,
                             priority: PyTaskPriority = .normal) -> Result<[Int: [[Any]]], Failure> {
        guard KlinePythonBridge.shared.isReady else { return .failure(.engineNotReady) }
        let symbols: [[String: Any]] = requests.map { r in
            var d: [String: Any] = ["metaID": r.metaID]
            if let limit = r.limit { d["limit"] = limit }
            return d
        }
        var input: [String: Any] = ["op": "db_query_batch", "dbPath": dbPath,
                                    "table": table, "symbols": symbols]
        if let maxDate { input["maxDate"] = maxDate }
        // 出参走 `__bin_out__`（键 = metaID，值 = 行扁平化的 double 序列）→ 必须用 bin 通道读回
        switch KlinePythonBridge.shared.blockingCallBin(script: "db_write", input: input,
                                                        seriesBin: [:], seriesInto: "",
                                                        timeout: timeout, priority: priority) {
        case .failure(let e):
            return .failure(.callError(String(describing: e)))
        case .success(let bin):
            var out: [Int: [[Any]]] = [:]
            for (key, flat) in bin.arrays {
                guard let id = Int(key) else { continue }
                out[id] = Self.rows(fromFlat: flat)
            }
            return .success(out)
        }
    }

    /// 扁平 double 序列 → 行（每 7 个一组：date,open,high,low,close,vol,amo）。
    /// `date` 还原为 `Int` —— 与 JSON 通道 / Swift mirror 同形（便于对拍与 `klineItems` 解析）。
    private static func rows(fromFlat flat: [Double]) -> [[Any]] {
        var out: [[Any]] = []
        out.reserveCapacity(flat.count / 7)
        var i = 0
        while i + 7 <= flat.count {
            out.append([Int(flat[i]), flat[i + 1], flat[i + 2], flat[i + 3],
                        flat[i + 4], flat[i + 5], flat[i + 6]])
            i += 7
        }
        return out
    }
}
