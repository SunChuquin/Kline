//
//  StatementStore.swift
//  Kline
//
//  交割单仓库：手动填写 / 导入的历史成交记录（独立落盘 Documents/Simulation/statement_fills.json，
//  不写入引擎独占的 sim.json，不改动模拟账户的资金 / 委托 / 持仓）。
//  与模拟成交合并后用于：
//    1) 行情页自选分组「当前持仓 / 历史持仓」；
//    2) K 线主图买卖点（按账户筛选，模拟成交 + 交割单合并）。
//

import Foundation
import Combine

// MARK: - 校验错误

enum StatementError: LocalizedError, Equatable {
    case invalidAccount
    case invalidCode
    case invalidPrice
    case invalidQty
    case invalidFee
    case invalidDate

    var errorDescription: String? {
        switch self {
        case .invalidAccount: return "请选择有效账户"
        case .invalidCode:    return "未匹配到证券代码，请检查输入"
        case .invalidPrice:   return "成交价格必须大于 0"
        case .invalidQty:     return "成交数量必须为大于 0 的整数"
        case .invalidFee:     return "手续费不能为负数"
        case .invalidDate:    return "成交日期不能晚于当前时间"
        }
    }
}

// MARK: - 持久化根结构

private struct StatementRoot: Codable {
    var schemaVersion: Int
    var fills: [StatementFill]
}

// MARK: - 交割单仓库

@MainActor
final class StatementStore: ObservableObject {
    static let shared = StatementStore()

    /// 全部交割单记录（写入顺序；展示按成交时间倒序取 `fillsSorted`）
    @Published private(set) var fills: [StatementFill] = []

    private let fm = FileManager.default
    private let currentSchema = 1
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private init() {
        loadFromDisk()
    }

    // MARK: - 路径 / 读写

    private var fileURL: URL {
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Simulation", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir.appendingPathComponent("statement_fills.json")
    }

    private func loadFromDisk() {
        let url = fileURL
        guard fm.fileExists(atPath: url.path) else { return }
        do {
            let data = try Data(contentsOf: url)
            let root = try decoder.decode(StatementRoot.self, from: data)
            fills = root.fills
            DebugLogger.shared.log("[StatementStore] 读档完成：\(fills.count) 条交割单")
        } catch {
            DebugLogger.shared.log("[StatementStore] 读档失败（按空档处理）：\(error)")
        }
    }

    private func saveToDisk() {
        let root = StatementRoot(schemaVersion: currentSchema, fills: fills)
        do {
            let data = try encoder.encode(root)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            DebugLogger.shared.log("[StatementStore] 落盘失败：\(error)")
        }
    }

    private func assign(_ value: [StatementFill]) {
        guard fills != value else { return }
        fills = value
        saveToDisk()
    }

    // MARK: - 查询

    /// 按成交时间倒序
    var fillsSorted: [StatementFill] {
        fills.sorted { $0.tradedAt > $1.tradedAt }
    }

    /// 截止日期下可见的交割单（成交时间晚于截止日的未来记录隐藏）
    var visibleFills: [StatementFill] {
        fills.filter { DataCutoffStore.shared.isTimeVisible($0.tradedAt) }
    }

    /// 截止日期下可见的交割单（成交时间倒序）
    var visibleFillsSorted: [StatementFill] {
        fillsSorted.filter { DataCutoffStore.shared.isTimeVisible($0.tradedAt) }
    }

    /// 截止日期变化后通知观察者重算
    func notifyCutoffChanged() {
        objectWillChange.send()
    }

    func fill(id: UUID) -> StatementFill? {
        fills.first { $0.id == id }
    }

    // MARK: - 手动新增 / 编辑 / 删除

    /// 新增手动填写的交割单（金额与费用以 Decimal 计算并银行家舍入，避免浮点误差）
    @discardableResult
    func addManual(accountID: UUID, meta: MetaItem, direction: SimOrderDirection,
                   price: Decimal, qty: Int, fee: Decimal, tradedAt: Date) throws -> StatementFill {
        let normalized = try validateAndNormalize(accountID: accountID, meta: meta,
                                                  direction: direction, price: price,
                                                  qty: qty, fee: fee, tradedAt: tradedAt)
        let fill = StatementFill(id: UUID(), accountID: accountID, metaID: meta.id,
                                 code: meta.code, name: meta.name, direction: direction,
                                 price: normalized.price, qty: qty, amount: normalized.amount,
                                 fee: normalized.fee, tradedAt: tradedAt,
                                 contractNo: nextContractNo(at: tradedAt, direction: direction),
                                 source: .manual)
        assign(fills + [fill])
        return fill
    }

    /// 编辑一条手动填写 / 导入的交割单（保留 id、来源与合同编号）
    @discardableResult
    func updateManual(id: UUID, accountID: UUID, meta: MetaItem, direction: SimOrderDirection,
                      price: Decimal, qty: Int, fee: Decimal, tradedAt: Date) throws -> StatementFill {
        guard let idx = fills.firstIndex(where: { $0.id == id }) else {
            throw StatementError.invalidCode
        }
        let normalized = try validateAndNormalize(accountID: accountID, meta: meta,
                                                  direction: direction, price: price,
                                                  qty: qty, fee: fee, tradedAt: tradedAt)
        var arr = fills
        arr[idx].accountID = accountID
        arr[idx].metaID = meta.id
        arr[idx].code = meta.code
        arr[idx].name = meta.name
        arr[idx].direction = direction
        arr[idx].price = normalized.price
        arr[idx].qty = qty
        arr[idx].amount = normalized.amount
        arr[idx].fee = normalized.fee
        arr[idx].tradedAt = tradedAt
        assign(arr)
        return arr[idx]
    }

