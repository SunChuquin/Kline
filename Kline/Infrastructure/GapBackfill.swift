//
//  GapBackfill.swift
//  Kline
//
//  补缺口（**App 直连腾讯历史K线自行补齐 · 不依赖任何外部生成端**）
//
//  背景：主库 `tdx.db` 的 `meta.last_date` / `daily` 止于导入时点（实测 20260828），
//  而外部生成端每天只给「最后一根」，中间的空档永远没人补 → 日线图上一段空白。
//
//  本组件一次跑完（可重复跑，幂等）：
//    ① 主库 `meta.last_date` 最大值 = 全市场主库最新交易日 `mainLatest`；
//    ② 读主库 `mainLatest` 当天每只的 OHLCV/AMO 作为**自校准基准**（一次 SQL 取全市场）；
//    ③ 逐只拉 `[mainLatest, today]` 的日线（4 条 h2 连接 × 24 路并发；根数按缺口自然日差
//       动态算 + 10 余量、封顶 320）。**单源腾讯**（2026-10-05 起东财下线：批量取数中途
//       东财开始超时/拒连，362 次失败重试把吞吐从 146 只/s 拖到 6 只/s；且其 push2his 对
//       单 IP 并发敏感，稳定性和腾讯不在一个量级）。62#/102# 定制段（930/931 等）腾讯无码
//       → 预过滤跳过（宁可少补，绝不卡吞吐）；
//    ④ 用基准当天那一行做**自校准**（价格必须逐字段相等；量比吸附到 1 或 100；额比须 ≈1），
//       任一条不符 → 判为口径异常并**丢弃该只**（宁可少补，绝不静默写错值）；
//    ⑤ 生成 `date > mainLatest` 的缺口行（量按自校准系数折算到**主库口径**），
//       经 `LiveDataStore.upsertDaily` 写入 `tdx_live.db`（`(file,date)` UPSERT）
//       → 查询层「live 覆盖 main」自动生效，日线图立刻连续。
//    ⑥ 缺口区间的**周/月/季/年线**：日线落库后，以「主库最新日所在周期桶」为锚，把锚桶及之后各桶
//       用「主库日线 ∪ 增量库日线」逐桶重算（`LiveDataStore.rebuildGapPeriods`）→ 周期视图同样连续。
//       **锚桶必须一起重算**：主库那一份是**被截断**的（8 月月线只聚到 0828，而 0831 仍属 8 月；
//       季线 Q3、年线 2026 同理，`close` 都是 0828 的收盘）。
//       柱的 `date` = 该周期内该只的**首个交易日**（与主库口径逐槽一致，停牌股会落在周中/月中）。
//       季/年**不读整年日线**：直接取主库该桶当期 bar 作基期再叠加缺口日线（口径同 `mergePeriodBar`）。
//
//  顺带修掉「旧断崖」：早期生成端写入的那几天 `live_daily.vol` 是**手**（腾讯快照口径），而主库个股是**股**，
//  查询层直接拼接 → 增量那几天成交量柱只有历史 1/100 高（已由子代理全链路核查确认无任何换算）。
//  本组件的缺口行覆盖整个 `(mainLatest, today]` 区间，`(file,date)` UPSERT 会把旧的「手」值
//  **就地覆盖**成「股」—— 断崖随补缺口一并消除。
//
//  ---- 腾讯 newfqkline 字段语义（2026-10-02 实测确认，**写错即静默错值**）----
//    URL: https://web.ifzq.gtimg.cn/appstock/app/newfqkline/get
//         ?param=<marketCode>,day,<起>,<止>,<根数>,<复权>
//    ⚠️ **param 必须 6 段**（缺第 6 段复权类型 → 接口一律返回 `{"code":1,"msg":"bad params"}`，
//       全市场 3312 只全灭。本组件第一版就是漏了这一段，由 GapBackfillUITests 逮住）
//      · `,bfq`（或逗号后留空）→ 响应键 `day`，**不复权 = 主库口径** ✅
//      · `,qfq` → 响应键 `qfqday`（前复权，价格会与主库不等）
//    响应: {"code":0,"data":{"sh600000":{"day":[[...],[...]]}}}
//    行数组 11 字段：
//      [0]日期(YYYY-MM-DD)  [1]**开**  [2]**收**  [3]**高**  [4]**低**
//      [5]量(手)            [6]{}      [7]换手率%  [8]**成交额(万元)**  [9]0.00  [10]0.00
//    ⚠️ 价格顺序是 **开-收-高-低**（与 `qt.gtimg.cn/q=` 快照的 开-高-低-收 **不同**！写错即静默错值）
//    ⚠️ 结束日生效、起始日会被接口**向前扩**，故用「根数」控制返回条数更可靠（实测 320 有效）
//    ⚠️ 指数的量/额量纲与个股不同（如 sh000001 量 4.1 亿），但**由自校准吸附，无需硬编码**
//
//  ---- 量纲自校准（实测锚定，SH#600000 五日逐字段核实）----
//    主库 vol(股) ÷ 100 = 接口 vol(手)   → 个股 volRatio = 100
//    主库 amo(元) ÷ 10000 = 接口[8](万元) → amo = [8] × 10000
//    指数/科创板等「主库本来就按手」→ volRatio = 1
//    **一律用基准当天实算吸附，不硬编码任何例外规则**。
//
//  仅为「补缺口」功能，不参与自动同步调度；写入仅落在增量库（不动主库）。
//

import Foundation
import Combine

// MARK: - 清单条目 → 各源代码

/// 一条可对拍清单（`file` + 两源代码 + 量纲口径）
/// （原定义于已下线的 DirectQuoteProbe.swift，2026-10-04 随探针收编至此，内容逐字保留）
struct ProbeItem {
    let file: String
    let isIndex: Bool
    /// 腾讯 / 新浪代码（`sh600000` / `sz000001`）
    let marketCode: String
    var tencentCode: String { marketCode }
    var sinaCode: String { marketCode }
    /// 源侧成交量是否**原样保留**（不做 ÷100 换手）：科创板 688xxx、沪市指数
    let volIsRaw: Bool

    /// `SH#600000` → ProbeItem；不可映射 → nil
    /// 映射规则（2026-10-03 PC 全量对拍 299 只扩展行情实测）：
    ///   · `SH#`/`SZ#` → `sh`/`sz`（上证指数伪代码 999999 → 000001）
    ///   · `12#NDX` 等纳指系 → `usNDX`（us 前缀；当前 meta 无 12#，留作扩展）
    ///   · `62#`/`102#` → **全段映射**：000 段→sh、其余→sz（腾讯市场码猜测值）。
    ///     其中 000/399/980 段腾讯有源；930/931/932/950/987/970/CN 等定制段腾讯无码
    ///     （原落东财兜底，2026-10-05 东财下线后由 perform() 预过滤跳过）
    ///   · 其余 42#/46#（贵金属等）→ 两源皆无，nil
    ///   · `27#HSI` 等恒生系 → `hkHSI`（hk 前缀；2026-10-04 复检：主库 vol = 源÷1e7 整数舍入、
    ///     amo = 源×0.01，30 日×3 只验证精确稳定 → 可安全换算，由补缺口 1e-7 窗口吸附）
    /// 兜底：错映射是**安全的**——补缺口自校准要求锚点日价格逐字段相等 + 量比吸附，对不上判异常丢弃
    init?(file: String, type: String) {
        let parts = file.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let prefix = parts[0].uppercased()
        var code = String(parts[1])
        guard !code.isEmpty else { return nil }
        // 上证指数的通达信伪代码
        if prefix == "SH" && code == "999999" { code = "000001" }
        let market: String
        switch prefix {
        case "SH": market = "sh"
        case "SZ": market = "sz"
        case "27": market = "hk"                    // 恒生系指数（量纲 = 源÷1e7 舍入，可安全换算）
        case "12": market = "us"                    // 纳斯达克系指数
        case "62", "102":                           // 国证/中证扩展全段：000 段→sh，其余→sz
            market = code.hasPrefix("000") ? "sh" : "sz"   // 000/399/980 段腾讯有源；定制段腾讯无码→预过滤跳过
        default: return nil                         // 42#/46# 等两源皆无
        }
        let isIndex = type.contains("指数")
        self.file = file
        self.isIndex = isIndex
        self.marketCode = market + code
        // 688xxx（腾讯按「股」报量）与指数（量纲杂）原样保留；其余 ÷100 四舍五入
        self.volIsRaw = code.hasPrefix("688") || isIndex
    }
}

/// 一只标的的补缺口作业（清单 + 可映射源代码 + 基准行）
struct GapJob {
    let meta: MetaItem
    let item: ProbeItem
    /// 主库 `mainLatest` 当天那一根（自校准锚点）
    let base: KlineItem
}

/// 源侧（腾讯）原始一根日线
struct SourceBar {
    let date: Int
    let open: Double
    let high: Double
    let low: Double
    let close: Double
    /// 手（腾讯口径）
    let vol: Double
    /// 万元（腾讯口径）
    let amo: Double
}

