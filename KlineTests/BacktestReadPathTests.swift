//
//  BacktestReadPathTests.swift
//  KlineTests
//
//  §11.42 回测取数安全网：
//   `StrategyBacktestRunner` 的取数已改「按批引擎读」（§11.42），
//   本测试用真实主库、按回测调用口径（周线表）跑一遍并覆盖多批，
//   确认批处理改造后取数仍正常（不需要人工点 UI）。
//

import XCTest
@testable import Kline

@MainActor
final class BacktestReadPathTests: XCTestCase {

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

    /// 轮询等待条件成立（超时即 XCTFail）
    private func waitUntil(_ timeout: TimeInterval, _ cond: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTFail("等待超时（\(Int(timeout))s）")
    }

    /// 后台线程执行（`blockingCall` 断言禁止主线程）
    private func onBackground<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do { cont.resume(returning: try body()) } catch { cont.resume(throwing: error) }
            }
        }
    }

    // MARK: - 回测取数真实链路（真实主库 + 真实引擎，按批）

    /// 回测的取数已改「按批引擎读」（§11.42）→ 本测试用**真实主库**、按**回测的调用口径**
    /// （`table`=周期表名、`limit`=`days + 60`）跑一遍，并**覆盖多批**（>1 个 `engineBatchSize`）。
    ///
    /// 为什么不用 `StrategyBacktestRunner` 端到端：回测要先有「策略文档 + 候选池」，
    /// 本机 `Documents/formula/strategy` 为空（无策略文档）→ 端到端跑不起来；
    /// 而本次改动**只替换了取数那一行**，故把验证收敛到取数链路本身（含分块算术）。
    func testBacktestReadPathOnRealDB() async throws {
        try await ensureEngineReady()
        let db = DatabaseManager.shared
        try await waitUntil(60) { db.isLoaded && !db.metaList.isEmpty }

        let metas = Array(db.metaList.prefix(120))
        let limit = 250 + 60            // 与回测同口径：多取 60 根保证窗口首根也有上一根收盘 / 均线起点
        let requests = metas.map { (metaID: $0.id, limit: limit) }
        let out = try await onBackground {
            db.fetchPeriodLimitedViaEngineBatch(table: "weekly", requests: requests)
        }

        XCTAssertEqual(out.count, requests.count, "按批取数应覆盖全部 \(requests.count) 只")
        let withBars = out.values.filter { !$0.isEmpty }.count
        XCTAssertGreaterThan(withBars, requests.count / 2, "多数标的应有 bars（按批读/合并有问题）")
        for (metaID, bars) in out where !bars.isEmpty {
            XCTAssertLessThanOrEqual(bars.count, limit, "metaID=\(metaID) 根数超过请求上限")
            XCTAssertEqual(bars.map(\.date), bars.map(\.date).sorted(by: >),
                           "metaID=\(metaID) 应 date 降序（新→旧）")
        }
        DebugLogger.shared.log("[取证] 回测取数链路（真实主库·按批）：请求 \(requests.count) 只"
                               + " → 有 bars \(withBars) 只")
    }
}