    func delete(id: UUID) {
        let next = fills.filter { $0.id != id }
        guard next.count != fills.count else { return }
        assign(next)
    }

    /// 注销账户时清除该账户名下的全部交割单（不留痕迹）
    func deleteFills(forAccountID accountID: UUID) {
        let next = fills.filter { $0.accountID != accountID }
        guard next.count != fills.count else { return }
        assign(next)
    }

    private func validateAndNormalize(accountID: UUID, meta: MetaItem,
                                      direction: SimOrderDirection, price: Decimal,
                                      qty: Int, fee: Decimal, tradedAt: Date)
        throws -> (price: Double, amount: Double, fee: Double) {
        guard SimStore.shared.account(id: accountID) != nil else {
            throw StatementError.invalidAccount
        }
        guard meta.id > 0, !meta.code.isEmpty else { throw StatementError.invalidCode }
        guard qty > 0 else { throw StatementError.invalidQty }
        guard price > 0 else { throw StatementError.invalidPrice }
        guard fee >= 0 else { throw StatementError.invalidFee }
        // 允许录入历史交割单，但拒绝未来成交日期（避免污染持仓与未来 K 线买卖点）
        guard tradedAt <= Date().addingTimeInterval(60) else { throw StatementError.invalidDate }

        let priceDec = round(price, scale: 4)
        let feeDec = round(fee, scale: 4)
        let amountDec = round(priceDec * Decimal(qty), scale: 4)
        return (double(priceDec), double(amountDec), double(feeDec))
    }

    /// 银行家舍入（financial 场景标准），避免二进制浮点累计误差
    private func round(_ value: Decimal, scale: Int) -> Decimal {
        var v = value
        var result = Decimal()
        NSDecimalRound(&result, &v, scale, .bankers)
        return result
    }

    private func double(_ value: Decimal) -> Double {
        NSDecimalNumber(decimal: value).doubleValue
    }

    private func nextContractNo(at date: Date, direction: SimOrderDirection) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd"
        let prefix = "MAN-\(fmt.string(from: date))-"
        let seq = fills.filter { $0.contractNo.hasPrefix(prefix) }.count + 1
        return String(format: "%@%03d", prefix, seq)
    }

    // MARK: - 派生持仓（合并口径用）

    /// 交割单净持仓（全部账户合并）：按 metaID 汇总买入 - 卖出，qty > 0 视为当前持仓
    func currentHoldingMetaIDs() -> [Int] {
        var net: [Int: Int] = [:]
        var lastAt: [Int: Date] = [:]
        for f in visibleFills where f.metaID > 0 {
            net[f.metaID, default: 0] += f.direction.isBuy ? f.qty : -f.qty
            if let prev = lastAt[f.metaID] {
                if f.tradedAt > prev { lastAt[f.metaID] = f.tradedAt }
            } else {
                lastAt[f.metaID] = f.tradedAt
            }
        }
        return net.filter { $0.value > 0 }.keys
            .sorted { (lastAt[$0] ?? .distantPast) > (lastAt[$1] ?? .distantPast) }
    }

    // MARK: - 代码解析

    /// 按输入代码解析标的（支持 "600519" / "600519.SH" / "SH600519"，纯数字归一化匹配）
    static func resolveMeta(codeInput: String, allMeta: [MetaItem]) -> MetaItem? {
        let trimmed = codeInput.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return nil }
        if let exact = allMeta.first(where: { $0.code.uppercased() == trimmed }) {
            return exact
        }
        let digits = trimmed.filter { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return allMeta.first(where: { $0.code.filter { $0.isNumber } == digits })
    }
}

// MARK: - K 线买卖点聚合助手

/// 合并「模拟成交 + 交割单」生成某标的的每日买卖点信号（按当前行情页账户筛选）
@MainActor
enum SimTradeMarkBuilder {
    static func dailySignals(metaID: Int,
                             selection: MarketChartAccountSelection) -> [Int: SimTradeSignal] {
        guard metaID > 0 else { return [:] }
        let allowed: Set<UUID>?
        switch selection {
        case .off:
            return [:]
        case .all:
            allowed = nil
        case .account(let id):
            allowed = [id]
        }

        var result: [Int: SimTradeSignal] = [:]
        func add(accountID: UUID, direction: SimOrderDirection, date: Date) {
            if let allowed, !allowed.contains(accountID) { return }
            let day = SimTradeDateKey.dayKey(date)
            var signal = result[day] ?? SimTradeSignal()
            if direction.isBuy { signal.hasBuy = true } else { signal.hasSell = true }
            result[day] = signal
        }

        for f in SimStore.shared.visibleFills where f.metaID == metaID {
            add(accountID: f.accountID, direction: f.direction, date: f.tradedAt)
        }
        for f in StatementStore.shared.visibleFills where f.metaID == metaID {
            add(accountID: f.accountID, direction: f.direction, date: f.tradedAt)
        }
        return result
    }
}