/// 基准行缺失名单条目（「基准缺失名单」弹层用，与 perform() 筛选同口径）
struct GapBaselineMissingItem: Identifiable, Hashable {
    let file: String
    let code: String
    let name: String
    /// 主库 meta.last_date（0 = 无）
    let lastDate: Int
    /// 缺失原因一句话
    let cause: String

    var id: String { file }
}

/// 折算到**主库口径**后、待写入增量库的缺口行
struct GapBar {
    let date: Int
    let open: Double
    let high: Double
    let low: Double
    let close: Double
    /// 股（或指数的手，按自校准系数）
    let vol: Double
    /// 元
    let amo: Double
}

/// 单只取数结果
enum GapOutcome {
    /// 有缺口行（含自校准系数，供汇总统计量纲分布）；priceOnly = 量额缺失只补价格
    case gap(bars: [GapBar], volRatio: Double, priceOnly: Bool)
    /// 接口返回的行全部 ≤ 主库最新日 → 本来就是最新的
    case upToDate
    /// 基准日停牌（量或额为 0）→ 无从校准
    case suspended
    /// 源侧没有主库最新日那根（长期停牌，两边**无重叠校准日**）→ 跳过（**不是口径异常**）
    case anchorMissing
    /// 口径异常（价格 / 量比 / 额比不符）→ 丢弃
    case anomaly(String)
    /// 取数失败（网络 / 接口无该代码 / 解析不出行）
    case failed(String)
}

/// 补缺口（**App 直连腾讯历史K线，自行把主库最新日 → 今天的日线补齐**；2026-10-05 起单源腾讯）
final class GapBackfill: ObservableObject {
    static let shared = GapBackfill()

    enum State { case idle, running, ok, failed }

    // MARK: 常量

    /// 腾讯历史K线（带成交额）：`param=<marketCode>,day,<起>,<止>,<根数>,bfq`
    /// ⚠️ 末尾 `bfq` 不可省（= 不复权，与主库口径一致）；省略第 6 段会被接口判 `bad params`
    static let klineURLPrefix = "https://web.ifzq.gtimg.cn/appstock/app/newfqkline/get?param="
    /// 并发路数（2026-10-03 PC 实测：12 路 18.6 只/s、24 路 30.6 只/s、32 路延迟雪崩
    /// max 18.5s 且吞吐掉到 10.6 只/s → 24 是吞吐拐点，且未复现限流）
    static let concurrency = 24
    /// Session 数 = h2 连接数：URLSession 对同一 host 复用**单条** HTTP/2 连接，
    /// PC 实测单连接 24 并发流会被服务端掐断（PROTOCOL_ERROR last_stream_id=661）、
    /// 12 流正常 → 4 条连接分摊，每条 ≤6 流
    static let sessionCount = 4
    static let requestTimeout: TimeInterval = 20
    /// 腾讯行情接口的浏览器 UA（原 DirectQuoteProbe.userAgent，探针下线后收编于此）
    static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36"
    /// 每只请求的**最大**根数（实测 320 有效）。正常缺口用 `barsCount(from:to:)` 动态算，
    /// 只有缺口超过 310 个自然日时才会用到这个上限（保留旧行为）
    static let maxBars = 320
    /// 动态根数的额外余量（自然日差已覆盖交易日，余量只防长假边界取整）
    static let barsMargin = 10
    /// 价格相对容差（主库与源应逐字段相等，只留浮点余量）
    static let priceTolerance = 1e-5
    /// 量比吸附：落在这两个窗口内才认（1 → [0.5, 2]；100 → [50, 200]），窗口外判口径异常。
    /// 窗口刻意开得比「±2%」宽：实测深市指数（399006/399102）源与主库本身就有 +4%
    /// 的统计口径差（1.0403），它离 100 十万八千里，必须吸附到 1；
    /// 而「既不像 1 也不像 100」的比值仍会被拦下（宁可少补，绝不写错量纲）。
    static let volRatioBand1: ClosedRange<Double> = 0.5...2
    static let volRatioBand100: ClosedRange<Double> = 50...200
    /// 中证/国证指数（62#/102# 的 000/399/980 段）：主库 vol = 源 vol ÷ 10000（PC 全量对拍精确 1e-4）
    static let volRatioBand0_0001: ClosedRange<Double> = 0.00005...0.0002
    /// 恒生系（27# → hk）：主库 vol = 源 vol ÷ 1e7 **再四舍五入到整数**。
    /// 2026-10-03 复检（30 日 × 3 只）：round(源/1e7)==主库vol 90 样本仅 2 例边界违例（银行家舍入），
    /// amo 关系精确 ×0.01 —— 主库港股指数口径就是「成交额(港元)÷1e7」，可安全换算
    static let volRatioBand1e_7: ClosedRange<Double> = 0.00000008...0.000000125
    /// 成交额相对容差：**只当量纲哨兵用**（拦 100x / 10000x 级别错误），不做数值一致性判据。
    /// 个股实测偏差 0.0000%；但深市指数（399006/399102）源与主库自身就有 **+0.73%** 的
    /// 统计口径差（与两者 vol 差 +4% 同源），卡在 0.5% 会把它们误判成口径异常。
    static let amoRatioTolerance = 0.02
    /// 取数重试：并发 12 路猛打会被腾讯瞬时限流（实测全市场 42 只 HTTP 失败、
    /// 且失败的是**连续代码段** → 限流特征）；失败后短退避重试一次即可恢复
    static let maxAttempts = 2
    static let retryDelay: TimeInterval = 0.4
    /// 明细里异常 / 失败样本最多各列几条
    static let sampleLimit = 8

    // MARK: 对外只读状态（一律在主线程发布）

    @Published private(set) var state: State = .idle
    @Published private(set) var statusText = "尚未运行"
    /// 主库最新交易日 → 今日
    @Published private(set) var coverageText = "—"
    /// 取数汇总（可比只数 / 各类计数）
    @Published private(set) var fetchText = "—"
    /// 结论一句话（UI 断言锚点：含「缺口已补」= 通过）
    @Published private(set) var verdictText = "—"
    /// 明细分行（覆盖交易日 / 异常与失败样本）
    @Published private(set) var detailLines: [String] = []

    var isRunning: Bool { state == .running }

    // MARK: 内部

    private let queue = DispatchQueue(label: "com.sunck.kline.gapbackfill")
    /// 「等待主库打开」的就绪订阅（run() 撞上主库加载窗口时挂上，续跑即置 nil）。
    /// 背景：冷启动后主库 metaList 约 1.5-2s 才就绪，期间 TdxSync 时刻表冷启动补跑
    /// （如已过 17:30 档）或用户手点补缺口都会撞空 → 此前直接报「metaList 为空」失败
    /// 且状态粘滞。现在改为等待就绪后自动续跑一次。
    private var readyCancellable: AnyCancellable?
    /// 多 Session = 多条独立 h2 连接（原因见 `sessionCount` 注释）
    private let sessions: [URLSession] = (0..<GapBackfill.sessionCount).map { _ in
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 60
        // 默认不走系统代理：补缺口 / 探测直连腾讯源（与 LANSync 传输同做法，避免系统代理导致超时或失败）
        cfg.connectionProxyDictionary = [:]
        return URLSession(configuration: cfg)
    }

    private init() {}

    // MARK: - 入口（按钮调用，主线程）

    /// 全市场补缺口（UI 按钮 / 17:30 档）
    func run() {
        startGapFill(resolveScope: nil, completion: nil)
    }

    /// 全市场补缺口（17:30 档）：completion 在主线程回调，供 `TdxSyncManager` 复位「链路进行中」守卫。
    func run(completion: @escaping () -> Void) {
        startGapFill(resolveScope: nil, completion: completion)
    }

    /// 清单范围补缺口（日更前置）：只补「清单并集 file 集」，完成后回调（主线程）。
    /// `resolveFiles` **延迟到主库就绪后**才被调用（冷启动窗口内 metaList 可能为空，
    /// 提前快照会得到空集、漏掉全部标的——真机实证：16:27 启动时 meta=0 → 解析出 0 只）。
    /// 与全市场共用同一执行体与状态机；若撞上正在运行的全市场补缺口，本次跳过但仍触发回调。
    func run(resolveFiles: @escaping () -> Set<String>, completion: @escaping () -> Void) {
        startGapFill(resolveScope: resolveFiles, completion: completion)
    }

    /// 完成回调（统一派发主线程；nil 无操作）——scoped 补缺口用它串起「先补缺口 → 再日更」
    private static func fire(_ completion: (() -> Void)?) {
        guard let completion else { return }
        DispatchQueue.main.async(execute: completion)
    }

