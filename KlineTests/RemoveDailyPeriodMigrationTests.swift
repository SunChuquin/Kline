//
//  RemoveDailyPeriodMigrationTests.swift
//  KlineTests
//
//  停用日线周期后的纯逻辑回归网：
//    · KlinePeriod 仅 4 个周期，旧 rawValue "日线" 不再合法
//    · CustomIndicator 旧持久化 applicablePeriods 含 "日线" 时容错解码（丢弃未知、保留其余）
//    · MetaIDReanchorIndex 按 code(+name) 重锚（兼容 .SH / SH 前缀 / 6 位 / 同码消歧）
//    · MarketField rawValue 稳定、文案为周线口径
//

import XCTest
@testable import Kline

final class RemoveDailyPeriodMigrationTests: XCTestCase {

    func testKlinePeriodHasNoDaily() {
        XCTAssertEqual(KlinePeriod.allCases, [.weekly, .monthly, .quarterly, .yearly])
        XCTAssertNil(KlinePeriod(rawValue: "日线"))
        XCTAssertEqual(KlinePeriod(rawValue: "周线"), .weekly)
        let range = KlinePeriod.periodDateRange(.weekly, date: 20261217)
        XCTAssertEqual(range.0, 20261214)
        XCTAssertEqual(range.1, 20261220)
    }

    func testCustomIndicatorDecodeDropsLegacyDaily() throws {
        let json = """
        [{"id":"11111111-1111-1111-1111-111111111111","name":"测试","formula":"MA(C,5);",
          "scope":"主图指标","colorHex":"FF0000","applicablePeriods":["日线","周线"]}]
        """
        let list = try JSONDecoder().decode([CustomIndicator].self, from: Data(json.utf8))
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].name, "测试")
        XCTAssertEqual(list[0].applicablePeriods, [.weekly])
    }

    func testLinkedLayoutFileDecodeDropsLegacyDaily() throws {
        let json = """
        {"schemaVersion":2,"periods":["日线","周线","月线","季线"]}
        """
        let file = try JSONDecoder().decode(LinkedLayoutFile.self, from: Data(json.utf8))
        XCTAssertEqual(file.periods, [.weekly, .monthly, .quarterly])
        let legacyOnly = try JSONDecoder().decode(LinkedLayoutFile.self,
                                                  from: Data("""
                                                  {"schemaVersion":2,"periods":["日线","周线"]}
                                                  """.utf8))
        XCTAssertEqual(legacyOnly.periods, [.weekly])
    }

    func testMetaIDReanchorIndex() {
        let metas = [
            MetaItem(id: 1, file: "SH#000001", code: "000001", name: "上证指数",
                     type: "沪深京指数", firstDate: nil, lastDate: nil),
            MetaItem(id: 1900, file: "SZ#000001", code: "000001", name: "平安银行",
                     type: "沪深主板", firstDate: nil, lastDate: nil),
            MetaItem(id: 200, file: "SH#600000", code: "600000", name: "浦发银行",
                     type: "沪深主板", firstDate: nil, lastDate: nil),
        ]
        let index = MetaIDReanchorIndex(metas)
        XCTAssertEqual(index.resolveID(code: "600000.SH", name: nil), 200)
        XCTAssertEqual(index.resolveID(code: "SH600000", name: nil), 200)
        XCTAssertEqual(index.resolveID(code: "600000", name: nil), 200)
        XCTAssertEqual(index.resolveID(code: "000001", name: "平安银行"), 1900)
        XCTAssertEqual(index.resolveID(code: "000001", name: "上证指数"), 1)
        XCTAssertEqual(index.resolveID(code: "000001", name: nil), 1900, "同码无 name 时优先沪深主板")
        XCTAssertNil(index.resolveID(code: "999999", name: nil))
    }

    func testMarketFieldTitlesAreWeekly() {
        XCTAssertEqual(MarketField.latestPrice.rawValue, "latestPrice")
        XCTAssertEqual(MarketField.changePct.rawValue, "changePct")
        XCTAssertEqual(MarketField.latestPrice.title, "周收")
        XCTAssertEqual(MarketField.changePct.title, "周涨跌幅")
    }
}