    private func startGapFill(resolveScope: (() -> Set<String>)?, completion: (() -> Void)?) {
        // 入口无条件落日志：区分「按钮没点到」与「点到了但早退」（UI 测试排障用）
        DebugLogger.shared.log("[GapBackfill] run() 入口 state=\(state) meta=\(DatabaseManager.shared.metaList.count) scope=\(resolveScope == nil ? "全市场" : "清单范围")")
        guard state != .running else {
            DebugLogger.shared.log("[GapBackfill] 已在运行，忽略本次触发")
            Self.fire(completion)
            return
        }
        // @Published metaList 只能在主线程读
        let all = DatabaseManager.shared.metaList
        guard !all.isEmpty else {
            // 主库还在加载（冷启动窗口 ~1.5-2s）：不报失败，等 isLoaded 就绪后自动续跑。
            // （TdxSync 17:30 档冷启动补跑 / 用户手点都会撞上这个窗口）
            if !DatabaseManager.shared.isLoaded, readyCancellable == nil {
                DebugLogger.shared.log("[GapBackfill] 主库未就绪，挂就绪订阅待自动续跑")
                state = .running
                statusText = "等待主库打开…"
                coverageText = "—"
                fetchText = "—"
                verdictText = "—"
                readyCancellable = DatabaseManager.shared.$isLoaded
                    .receive(on: DispatchQueue.main)
                    .filter { $0 }
                    .sink { [weak self] _ in
                        guard let self, self.readyCancellable != nil else { return }
                        self.readyCancellable = nil
                        DebugLogger.shared.log("[GapBackfill] 主库就绪，自动续跑补缺口")
                        // 先复位防重入门闩再续跑：等待分支置的 .running 会被入口 guard 拦截；
                        // 同步执行无 await，不会被并发点击插队
                        self.state = .idle
                        self.startGapFill(resolveScope: resolveScope, completion: completion)
                    }
            } else if DatabaseManager.shared.isLoaded {
                // 主库已打开但 meta 仍为空：真异常（meta 表无数据），照旧报失败
                DebugLogger.shared.log("[GapBackfill] metaList 为空（主库已打开），中止")
                state = .failed
                statusText = "主库 metaList 为空（meta 表无数据）"
                verdictText = "失败：主库 metaList 为空"
                Self.fire(completion)
            }
            return
        }
        // 清单范围：**此处（主库就绪后）**才解析 scope → 从全量 metaList 过滤目标 file；其余照旧全市场
        let metas: [MetaItem]
        if let resolveScope {
            let scope = resolveScope()
            DebugLogger.shared.log("[GapBackfill] 清单范围解析：\(scope.count) 只，主库 meta \(all.count) 只")
            metas = all.filter { scope.contains($0.file) }
        } else {
            metas = all
        }
        guard !metas.isEmpty else {
            // 清单范围内无任何标的（自选/分组全空）：无缺口，直接回调让日更照跑
            DebugLogger.shared.log("[GapBackfill] 清单范围内无标的，跳过补缺口")
            state = .ok
            statusText = "无缺口"
            verdictText = "清单范围内无标的，无需补缺口"
            Self.fire(completion)
            return
        }
        let today = TdxSyncManager.todayYMD()
        let mainLatest = metas.compactMap { $0.lastDate }.max() ?? 0
        // §11.46：锚点改为「每只标的**自己的末根日**」——因此"要不要补"的判据不再是
        // 「全局最新日 < 今日」，而是「**还有没有标的落后于今日**」（否则长期停牌/落后标的永远补不上）。
        let lagging = metas.compactMap { $0.lastDate }.filter { $0 < today }

        state = .running
        statusText = "准备中…"
        coverageText = "主库 \(mainLatest) → 今日 \(today)"
        fetchText = "—"
        verdictText = "—"
        detailLines = []
        DebugLogger.shared.log("[GapBackfill] 开始补缺口：标的 \(metas.count) 只"
            + (resolveScope == nil ? "（全市场）" : "（清单范围）")
            + "，主库最新 \(mainLatest)，落后于今日 \(lagging.count) 只，今日 \(today)")

        guard mainLatest > 0, !lagging.isEmpty else {
            state = .ok
            statusText = "无缺口"
            verdictText = "无缺口：全部标的主库末根日已到今日 \(today)"
            DebugLogger.shared.log("[GapBackfill] 无标的落后于今日（主库最新 \(mainLatest) ≥ \(today)），无需补")
            Self.fire(completion)
            return
        }

        // ⓪ 单只探测：源侧最新交易日 ≤ **最落后的锚点日** → 确实没有任何新数据 → 早退
        //    （节假日/已补齐时省数千次请求）。探测失败（网络抖动）→ 照旧继续（fail-open）。
        let probeBase = lagging.min() ?? mainLatest
        probeUpToDate(referenceDate: probeBase, today: today, finish: { Self.fire(completion) }) {
            var metaIdByFile: [String: Int] = [:]
            for m in metas { metaIdByFile[m.file] = m.id }
            // 基准行（§11.46）：**每只标的自己末根日**那一行（该只的自校准锚点）；一次 SQL 取全市场
            DatabaseManager.shared.performOnDBQueue({ db in
                DatabaseManager.readMainLastRows(db: db, metaIdByFile: metaIdByFile)
            }, completion: { [weak self] baseline in
                guard let self = self else { Self.fire(completion); return }
                self.queue.async {
                    // 清单范围不合并主库（见 perform 里 mergeMain 分支说明）
                    self.perform(metas: metas, baseline: baseline, mainLatest: mainLatest,
                                 today: today, mergeMain: resolveScope == nil, completion: completion)
                }
            })
        }
    }

    /// 无缺口早退探测：拉一只活跃标的（SH#600000）最近几根，源侧最新日 ≤ **最落后的锚点日**
    /// → 说明源侧确实没有任何新数据（非交易日 / 已补齐）→ 早退。§11.46：参照日改为"最落后锚点"，
    /// 这样即使全局最新日已到今日、但仍有落后标的时也不会误判「无缺口」。
    /// 回调均在主线程：无缺口早退 → finish()（不再进入取数流程）；有缺口/探测失败 → proceed()。
    private func probeUpToDate(referenceDate: Int, today: Int, finish: @escaping () -> Void,
                               proceed: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self = self else { DispatchQueue.main.async(execute: finish); return }
            guard let item = ProbeItem(file: "SH#600000", type: "股票") else {
                DispatchQueue.main.async(execute: proceed); return
            }
            let (fetched, why) = self.fetchSourceBars(item: item, from: referenceDate, to: today,
                                                      count: 10, session: self.sessions[0])
            if let rows = fetched, let srcLatest = rows.last?.date {
                if srcLatest <= referenceDate {
                    DebugLogger.shared.log("[GapBackfill] 探测：源侧最新 \(srcLatest) ≤ 最落后锚点 \(referenceDate) → 无缺口早退")
                    self.publish {
                        self.state = .ok
                        self.statusText = "无缺口"
                        self.coverageText = "最落后锚点 \(referenceDate) → 今日 \(today)"
                        self.fetchText = "—"
                        self.verdictText = "无缺口：源侧最新 \(srcLatest) ≤ 最落后锚点 \(referenceDate)（非交易日或已补齐）"
                        self.detailLines = ["探测 \(item.marketCode)：源侧最新 \(srcLatest) ≤ 最落后锚点 \(referenceDate)"]
                    }
                    DispatchQueue.main.async(execute: finish)
                    return
                }
                DebugLogger.shared.log("[GapBackfill] 探测：源侧最新 \(srcLatest) > 最落后锚点 \(referenceDate) → 有缺口，开始补")
            } else {
                DebugLogger.shared.log("[GapBackfill] 探测失败（\(why)）→ 照旧继续补缺口")
            }
            DispatchQueue.main.async(execute: proceed)
        }
    }

    // MARK: - 主流程（只在 queue 上）

    private func perform(metas: [MetaItem], baseline: [String: KlineItem],
                         mainLatest: Int, today: Int, mergeMain: Bool,
                         completion: (() -> Void)? = nil) {
        let t0 = Date()

        // ① 筛出「需要补 + 可映射 + 有自己末根行」的作业
        //    §11.46：锚点 = **该只标的自己的末根日**（`meta.last_date`），不再要求等于全局最新日
        var jobs: [GapJob] = []
        var unmappable = 0
        var noBaseline = 0
        var noSource = 0
        for m in metas {
            let last = m.lastDate ?? 0
            guard last < today else { continue }              // 已到今日（或无 last_date）→ 无需补
            guard let item = ProbeItem(file: m.file, type: m.type) else { unmappable += 1; continue }
            // 62#/102# 定制段（930/931/932/950/987/970/CN 等）腾讯无码（原靠东财兜底，
            // 2026-10-05 东财下线）→ 预过滤跳过，省一批注定失败的请求
            let seg = m.file.split(separator: "#", maxSplits: 1).last.map(String.init) ?? ""
            if (m.file.hasPrefix("62#") || m.file.hasPrefix("102#"))
                && !(seg.hasPrefix("000") || seg.hasPrefix("399") || seg.hasPrefix("980")) {
                noSource += 1
                continue
            }
            guard let base = baseline[m.file], base.date == last else {
                noBaseline += 1                                // 主库没有"自己末根日"那一行 → 无从自校准（安全跳过）
                continue
            }
            jobs.append(GapJob(meta: m, item: item, base: base))
        }
        let total = jobs.count
        publish {
            self.statusText = "取数中… 0/\(total)"
            self.coverageText = "主库 \(mainLatest) → 今日 \(today) · 待补 \(total) 只"
        }
        DebugLogger.shared.log("[GapBackfill] 可补作业 \(total) 只"
            + "（不可映射 \(unmappable) 只 · 基准行缺失 \(noBaseline) 只 · 腾讯无源段 \(noSource) 只）")

        guard total > 0 else {
            finishEmpty(mainLatest: mainLatest, today: today, unmappable: unmappable,
                        noBaseline: noBaseline, noSource: noSource, completion: completion)
            return
        }

        // ② 并发逐只取 **wire 行**（HTTP + 结构提取留 Swift；自校准挪到 ②.5 的按批阶段，§11.43）
        //    §11.46：每只按**自己锚点日**取 `[锚点, 今日]`，根数也按各自自然日差算
        let lock = NSLock()
        let gate = DispatchSemaphore(value: Self.concurrency)
        var wireByIndex = [[[Any]]?](repeating: nil, count: total)
        var whyByIndex = [String](repeating: "", count: total)
        var processed = 0
        var lastPublish = Date.distantPast
        DispatchQueue.concurrentPerform(iterations: total) { idx in
            gate.wait()
            let session = self.sessions[idx % self.sessions.count]
            let anchor = jobs[idx].base.date
            let (wire, why) = self.fetchWireRows(item: jobs[idx].item, from: anchor, to: today,
                                                 count: Self.barsCount(from: anchor, to: today),
                                                 session: session)
            gate.signal()
            lock.lock()
            if let wire, !wire.isEmpty { wireByIndex[idx] = wire } else { whyByIndex[idx] = why }
            processed += 1
            let done = processed
            // UI 节流 0.25s：既不刷爆主线程，又让用户看到「还在跑、跑到哪」
            let now = Date()
            let shouldPublish = done == total || now.timeIntervalSince(lastPublish) >= 0.25
            if shouldPublish { lastPublish = now }
            lock.unlock()
            let elapsed = now.timeIntervalSince(t0)
            let rate = Double(done) / max(elapsed, 0.001)
            if shouldPublish {
                let remaining = Double(total - done) / max(rate, 0.001)
                self.publish {
                    self.statusText = String(format: "取数中… %d/%d · %.1f只/s · 预计剩余%.0fs",
                                              done, total, rate, remaining)
                }
            }
            if done % 200 == 0 {
                DebugLogger.shared.log(String(format: "[GapBackfill] 进度 %d/%d · %.1fs · %.1f只/s · 剩余%.0fs",
                                                    done, total, elapsed, rate,
                                                    Double(total - done) / max(rate, 0.001)))
            }
        }

        // ②.5 引擎**按批**自校准（§11.43）：一次调用 N 只，摊薄逐只 ~4.3ms 的固定开销
        //     （实测 3300 只逐只 ≈ 14.4s 全压在串行的引擎队列上，占「取数 25.4s」的大头）
        var outcomes = [GapOutcome?](repeating: nil, count: total)
        let withWire = (0..<total).filter { wireByIndex[$0] != nil }
        if !withWire.isEmpty {
            publish { self.statusText = "自校准… \(withWire.count) 只" }
            var start = 0
            while start < withWire.count {
                let end = min(start + Self.calibrateBatchSize, withWire.count)
                let idxs = Array(withWire[start..<end])
                let items = idxs.map { (file: jobs[$0].meta.file, base: jobs[$0].base,
                                        wireRows: wireByIndex[$0]!, anchor: jobs[$0].base.date) }
                let got = Self.pyCalibrateBatch(items: items)
                for (offset, idx) in idxs.enumerated() where got[offset] != nil {
                    outcomes[idx] = got[offset]
                }
                start = end
            }
        }

        // ②.6 引擎没给出结果的（未就绪 / 失败 / 行形状非法）→ 本地 Swift 判定
        //     （与改动前的逐只路径**逐字一致**：解析跳过坏行 → `calibrate(job:rows:mainLatest:)`）
        for idx in 0..<total {
            guard outcomes[idx] == nil else { continue }
            guard let wire = wireByIndex[idx] else {
                outcomes[idx] = .failed(whyByIndex[idx].isEmpty ? "取数失败" : whyByIndex[idx])
                continue
            }
            var rows: [SourceBar] = []
            rows.reserveCapacity(wire.count)
            for r in wire { if let bar = Self.parseTencentRow(r) { rows.append(bar) } }
            guard !rows.isEmpty else {
                outcomes[idx] = .failed(whyByIndex[idx].isEmpty ? "响应无 K 线数组" : whyByIndex[idx])
                continue
            }
            outcomes[idx] = self.calibrate(job: jobs[idx], rows: rows, mainLatest: jobs[idx].base.date)
        }
        publish { self.statusText = "写入增量库…" }

        // ③ 汇总
        var outMetas: [LiveUpsertMeta] = []
        var outBars: [LiveUpsertBar] = []
        var gapFiles = 0
        var upToDate = 0
        var suspended = 0
        var anchorMissing = 0
        var anomalies: [String] = []
        var failures: [String] = []
        var ratio1 = 0
        var ratio100 = 0
        var ratio10000 = 0
        var priceOnlyCount = 0
        var gapDates = Set<Int>()
        for (idx, outcome) in outcomes.enumerated() {
            guard let outcome = outcome else { continue }
            let m = jobs[idx].meta
            switch outcome {
            case .gap(let bars, let volRatio, let priceOnly):
                gapFiles += 1
                if priceOnly {
                    priceOnlyCount += 1
                } else if volRatio == 1 { ratio1 += 1 }
                else if volRatio == 100 { ratio100 += 1 }
                else { ratio10000 += 1 }
                outMetas.append(LiveUpsertMeta(file: m.file, code: m.code, name: m.name, type: m.type))
                for b in bars {
                    gapDates.insert(b.date)
                    outBars.append(LiveUpsertBar(file: m.file, date: b.date,
                                                 open: b.open, high: b.high, low: b.low, close: b.close,
                                                 vol: b.vol, amo: b.amo))
                }
            case .upToDate:
                upToDate += 1
            case .suspended:
                suspended += 1
            case .anchorMissing:
                anchorMissing += 1
            case .anomaly(let why):
                if anomalies.count < Self.sampleLimit { anomalies.append("\(m.file) \(why)") }
            case .failed(let why):
                if failures.count < Self.sampleLimit { failures.append("\(m.file) \(why)") }
            }
        }
        let anomalyCount = outcomes.filter { if case .anomaly = $0 { return true }; return false }.count
        let failureCount = outcomes.filter { if case .failed = $0 { return true }; return false }.count

        let dateList = gapDates.sorted()
        let dateSpan = dateList.isEmpty ? "-" : "\(dateList.first!) ~ \(dateList.last!) 共 \(dateList.count) 个交易日"
        let seconds = Date().timeIntervalSince(t0)

        var lines: [String] = []
        lines.append("主库 \(mainLatest) → 今日 \(today)：待补 \(total) 只"
            + "（不可映射 \(unmappable) · 基准行缺 \(noBaseline) · 腾讯无源段 \(noSource)）")
        lines.append("缺口覆盖 \(dateSpan)")
        lines.append(String(format: "自校准量纲：1x %d 只 / 100x %d 只 / 指数折算 %d 只 / 仅补价格 %d 只"
                                  + " · 单源腾讯 · 口径异常 %d 只 · 取数失败 %d 只"
                                  + " · 无重叠校准日 %d 只 · 停牌 %d 只 · 已最新 %d 只（%.1fs）",
                            ratio1, ratio100, ratio10000, priceOnlyCount,
                            anomalyCount, failureCount,
                            anchorMissing, suspended, upToDate, seconds))
        for s in anomalies { lines.append("口径异常：\(s)") }
        for s in failures { lines.append("取数失败：\(s)") }

        publish {
            self.fetchText = "补齐 \(gapFiles) 只 / \(outBars.count) 行 · \(dateSpan)"
            self.detailLines = lines
        }
        DebugLogger.shared.log("[GapBackfill] 取数完成：补齐 \(gapFiles) 只 / \(outBars.count) 行"
            + "（1x \(ratio1) / 100x \(ratio100) / 指数折算 \(ratio10000) · 最新 \(upToDate) · 停牌 \(suspended)"
            + " · 无重叠校准日 \(anchorMissing) · 口径异常 \(anomalyCount) · 失败 \(failureCount)）"
            + "，覆盖 \(dateSpan)，耗时 \(String(format: "%.1fs", seconds))")

        guard !outBars.isEmpty else {
            state = .ok
            statusText = "无缺口行可补"
            verdictText = "无缺口：待补 \(total) 只均无新行（最新 \(upToDate) · 停牌 \(suspended)）"
            DebugLogger.shared.log("[GapBackfill] 无缺口行可写，结束")
            Self.fire(completion)
            return
        }

        // ④ 写入增量库（(file,date) UPSERT：历史遗留的「手」值就地覆盖为「股」→ 断崖消除）
        LiveDataStore.shared.upsertDaily(metas: outMetas, bars: outBars,
                                        updatedAt: Self.utcMidnightEpoch(today)) { [weak self] merge in
            guard let self = self else { return }
            guard merge.ok else {
                self.state = .failed
                self.statusText = "写入增量库失败"
                self.verdictText = "失败：写入增量库 \(merge.message)"
                DebugLogger.shared.log("[GapBackfill] 写入增量库失败 \(merge.message)")
                Self.fire(completion)
                return
            }
            DebugLogger.shared.log("[GapBackfill] 写入增量库成功 \(merge.message)")
            // ⑥ 缺口区间的周/月/季/年线：日线落库后，按「主库最新日所在周期桶 → 今日」逐桶重算
            //    （日线补齐只让日线图连续；周期视图还得从新日线聚合，否则周/月/季/年仍是洞）
            // ⚠️ §11.46 已知限制：缺口**日线**已按「每只自己的锚点」补齐，但周期线重建
            //    （`LiveDataStore.rebuildGapPeriods`）是「**整表清空后按桶重写**」的设计，
            //    其 files 取全库、锚点取单一值 → **不能按锚点分组反复调用**（会让最后一个小组的
            //    锚点覆盖全库周期线，2026-10-19 实测踩到）。故此处仍用全局 `mainLatest` 单次调用：
            //    对落后的 52 只而言，其**日线**已补齐（主库 Sep 23~30 那几根已在），周期线由主库既有
            //    bar 兜底显示；「周期线也按各自锚点重建」列为后续（需改 LiveDataStore 为按 file 取锚点）。
            self.rebuildPeriods(metas: metas, mainLatest: mainLatest, today: today) { period in
                let periodText = period.ok
                    ? " · 周 \(period.weeklyRows) / 月 \(period.monthlyRows)"
                        + " / 季 \(period.quarterlyRows) / 年 \(period.yearlyRows) 行"
                    : " · 周/月/季/年线聚合失败"
                DebugLogger.shared.log("[GapBackfill] 周期聚合：\(period.message)")
                lines.append("周期聚合：" + period.message)
                guard period.ok else {
                    self.state = .failed
                    self.statusText = "周/月/季/年线聚合失败"
                    self.fetchText = "补齐 \(gapFiles) 只 / \(outBars.count) 行（新写入 \(merge.dailyRows) 行）· \(dateSpan)"
                    self.verdictText = "失败：周期聚合 \(period.message)"
                    self.detailLines = lines
                    LiveDataStore.shared.reloadAsync { _ in }
                    Self.fire(completion)
                    return
                }
                // ⑦ 自动合并入主库：五张表（日/周/月/季/年）+ meta.last_date，单事务 UPSERT；
                //    合并器内部含「裁剪增量（保留最新 3 个交易日）→ 热刷新 → 通知全 App 重查」，
                //    其 completion 在热刷新之后回调，此处无需再刷
                guard mergeMain else {
                    // 清单范围前置补缺口：只写增量库（图表按 主库 ∪ 增量库 读取，缺口日即时可见；
                    // 周/月/季/年已由上面的周期聚合写进增量库）→ **不合并主库**：
                    // 合并会把 meta.last_date 顶到今天，令 17:30 的全市场补缺口误判「已最新」而整轮跳过，
                    // 非清单标的的缺口就再也没人补。主库合并留给 17:30 全市场档。
                    self.state = .ok
                    self.statusText = "缺口已补（清单范围，未合并主库）"
                    self.fetchText = "补齐 \(gapFiles) 只 / \(outBars.count) 行（新写入 \(merge.dailyRows) 行）· \(dateSpan)"
                    self.verdictText = "缺口已补（清单范围）：\(gapFiles) 只 / \(outBars.count) 行 · 新写入 \(merge.dailyRows) 行"
                        + " · 量纲 1x \(ratio1) / 100x \(ratio100) / 指数折算 \(ratio10000)"
                        + " · 仅补价格 \(priceOnlyCount) · 单源腾讯"
                        + " · 口径异常 \(anomalyCount) · 取数失败 \(failureCount)"
                        + periodText
                        + " · 未合并主库（留给 17:30 全市场档） · 覆盖 \(dateSpan)"
                    self.detailLines = lines
                    DebugLogger.shared.log("[GapBackfill] 清单范围：跳过合并主库（留给 17:30 全市场档）")
                    Self.fire(completion)
                    return
                }
                self.publish { self.statusText = "合并入主库…" }
                MainDBMerger.shared.mergeIncrementIntoMainDB { merged in
                    DebugLogger.shared.log("[GapBackfill] 自动合并主库：\(merged.ok ? "成功" : "失败") \(merged.message)")
                    lines.append("自动合并主库：" + merged.message)
                    self.state = .ok
                    self.statusText = merged.ok ? "缺口已补（含周/月/季/年线，已合并主库）" : "缺口已补，但合并主库失败"
                    self.fetchText = "补齐 \(gapFiles) 只 / \(outBars.count) 行（新写入 \(merge.dailyRows) 行）· \(dateSpan)"
                    self.verdictText = "缺口已补：\(gapFiles) 只 / \(outBars.count) 行 · 新写入 \(merge.dailyRows) 行"
                        + " · 量纲 1x \(ratio1) / 100x \(ratio100) / 指数折算 \(ratio10000)"
                        + " · 仅补价格 \(priceOnlyCount) · 单源腾讯"
                        + " · 口径异常 \(anomalyCount) · 取数失败 \(failureCount)"
                        + " · 未补（无重叠校准日 \(anchorMissing) · 停牌 \(suspended)）"
                        + periodText
                        + " · " + (merged.ok ? "已合并主库" : "合并主库失败：\(merged.message)")
                        + " · 覆盖 \(dateSpan)"
                    self.detailLines = lines
                    Self.fire(completion)
                }
            }
        }
    }

    /// 缺口区间的周/月/季/年线：读主库「日线（周/月锚桶窗口）」+「季/年当期基期 bar」→ 逐桶聚合。
    /// 季/年**刻意不读整年日线**（160 个交易日 × 3600 只 ≈ 57 万行）：主库那根当期 bar 本身就是
    /// 「该周期起始日 → `mainLatest`」的聚合快照，叠加缺口日线即可（口径同 `mergePeriodBar`）。
    /// 主库数据必须先在 `DatabaseManager.dbQueue` 上读完再进 LiveDataStore 队列（禁止跨队列嵌套）。
    private func rebuildPeriods(metas: [MetaItem], mainLatest: Int, today: Int,
                                completion: @escaping (LiveMergeResult) -> Void) {
        publish { self.statusText = "聚合周/月/季/年线…" }
        // §11.46：锚点**按每只自己的末根日**（缺省回退全局 mainLatest）→ 桶起始日逐只不同，
        // 故主库日线读取窗口取「各只桶起始的最小值 ~ 各自锚点的最大值」，季/年基期 bar 也按各自锚点取。
        var anchorByFile: [String: Int] = [:]
        for m in metas { anchorByFile[m.file] = m.lastDate ?? mainLatest }
        let minAnchor = anchorByFile.values.min() ?? mainLatest
        let maxAnchor = anchorByFile.values.max() ?? mainLatest
        let dailyFrom = Swift.min(KlinePeriod.periodDateRange(.weekly, date: minAnchor).0,
                                  KlinePeriod.periodDateRange(.monthly, date: minAnchor).0)
        var metaIdByFile: [String: Int] = [:]
        for m in metas { metaIdByFile[m.file] = m.id }
        DatabaseManager.shared.performOnDBQueue({ db -> ([String: [KlineItem]], [String: [String: KlineItem]]) in
            let daily = DatabaseManager.readMainDaily(db: db, metaIdByFile: metaIdByFile,
                                                      fromDate: dailyFrom, toDate: maxAnchor)
            var bases: [String: [String: KlineItem]] = [:]
            bases["quarterly"] = DatabaseManager.readMainPeriodBarAtOrBefore(
                db: db, table: "quarterly", metaIdByFile: metaIdByFile, anchorByFile: anchorByFile,
                fromFloor: KlinePeriod.periodDateRange(.quarterly, date: minAnchor).0)
            bases["yearly"] = DatabaseManager.readMainPeriodBarAtOrBefore(
                db: db, table: "yearly", metaIdByFile: metaIdByFile, anchorByFile: anchorByFile,
                fromFloor: KlinePeriod.periodDateRange(.yearly, date: minAnchor).0)
            return (daily, bases)
        }, completion: { (mainDaily, bases) in
            DebugLogger.shared.log("[GapBackfill] 周期聚合：主库日线 [\(dailyFrom), \(maxAnchor)] 覆盖 \(mainDaily.count) 只"
                + " · 基期 bar 季 \(bases["quarterly"]?.count ?? 0) 只 / 年 \(bases["yearly"]?.count ?? 0) 只"
                + " · 锚点逐只 \(minAnchor)~\(maxAnchor)")
            LiveDataStore.shared.rebuildGapPeriods(mainLatest: maxAnchor, referenceDate: today,
                                                   anchorByFile: anchorByFile,
                                                   mainDaily: mainDaily, mainPeriodBars: bases,
                                                   completion: completion)
        })
    }

    /// 没有任何可补作业（全部已最新 / 不可映射 / 无基准行 / 腾讯无源段）
    private func finishEmpty(mainLatest: Int, today: Int, unmappable: Int,
                             noBaseline: Int, noSource: Int,
                             completion: (() -> Void)? = nil) {
        state = .ok
        statusText = "无缺口行可补"
        verdictText = "无缺口：主库 \(mainLatest) → 今日 \(today) 无可补标的"
            + "（不可映射 \(unmappable) · 基准行缺 \(noBaseline) · 腾讯无源段 \(noSource)）"
        DebugLogger.shared.log("[GapBackfill] 无可补作业，结束")
        Self.fire(completion)
    }

    // MARK: - 基准缺失名单（按需查询，不发网络请求）

    /// 复算「基准行缺失」名单（与 [perform] 作业筛选同口径，§11.46）：
    /// **主库缺「该只自己的末根日」那一行**（`daily.date == meta.last_date` 无行）→ 无从自校准、本轮跳过。
    /// （`last_date` 落后于全局最新日不再算缺失——那类现在会被正常补齐。）
    /// 主线程调用；主库查询走 dbQueue（复用补缺口同款「一次 SQL 取全市场」），结果回主线程。
    func queryBaselineMissing(completion: @escaping (Result<(mainLatest: Int, items: [GapBaselineMissingItem]), String>) -> Void) {
        let metas = DatabaseManager.shared.metaList
        guard !metas.isEmpty else {
            completion(.failure("主库 metaList 为空（主库未就绪）"))
            return
        }
        let mainLatest = metas.compactMap { $0.lastDate }.max() ?? 0
        guard mainLatest > 0 else {
            completion(.failure("主库 meta 无 last_date"))
            return
        }
        var metaIdByFile: [String: Int] = [:]
        for m in metas { metaIdByFile[m.file] = m.id }
        DatabaseManager.shared.performOnDBQueue({ db in
            DatabaseManager.readMainLastRows(db: db, metaIdByFile: metaIdByFile)
        }, completion: { baseline in
            var items: [GapBaselineMissingItem] = []
            for m in metas {
                let last = m.lastDate ?? 0
                // §11.46：锚点已是「每只自己的末根日」→ 只有"主库缺自己那一行"才是真的无从自校准。
                // 「last_date 落后于全局最新日」不再算缺失（那类现在会被正常补齐）。
                if baseline[m.file]?.date != last {
                    items.append(GapBaselineMissingItem(
                        file: m.file, code: m.displayCode, name: m.name, lastDate: last,
                        cause: "主库缺末根行（last_date \(last > 0 ? String(last) : "-")）"))
                }
            }
            items.sort { $0.file < $1.file }
            DebugLogger.shared.log("[GapBackfill] 基准缺失名单：\(items.count) 只 / 主库 \(metas.count) 只，主库最新 \(mainLatest)")
            completion(.success((mainLatest, items)))
        })
    }

    // MARK: - 单只取数与自校准（并发执行）

    /// 单源腾讯取数 + 自校准（2026-10-05 起东财下线：批量中途超时/拒连拖垮吞吐，见文件头③）。
    /// 取数层拆两级：HTTP+结构提取（wire 行）留 Swift；行解析+自校准 **Python 优先**
    /// （quote_parse.py op="calibrate"，候选 4 阶段 B），失败/未就绪降级原 Swift 路径。
    /// - Note: `mainLatest` 即**自校准锚点日**（该只主库 `meta.last_date`），调用方按只传入；
    ///   **非 private**：`TencentQuoteFetcher`（清单日更）复用同一条取数+自校准管线，保证两处口径一致。
    func fetchGap(job: GapJob, mainLatest: Int, today: Int, session: URLSession) -> GapOutcome {
        let count = Self.barsCount(from: mainLatest, to: today)
        let (wire, why) = fetchWireRows(item: job.item, from: mainLatest, to: today,
                                        count: count, session: session)
        guard let wireRows = wire, !wireRows.isEmpty else { return .failed(why) }
        // Python 优先：自校准（内含腾讯行解析 + 锚点/停牌/吸附/哨兵/折算全判定）
        if let outcome = Self.pyCalibrate(job: job, wireRows: wireRows, mainLatest: mainLatest) {
            return outcome
        }
        // Swift 降级：行解析 + 原自校准（零行为变化）
        var rows: [SourceBar] = []
        rows.reserveCapacity(wireRows.count)
        for r in wireRows {
            if let bar = Self.parseTencentRow(r) { rows.append(bar) }
        }
        guard !rows.isEmpty else { return .failed(why.isEmpty ? "响应无 K 线数组" : why) }
        return calibrate(job: job, rows: rows, mainLatest: mainLatest)
    }

    /// 自校准 + 缺口行生成（与来源无关：价格逐字段相等 → 量额口径折算 → 只补价格路径）
    func calibrate(job: GapJob, rows: [SourceBar], mainLatest: Int) -> GapOutcome {
        // 基准当天那行（自校准锚点）；源侧没有该行 = 长期停牌、两边无重叠可校准日 → 跳过
        guard let anchor = rows.first(where: { $0.date == mainLatest }) else {
            return .anchorMissing
        }
        let b = job.base
        // ① 价格必须逐字段相等（口径不同：复权 / 代码错配 / 接口换版 → 绝不写库）
        guard Self.near(b.open, anchor.open), Self.near(b.high, anchor.high),
              Self.near(b.low, anchor.low), Self.near(b.close, anchor.close) else {
            return .anomaly(String(format: "价格不符 主库 %.3f/%.3f/%.3f/%.3f 源 %.3f/%.3f/%.3f/%.3f",
                                   b.open, b.high, b.low, b.close,
                                   anchor.open, anchor.high, anchor.low, anchor.close))
        }
        // ② 主库锚点无量额口径（如 MSCI 定制指数官方不发布）→ **只补价格**，vol/amo 写 0 与主库一致
        if b.volume <= 0 {
            let bars = rows.filter { $0.date > mainLatest }.map {
                GapBar(date: $0.date, open: $0.open, high: $0.high, low: $0.low, close: $0.close,
                       vol: 0, amo: 0)
            }
            return bars.isEmpty ? .upToDate : .gap(bars: bars, volRatio: 1, priceOnly: true)
        }
        // 源侧锚点量为 0 → 真实停牌，无从折算
        guard anchor.vol > 0 else { return .suspended }
        // ③ 量比吸附到 1 / 100 / 0.0001（中证指数）/ 1e-7（恒生系）
        let rawVol = b.volume / anchor.vol
        let volRatio: Double
        if Self.volRatioBand1.contains(rawVol) {
            volRatio = 1
        } else if Self.volRatioBand100.contains(rawVol) {
            volRatio = 100
        } else if Self.volRatioBand0_0001.contains(rawVol) {
            volRatio = 0.0001
        } else if Self.volRatioBand1e_7.contains(rawVol) {
            volRatio = 1e-7
        } else {
            return .anomaly(String(format: "量比异常 %.3g（既不像 1/100/1e-4/1e-7）", rawVol))
        }
        // ④ 额比哨兵：rawAmo = 主库 / (源[万]×10000)。个股/普通指数 ≈1（主库元）；
        //    指数折算类（中证/恒生，volRatio<1）主库额 = 源×0.01（PC 实测精确）→ rawAmo ≈1e-6
        if anchor.amo > 0, b.turnover > 0 {
            let expected = volRatio >= 1 ? 1.0 : 1e-6
            let rawAmo = b.turnover / (anchor.amo * 10000)
            if abs(rawAmo - expected) / expected > Self.amoRatioTolerance {
                return .anomaly(String(format: "额比异常 %.4g", rawAmo))
            }
        }
        // ⑤ 生成缺口行：量/额折算到**主库口径**。额：个股=源(万)×10000；指数类=源(万)×0.01。
        //    量：指数折算类主库是**整数舍入**口径 → round 对齐（个股 100x 精确整数，round 无损）
        let amoScale: Double = volRatio >= 1 ? 10_000 : 0.01
        let bars = rows.filter { $0.date > mainLatest }.map {
            GapBar(date: $0.date, open: $0.open, high: $0.high, low: $0.low, close: $0.close,
                   vol: volRatio >= 1 ? $0.vol * volRatio : ($0.vol * volRatio).rounded(),
                   amo: $0.amo * amoScale)
        }
        return bars.isEmpty ? .upToDate : .gap(bars: bars, volRatio: volRatio, priceOnly: false)
    }

    // MARK: - 腾讯 newfqkline 取数

    /// 缺口需要的根数：**自然日差 + 余量**（交易日 ≤ 自然日，余量 10 防长假边界），
    /// 封顶 `maxBars`。接口恒返回「最近 N 根」（起始日会被向前扩，见文件头），
    /// 只要 N ≥ 缺口交易日数 + 1（含锚点日）即正确；若仍不够会缺锚点 → `anchorMissing`
    /// 安全跳过（宁可少补，绝不写错值）。PC 实测 45 根响应 5.8KB vs 320 根 31.6KB（-82%），
    /// 弱网（热点）下直接缩短传输时间。
    static func barsCount(from: Int, to: Int) -> Int {
        guard from > 0, to >= from else { return maxBars }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        func date(_ v: Int) -> Date? {
            var comps = DateComponents()
            comps.year = v / 10000
            comps.month = (v / 100) % 100
            comps.day = v % 100
            return cal.date(from: comps)
        }
        let days: Int
        if let d1 = date(from), let d2 = date(to) {
            days = cal.dateComponents([.day], from: d1, to: d2).day ?? (to - from)
        } else {
            days = to - from
        }
        return Swift.min(maxBars, days + barsMargin)
    }

    /// GET 某只 `[from, to]` 的日线响应数据（**不复权**，与主库同口径）。
    /// 返回 `(响应 Data, 失败原因)`：成功时原因为空串。
    private func fetchData(item: ProbeItem, from: Int, to: Int, count: Int,
                           session: URLSession) -> (Data?, String) {
        // param 必须 6 段：<代码>,day,<起>,<止>,<根数>,bfq（bfq = 不复权；缺这段接口判 bad params）
        let param = "\(item.marketCode),day,\(Self.ymd(from)),\(Self.ymd(to)),\(count),bfq"
        guard let encoded = param.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: Self.klineURLPrefix + encoded) else {
            return (nil, "URL 非法")
        }
        guard let data = getData(url, session) else { return (nil, "HTTP 失败/超时") }
        return (data, "")
    }

    /// 响应 Data → **wire 行数组**（结构提取：code / data.<marketCode> / *day 数组，未做行解析）。
    /// 错误分支与 Python tencent_kline op 镜像（阶段 A PC 差分零差异）。
    private static func wireRowsFromData(_ data: Data, marketCode: String) -> ([[Any]]?, String) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return (nil, "响应非 JSON")
        }
        if let code = (root["code"] as? NSNumber)?.intValue, code != 0 {
            return (nil, "接口 code=\(code) \(root["msg"] as? String ?? "")")
        }
        guard let container = (root["data"] as? [String: Any])?[marketCode] as? [String: Any] else {
            return (nil, "响应无 data.\(marketCode)")
        }
        // `bfq` → `day`；万一接口换版返回复权键，兜底取任一 *day（价格会对不上，由自校准拦下）
        var raw: [[Any]]? = container["day"] as? [[Any]]
        if raw == nil { raw = container["qfqday"] as? [[Any]] }
        if raw == nil {
            for (key, value) in container where key.hasSuffix("day") {
                if let arr = value as? [[Any]] { raw = arr; break }
            }
        }
        guard let rows = raw else { return (nil, "响应无 K 线数组") }
        return (rows, "")
    }

    /// 取某只 `[from, to]` 的日线 → wire 行数组（fetchGap 主路径：行解析随 calibrate 一并下沉）。
    private func fetchWireRows(item: ProbeItem, from: Int, to: Int, count: Int,
                               session: URLSession) -> ([[Any]]?, String) {
        let (data, why) = fetchData(item: item, from: from, to: to, count: count, session: session)
        guard let d = data else { return (nil, why) }
        return Self.wireRowsFromData(d, marketCode: item.marketCode)
    }

    /// 取某只 `[from, to]` 的日线 → 解析后 SourceBar（probeUpToDate 探测用）。
    /// Python 优先：整段解析（结构提取+行解析）下沉 quote_parse.py op="tencent_kline"；
    /// 失败/未就绪降级原 Swift 路径（零行为变化）。
    private func fetchSourceBars(item: ProbeItem, from: Int, to: Int, count: Int,
                                 session: URLSession) -> ([SourceBar]?, String) {
        let (data, why) = fetchData(item: item, from: from, to: to, count: count, session: session)
        guard let d = data else { return (nil, why) }
        if let bars = Self.pyTencentRows(data: d, marketCode: item.marketCode) {
            return (bars, "")
        }
        let (wire, why2) = Self.wireRowsFromData(d, marketCode: item.marketCode)
        guard let rows = wire else { return (nil, why2) }
        var out: [SourceBar] = []
        out.reserveCapacity(rows.count)
        for r in rows {
            if let bar = Self.parseTencentRow(r) { out.append(bar) }
        }
        return (out, "")
    }

    /// 腾讯 newfqkline 响应中**单行** K 线解析（纯函数，供契约测试）：11 字段行数组
    /// [0]日期 [1]开 [2]收 [3]高 [4]低 [5]量(手) [8]额(万元)，解析失败返回 nil
    static func parseTencentRow(_ r: [Any]) -> SourceBar? {
        // 字段顺序：开-收-高-低（见文件头，写错即静默错值）
        guard r.count >= 9,
              let ds = r[0] as? String,
              let date = Int(ds.replacingOccurrences(of: "-", with: "")),
              let open = Self.num(r[1]), let close = Self.num(r[2]),
              let high = Self.num(r[3]), let low = Self.num(r[4]),
              let vol = Self.num(r[5]), let amo = Self.num(r[8]) else { return nil }
        return SourceBar(date: date, open: open, high: high, low: low,
                         close: close, vol: vol, amo: amo)
    }

    /// 同步 GET（并发调用，各自等待）；失败落日志并返回 nil。
    /// 失败短退避重试 `maxAttempts` 次（服务端偶发掐 h2 连接 / 限流都可自愈）
    private func getData(_ url: URL, _ session: URLSession) -> Data? {
        for attempt in 1...Self.maxAttempts {
            if let data = getDataOnce(url, session) { return data }
            if attempt < Self.maxAttempts {
                DebugLogger.shared.log("[GapBackfill] GET 失败，退避重试(\(attempt)) \(url.absoluteString)")
                Thread.sleep(forTimeInterval: Self.retryDelay * Double(attempt))
            }
        }
        return nil
    }

    private func getDataOnce(_ url: URL, _ session: URLSession) -> Data? {
        var req = URLRequest(url: url)
        req.timeoutInterval = Self.requestTimeout
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let sem = DispatchSemaphore(value: 0)
        var out: Data?
        session.dataTask(with: req) { data, response, error in
            defer { sem.signal() }
            guard error == nil else { return }
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard (200..<300).contains(code), let data = data else { return }
            out = data
        }.resume()
        if sem.wait(timeout: .now() + Self.requestTimeout + 5) == .timedOut { return nil }
        return out
    }

    // MARK: - Python 下沉（quote_parse.py，候选 4 阶段 B：calibrate / tencent_kline）

    /// 引擎未就绪一次性日志门闩（calibrate 与 tencent_kline 共用）
    private static var pyNotReadyLogged = false
    /// calibrate 首次成功一次性日志门闩（3000+ 只批量只记一次）
    private static var pyCalibrateOkLogged = false
    /// calibrate 降级日志计数（前 5 次逐条记录，之后静默降级防刷屏）
    private static var pyCalibrateFailCount = 0

    /// Python 优先自校准（quote_parse.py op="calibrate"，内含腾讯 wire 行解析 +
    /// 锚点/停牌/量比吸附/额比哨兵/量额折算全判定；数值经 _num6 规整，与 PC 差分
    /// golden 同口径）。返回 nil = 未就绪/调用失败/输出解码不符 → 调用方降级 Swift。
    /// 仅在后台 queue / concurrentPerform 线程调用（blockingCall 禁主线程）。
    private static func pyCalibrate(job: GapJob, wireRows: [[Any]], mainLatest: Int) -> GapOutcome? {
        guard KlinePythonBridge.shared.isReady else {
            if !pyNotReadyLogged {
                pyNotReadyLogged = true
                DebugLogger.shared.log("[PyBridge] quote_parse calibrate 跳过：引擎未就绪 → 自校准走 Swift（一次性记录）；后台触发引擎加载（本会话一次）")
            }
            KlinePythonBridge.shared.ensureOnce()
            return nil
        }
        let b = job.base
        let input: [String: Any] = [
            "op": "calibrate",
            "base": ["open": b.open, "high": b.high, "low": b.low, "close": b.close,
                     "vol": b.volume, "amo": b.turnover],
            "sourceRows": wireRows,
            "mainLatest": mainLatest,
        ]
        switch KlinePythonBridge.shared.blockingCall(script: "quote_parse", input: input, timeout: 10) {
        case .failure(let e):
            pyCalibrateFailCount += 1
            if pyCalibrateFailCount <= 5 {
                DebugLogger.shared.log("[PyBridge] quote_parse calibrate 失败（\(e)）→ \(job.meta.file) 自校准降级 Swift")
            }
            return nil
        case .success(let data):
            guard let out = decodeCalibrate(data: data) else {
                pyCalibrateFailCount += 1
                if pyCalibrateFailCount <= 5 {
                    DebugLogger.shared.log("[PyBridge] quote_parse calibrate 输出解码失败 → \(job.meta.file) 降级 Swift")
                }
                return nil
            }
            if !pyCalibrateOkLogged {
                pyCalibrateOkLogged = true
                let summary: String
                if case .gap(let bars, _, _) = out { summary = "gap \(bars.count) 行" }
                else { summary = "\(outcomeSummary(out))" }
                DebugLogger.shared.log("[PyBridge] quote_parse calibrate 首次成功：\(job.meta.file) → \(summary)（一次性记录；数值口径 _num6 与 golden 一致）")
            }
            return out
        }
    }

    /// 每次 calibrate 引擎调用带的标的数（§11.43：按批摊薄逐只 ~4.3ms 的固定开销）
    private static let calibrateBatchSize = 60

    /// Python **按批**自校准（`quote_parse.py` op="calibrate_batch"，§11.43）。
    /// §11.46：每项**各带自己的锚点日**（`anchor` = 该只的末根日）；引擎侧入参本就逐项带 `mainLatest`。
    /// - Returns: 与 `items` **同序等长**的数组；`nil` = 引擎没给出该只 → 调用方回退本地 Swift 判定。
    /// - Note: 仅在后台 queue / concurrentPerform 线程调用（`blockingCall` 禁主线程）。
    private static func pyCalibrateBatch(items: [(file: String, base: KlineItem, wireRows: [[Any]], anchor: Int)])
        -> [GapOutcome?] {
        guard !items.isEmpty else { return [] }
        let none = [GapOutcome?](repeating: nil, count: items.count)
        guard KlinePythonBridge.shared.isReady else {
            if !pyNotReadyLogged {
                pyNotReadyLogged = true
                DebugLogger.shared.log("[PyBridge] quote_parse calibrate_batch 跳过：引擎未就绪 → 自校准走 Swift（一次性记录）；后台触发引擎加载（本会话一次）")
            }
            KlinePythonBridge.shared.ensureOnce()
            return none
        }
        let payload: [[String: Any]] = items.map { it in
            ["base": ["open": it.base.open, "high": it.base.high, "low": it.base.low,
                      "close": it.base.close, "vol": it.base.volume, "amo": it.base.turnover],
             "sourceRows": it.wireRows,
             "mainLatest": it.anchor]
        }
        let input: [String: Any] = ["op": "calibrate_batch", "items": payload]
        switch KlinePythonBridge.shared.blockingCall(script: "quote_parse", input: input, timeout: 120) {
        case .failure(let e):
            DebugLogger.shared.log("[PyBridge] quote_parse calibrate_batch 失败（\(e)）→ 本批 \(items.count) 只自校准降级 Swift")
            return none
        case .success(let data):
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let result = obj["result"] as? [String: Any] else {
                DebugLogger.shared.log("[PyBridge] quote_parse calibrate_batch 输出解码失败 → 本批 \(items.count) 只降级 Swift")
                return none
            }
            var out = none
            for (key, value) in result {
                guard let idx = Int(key), idx >= 0, idx < items.count,
                      let r = value as? [String: Any] else { continue }
                out[idx] = decodeCalibrateResult(r)
            }
            // §11.46：逐只判定留痕（便于回答"哪几只是无重叠校准日 / 哪几只已最新"）
            var byVerdict: [String: [String]] = [:]
            for (offset, item) in items.enumerated() {
                let verdict: String
                switch out[offset] {
                case .some(.gap): verdict = "gap"
                case .some(.upToDate): verdict = "已最新"
                case .some(.suspended): verdict = "停牌"
                case .some(.anchorMissing): verdict = "无重叠校准日"
                case .some(.anomaly): verdict = "口径异常"
                case .some(.failed): verdict = "取数失败"
                case .none: verdict = "引擎未判定"
                }
                byVerdict[verdict, default: []].append("\(item.file)@\(item.anchor)")
            }
            for (verdict, files) in byVerdict.sorted(by: { $0.key < $1.key }) {
                DebugLogger.shared.log("[PyBridge] calibrate_batch 判定·\(verdict)：\(files.count) 只"
                                       + " [\(files.prefix(10).joined(separator: " "))\(files.count > 10 ? " …" : "")]")
            }
            if !pyCalibrateOkLogged, out.contains(where: { $0 != nil }) {
                pyCalibrateOkLogged = true
                DebugLogger.shared.log("[PyBridge] quote_parse calibrate_batch 首次成功：本批 \(items.count) 只 / 引擎判定 \(out.filter { $0 != nil }.count) 只（按批，判定口径与逐只完全同一份）")
            }
            return out
        }
    }

    /// GapOutcome 的一句话摘要（日志用，不展开 bars 明细）
    private static func outcomeSummary(_ o: GapOutcome) -> String {
        switch o {
        case .gap: return "gap"
        case .upToDate: return "upToDate"
        case .suspended: return "suspended"
        case .anchorMissing: return "anchorMissing"
        case .anomaly: return "anomaly"
        case .failed: return "failed"
        }
    }

    /// 解码 calibrate op 输出（outcome 五分支 + gap 的 bars/volRatio/priceOnly）。
    private static func decodeCalibrate(data: Data) -> GapOutcome? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let result = obj["result"] as? [String: Any] else { return nil }
        return decodeCalibrateResult(result)
    }

    /// 单只 calibrate 结果字典 → `GapOutcome`（**单只 op 与按批 op 共用**，杜绝第二口径）
    private static func decodeCalibrateResult(_ result: [String: Any]) -> GapOutcome? {
        guard let outcome = result["outcome"] as? String else { return nil }
        switch outcome {
        case "upToDate": return .upToDate
        case "suspended": return .suspended
        case "anchorMissing": return .anchorMissing
        case "anomaly":
            guard let reason = result["reason"] as? String else { return nil }
            return .anomaly(reason)
        case "gap":
            guard let bars = result["bars"] as? [[String: Any]],
                  let volRatio = (result["volRatio"] as? NSNumber)?.doubleValue,
                  let priceOnly = result["priceOnly"] as? Bool else { return nil }
            var out: [GapBar] = []
            out.reserveCapacity(bars.count)
            for bar in bars {
                guard let date = (bar["date"] as? NSNumber)?.intValue,
                      let open = (bar["open"] as? NSNumber)?.doubleValue,
                      let high = (bar["high"] as? NSNumber)?.doubleValue,
                      let low = (bar["low"] as? NSNumber)?.doubleValue,
                      let close = (bar["close"] as? NSNumber)?.doubleValue,
                      let vol = (bar["vol"] as? NSNumber)?.doubleValue,
                      let amo = (bar["amo"] as? NSNumber)?.doubleValue else { return nil }
                out.append(GapBar(date: date, open: open, high: high, low: low,
                                  close: close, vol: vol, amo: amo))
            }
            return .gap(bars: out, volRatio: volRatio, priceOnly: priceOnly)
        default:
            return nil
        }
    }

    /// Python 优先整段解析腾讯响应（quote_parse.py op="tencent_kline"：结构提取 +
    /// 行解析 + 错误分支全下沉）。返回 nil = 未就绪/失败/解码不符 → 调用方降级 Swift
    /// （错误分支由 Swift 原路径给出，二者镜像）。probeUpToDate 探测路径用。
    private static func pyTencentRows(data: Data, marketCode: String) -> [SourceBar]? {
        guard KlinePythonBridge.shared.isReady else {
            if !pyNotReadyLogged {
                pyNotReadyLogged = true
                DebugLogger.shared.log("[PyBridge] quote_parse tencent_kline 跳过：引擎未就绪 → 行解析走 Swift（一次性记录）；后台触发引擎加载（本会话一次）")
            }
            KlinePythonBridge.shared.ensureOnce()
            return nil
        }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let input: [String: Any] = ["op": "tencent_kline", "raw": text, "marketCode": marketCode]
        switch KlinePythonBridge.shared.blockingCall(script: "quote_parse", input: input, timeout: 10) {
        case .failure(let e):
            DebugLogger.shared.log("[PyBridge] quote_parse tencent_kline 失败（\(e)）→ 行解析降级 Swift")
            return nil
        case .success(let out):
            guard let obj = (try? JSONSerialization.jsonObject(with: out)) as? [String: Any],
                  let result = obj["result"] as? [String: Any],
                  let rows = result["rows"] as? [[String: Any]] else {
                DebugLogger.shared.log("[PyBridge] quote_parse tencent_kline 输出解码失败 → 降级 Swift")
                return nil
            }
            var bars: [SourceBar] = []
            bars.reserveCapacity(rows.count)
            for r in rows {
                guard let date = (r["date"] as? NSNumber)?.intValue,
                      let open = (r["open"] as? NSNumber)?.doubleValue,
                      let close = (r["close"] as? NSNumber)?.doubleValue,
                      let high = (r["high"] as? NSNumber)?.doubleValue,
                      let low = (r["low"] as? NSNumber)?.doubleValue,
                      let vol = (r["vol"] as? NSNumber)?.doubleValue,
                      let amo = (r["amo"] as? NSNumber)?.doubleValue else { return nil }
                bars.append(SourceBar(date: date, open: open, high: high, low: low,
                                      close: close, vol: vol, amo: amo))
            }
            return bars
        }
    }

    // MARK: - 工具

    private func publish(_ block: @escaping () -> Void) {
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    /// 相对容差比较（价格逐字段相等判定）
    private static func near(_ a: Double, _ b: Double) -> Bool {
        let scale = max(abs(a), abs(b), 1)
        return abs(a - b) / scale <= priceTolerance
    }

    /// JSON 里的数字（可能是 NSNumber 也可能是字符串）
    private static func num(_ any: Any) -> Double? {
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s) }
        return nil
    }

    /// `20260828` → `2026-08-28`
    private static func ymd(_ date8: Int) -> String {
        let s = String(format: "%08d", date8)
        return "\(s.prefix(4))-\(s.dropFirst(4).prefix(2))-\(s.dropFirst(6))"
    }

    /// 与 `WatchlistSyncManager.utcMidnightEpoch` 同口径（live_meta.updated_at）
    private static func utcMidnightEpoch(_ date8: Int) -> Int {
        guard date8 > 0 else { return 0 }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyyMMdd"
        guard let d = f.date(from: String(date8)) else { return 0 }
        return Int(d.timeIntervalSince1970)
    }
}