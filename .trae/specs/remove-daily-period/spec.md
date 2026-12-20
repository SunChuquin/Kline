# Kline 停用日线周期（适配无 daily 表的新库） Spec

## Why

`src/tdx_parser.py` 当前把日线拆到独立 `tdx_daily.db` 仅是为了 **parser 自身增量生成更快**；主库 `tdx.db` 只保留 `meta + weekly + monthly + quarterly + yearly + build_state`，不再有 `daily` 表。

用户已明确：**Kline 不再使用 daily 表/日线周期**，最小周期改为**周线**，App 只保留 周 / 月 / 季 / 年。

现有 Kline 代码大量建立在「最小周期 = 日线」的假设上（默认周期、行情预取与快照、公式选股、条件单、回测、训练、指标模板周期、设备侧补缺口/清单日更/合并主库等），同时新库 `meta.id` 全量重排（3,310 只共有标的 0 只同 id），直接换库会全链路失效且持久化状态串标的。必须一次性收敛到 4 周期模型，并**完全不接入 `tdx_daily.db`**（不读、不拷贝、不分发、不同步、不备份）。

### 新旧库实测差异（2026-12-20）

| 维度 | 旧库（模拟器沙盒 `Documents/tdx.db`，1.4 GB） | 新库（`tdx_parser.py` 生成的 `tdx.db`） |
| --- | --- | --- |
| 主库表 | `meta` / `daily` / `weekly` / `monthly` / `quarterly` / `yearly` | `meta` / `weekly` / `monthly` / `quarterly` / `yearly` / `build_state`，**无 `daily`** |
| 日线 | 主库 `daily` 13,871,617 行 | 拆到 `tdx_daily.db`（仅 parser 增量生成加速用，Kline 不用） |
| 周期行数 | weekly 2,929,436 / monthly 698,291 / quarterly 235,687 / yearly 60,537 | weekly 3,307,643 / monthly 787,456 / quarterly 265,491 / yearly 68,107 |
| `meta` 列 | id,file,code,name,type,first_date,last_date,last_size | 同左 + **category, subtype** |
| `meta` 规模 | 3,354（沪深主板 3,197 / 沪深京指数 119 / 扩展行情指数 38） | 3,746（沪深主板 3,193 / 沪深京指数 553；**无扩展行情指数**） |
| `file` 前缀 | `SH#` / `SZ#` / `27#` / `62#` / `102#` | 仅 `SH#` / `SZ#` |
| `meta.id` | 5..3642 | 1..3746；**3,310 只共有标的 0 只同 id**；旧库独有 44 只（38 扩展指数 + 5 主板 + 1 指数），新增 436 只（以指数为主） |
| `type` 口径 | 沪深主板 / 沪深京指数 / 扩展行情指数 | 仍为 沪深主板 / 沪深京指数（`derive_meta_type` 兼容旧三分法） |
| 最新交易日 | 20261218 | 20261218；`meta.last_date` 与 `daily.MAX(date)` 逐只一致（0 失配） |
| 内置种子 `tdx.db` | 旧 schema（meta 1 / daily 8,711） | 已换新 schema（meta 2 / weekly 3,638 / build_state 2，无 `daily`） |

## What Changes

1. **周期体系收缩为 4 周期（最小 = 周线）**
   - `KlinePeriod` 删除 `.daily`；`granularityRank`、`periodDateRange`、`folderName` 同步只保留 weekly / monthly / quarterly / yearly。
   - 所有 `.daily` 默认值/兜底改 `.weekly`：`ChartConfigStore.selectedPeriod`、`KlineChartView(period:)`、`KlineDetailView.sourcePeriod`、`LinkedViewStore.defaultPeriods = [.weekly, .monthly]`、`setViewCount` 兜底、`KlineDetailView.defaultLinkedPeriod` 兜底、`StrategyBacktestModels.BacktestParams.period`。
   - `KlineDetailView` 删除 `dailySeries` 及日线加载/预计算/钻取分支，只加载 4 周期数据。
   - 旧持久化容错（不崩、不丢整套配置）：
     - `LinkedViews.json`：`[KlinePeriod]` 改为容错解码（丢弃 "日线" 等未知值）；有效周期数 < 2 时回落默认双视图（周/月）并落盘；`currentSchema` 2 → 3。
     - `CustomIndicator.applicablePeriods`（UserDefaults `custom_indicators_v1`）：容错解码，丢弃未知周期（"日线"），避免整组自定义指标解码失败被清空。
     - `ChartConfigStore.visibleCountByPeriod` 现有 `KlinePeriod(rawValue:)` 过滤已天然兼容，不改逻辑。
     - `KlineChartView.verifyPeriodSignature` 去掉 `avgGap 0..<4 → .daily` 分支（不再按日线推断）。
     - `ChartLayoutKit` 训练标记聚合的「日线恒等」分支改按最小周期（周线）处理；`ChartGestureHandlers` 滑动切周期随 `allCases` 自动变 4 档。
     - `SystemIndicatorStore` / `CustomIndicatorStore` / `FormulaEditorView` / `FormulaCenterView` 等遍历 `KlinePeriod.allCases` 自动缩为 4 周期；沙盒旧 `Documents/indicator/daily`、`Documents/formula/daily` 目录不再读写（保留不清理）。
     - `KlineData.KlineDataGroup`（含 `dailyData` 的死结构）删除或改为 4 周期字段。

2. **数据层去 daily：只读主库 4 周期表，不接入 `tdx_daily.db`**
   - `DatabaseManager`：删除 `fetchDailyData`、`readMainDaily`、`readMainLastRows`（仅补缺口用的锚点行查询）；`fetchBars` / `fetchPeriodTable` / `runBarsQuery` 去掉 `.daily`/`"daily"` 分支；`fetchPeriodLimitedViaEngineBatch` 只接受 4 表；`dbAuditContext` 去 daily。
   - `tdx_eval.py load_bars_from_db` 允许表集合去 `"daily"`；`db_write.py` 仅保留 `db_query_batch`（移除 `main_db_merge` / `live_upsert_daily` / `live_trim`）；`DbWriteBridge` 删除 `mainDBMerge` / `liveUpsertDaily` / `liveTrim`。
   - `tdx_daily.db` 完全无关：不 ATTACH、不拷贝种子、不加入 LAN `.main` 清单、不加入备份白名单、不参与任何合并；内置种子 `tdx.db` 已是新 schema，继续沿用（无种子日线库）。

3. **行情 / 公式 / 条件单 / 回测 / 训练统一以周线为最小数据粒度**
   - `MarketRowCache`：全部 `fetchPeriodLimitedViaEngineBatch(table: "daily")` → `"weekly"`（行预取 2 根、迷你走势 80 根、公式历史 80 根、条件单快照 80 根）；`quote_snapshot.py` 纯函数契约不变。
   - 字段口径变为周线：最新价 = 最新周线 close、prevClose = 上一周 close、change/changePct = 周涨跌、open/high/low/volume/turnover = 本周口径、量比/多日涨幅/MA = 周线根数口径。
   - `MarketField.title` 与相关说明文案改为周线口径（如 现价→周收、昨收→上周收、今开→本周开、涨跌幅→周涨跌幅；**rawValue 不变**，避免用户已保存的列配置失效）；行情/自选/首页/模拟/条件单/预警中“日线/当日”文案同步改为“周线/本周”。
   - 公式选股：`FavoritesStore` / `StrategyPickRunner` 的 `prepareFormulaHistory` 取周线 80 根；`StrategyPickListView` 提示改“本地周线库最后一根”。
   - 条件单/预警：`SimCondEngine` / `SimCondRule` / `SimStore` / `SimCondEditorView` 的快照与 MA 来自周线（周均线），仅更新注释与说明文案。
   - 回测：`BacktestParams.period = .weekly`；`StrategyBacktestEngine` 年化系数 252 → 52；`days` 语义变为周线根数；`BacktestParamView` 说明改“回测基于本地周线库”。
   - 训练：`TrainingSessionController.begin` / `anchorClose` 改用 `fetchWeeklyData`；`dailyBars(for:)` → `weeklyBars(for:)`；推进一根 = 推进一根周线；`LinkedReplaySupport` 形成中K线聚合源改周线（`linkSourceCache.request(period: .weekly)`，周线→月/季/年合成）；`ChartLayoutKit` 恒等周期改周线；相关注释/文案同步。
   - `KlineDetailView` 周期选择器 / 预计算 / 钻取自动只覆盖 4 周期。

4. **设备侧日线依赖链路停用**
   - 停用并移除入口：`KlineApp` 不再调用 `TdxSyncManager.shared.start()`；`LocalUpdateView` 删除「清单标的自动更新」「补缺口」两个卡片组及状态/弹层入口；`FavoritesRefreshButton` 改为本地刷新（`model.refreshCurrentGroup()`），移除对 `WatchlistSyncManager` / `TdxSyncConfig` 依赖。
   - 移除强依赖 `live_daily` 的 6 个文件及其工程引用：`TdxSyncManager.swift`、`GapBackfill.swift`、`WatchlistSyncManager.swift`、`TencentQuoteFetcher.swift`、`TdxSyncConfig.swift`、`MainDBMerger.swift`（`GlobalConfirmRouter` 组件保留，不再有补缺口触发）。
   - `LiveDataStore` 退化为**只读增量库**：`periodTables = ["weekly","monthly","quarterly","yearly"]`；`schemaSQL` 与统计/切片/缓存仅针对 4 表（`_refreshStatsLocked` 用 4 表聚合 latest/earliest，去掉 `dailyCount`；`LiveStatusSnapshot` / `LiveReloadSummary` 去掉日线计数或改为周期行数）；保留 `slice` / `coveredFiles` / 指纹 / `reloadAsync` / `startWatching` 与启动首次打开。
   - 删除 `LiveDataStore` 写入/聚合 API：`upsertDaily`、`rebuildCurrentPeriodBars`、`rebuildGapPeriods`、`trim`、`newestDates`、`allIncrementRows`、`_dailyRowsLocked` 等；旧 `tdx_live.db` 若仍含 `live_daily` 表则忽略不读，不影响可用性（可用性只校验 `live_meta`）。
   - `DatabaseManager.bumpDataVersion` 等日志中的“日线N行”改为周期口径；`ProfileDetailView` 文案同步。
   - `quote_parse.py` / `period_aggregate.py` 为纯函数脚本：生产不再被调用，保留给既有契约测试（后续可单独清理）；`tdx_eval.py` 仅去掉 daily 表名。

5. **meta 变化与 metaID 重锚**
   - 新库 `meta.type` 仍为 沪深主板 / 沪深京指数，行情页/搜索页/首页/训练交收规则的三分法匹配继续有效；`扩展行情指数` 分支命中 0 条（无害）；`category/subtype` 本期不接入 `MetaItem`。
   - 可见变化：指数 119 → 553、总标的 3,354 → 3,746（预取量约 +11.7%）；默认前 4 只沪深京指数变为 上证指数 / Ａ股指数 / 工业指数 / 商业指数。
   - metaID 漂移重锚（3,310 只共有标的 id 全部变化）：
     - `SimStore`：`metaList` 就绪后对 `positions/orders/fills/conditionalOrders/alertRecords` 的 `metaID` 按 `code`（`600519.SH` / `SH600519` / 6 位；带后缀按交易所，未带用 `name` 消歧）重锚到当前库 id，有变更经既有落盘路径写回一次；匹配不到保留原值并记日志。
     - `TrainingStore`：`train_session.meta_id` 及 `train_cond`/`train_alert` payload 中 metaID 按 `code` + `name` 重锚。
     - 首页布局指数参数：`WidgetParamCandidateProvider` `.indices` 候选 id 改为 `meta.file`；`HomePageModel.indexRows(selectedIDs:)` 按 `file` 解析；旧纯数字 id 视为失效 → 回落默认前 N 只，禁止按新库同号 id 错配。
     - 不改：`FavoritesStore` v5（已用 `file`）；`LinkedViewStore` 不持久化 metaID；搜索历史存 code/type。

6. **测试与验证**
   - 更新单测：`DbWriteParityTests`（移除已删 ops 用例，保留 `db_query_batch` 4 表用例）；`BacktestAndCalibrateBatchTests`（daily → weekly）；全局清理 `KlinePeriod.daily` 引用；新增 `LinkedViews` / `CustomIndicator` 旧数据（含 "日线"）容错解码测试。
   - `KlineTests/Fixtures/{period_aggregation,quote_parsing}.json` 中的 `"daily"` 是纯函数入参键（原始日线行数组），非周期枚举，不改脚本。
   - 模拟器端到端（替换沙盒数据库前须列影响清单并征得用户同意）：仅放新 `tdx.db`（无需 `tdx_daily.db`；`tdx_live.db` 可保留，其 `live_daily` 被忽略），验证：无日线周期选项、四周期 K 线正常、行情列表有数据（周线口径）、公式/条件单/回测/训练可用、启动无补缺口/自动更新调度日志。

## Impact

- Affected specs: 周期模型与 UI、主库读取层、行情/公式/条件单/回测/训练、增量库、本地更新/同步入口、持久化迁移。
- Affected code:
  - `Kline/Data/KlineData.swift`、`Kline/Data/DatabaseManager.swift`、`Kline/Data/LiveDataStore.swift`（另有 `Kline/Data/MainDBMerger.swift` 移除）
  - `Kline/Chart/KlineDetailView.swift`、`KlineChartView.swift`、`ChartConfigStore.swift`、`LinkedViewStore.swift`、`ChartLayoutKit.swift`、`ChartGestureHandlers.swift`、`LinkedReplaySupport.swift`
  - `Kline/Market/MarketRowCache.swift`、`MarketField.swift`
  - `Kline/Formula/FormulaCenterView.swift`、`FormulaEditorView.swift`、`CustomIndicator.swift`、`StrategyPickRunner.swift`、`StrategyPickListView.swift`、`SystemIndicatorStore.swift`
  - `Kline/Training/TrainingSessionController.swift`、`TrainingSetupSheet.swift`
  - `Kline/Backtest/StrategyBacktestModels.swift`、`StrategyBacktestEngine.swift`、`BacktestParamView.swift`
  - `Kline/Trading/SimCondRule.swift`、`SimCondEngine.swift`、`SimStore.swift`、`Simulation/SimCondEditorView.swift`
  - `Kline/Favorites/FavoritesStore.swift`（注释/取数）、`FavoritesPageKit.swift`（刷新按钮）
  - `Kline/App/KlineApp.swift`、`Kline/Profile/LocalUpdateView.swift`、`ProfileDetailView.swift`
  - 移除：`Kline/Infrastructure/TdxSyncManager.swift`、`GapBackfill.swift`、`WatchlistSyncManager.swift`、`TencentQuoteFetcher.swift`、`TdxSyncConfig.swift`、`Kline/Data/MainDBMerger.swift`
  - Python/桥接：`Kline/PyScripts/tdx_eval.py`、`Kline/PyScripts/db_write.py`、`Kline/Python/DbWriteBridge.swift`
  - 测试：`KlineTests/DbWriteParityTests.swift`、`BacktestAndCalibrateBatchTests.swift` 等
- Not affected / 不改：`src/tdx_parser.py`、`src/contract_golden.py`；`Kline/PyScripts/quote_snapshot.py`（纯函数）；`Kline/PyScripts/period_aggregate.py`（纯函数）；`FavoritesStore` v5 磁盘键；`Kline/Infrastructure/LANSyncSupport.swift` / `KlineHTTPServer.swift`（`.main` 仍只 `tdx.db`，备份白名单不加 `tdx_daily.db`）。

## ADDED Requirements

### Requirement: 周期集合仅含周 / 月 / 季 / 年
The system SHALL 仅提供 `weekly / monthly / quarterly / yearly` 四个周期，最小周期为周线，默认周期为周线。

#### Scenario: 周期选择器与默认周期
- **WHEN** 用户打开 K 线详情页或周期切换入口
- **THEN** 周期列表只有 周线/月线/季线/年线 4 档，默认选中周线；联动视图默认布局为 `[周线, 月线]`

#### Scenario: 旧持久化配置含“日线”
- **WHEN** `Documents/LinkedViews.json` 中周期数组含 `"日线"`，或 `custom_indicators_v1` 的 `applicablePeriods` 含 `"日线"`
- **THEN** 解码不失败：未知周期条目被丢弃；`LinkedViews` 有效周期不足 2 个时回落默认 `[周线, 月线]` 并落盘；自定义指标其余字段完整保留

### Requirement: 周线为最小数据粒度
The system SHALL 使行情行缓存、迷你走势、公式选股、条件单快照、回测与训练全部从主库 `weekly` 表取数，不再存在任何 `daily` 表查询。

#### Scenario: 行情预取与快照
- **WHEN** 行情页/自选页某标的完成预取与引擎快照
- **THEN** 数据来自 `tdx.db` 的 `weekly` 表最近 2 根；最新价/涨跌幅等字段按周线口径计算并显示，不再触发 `daily` SQL

#### Scenario: 公式选股与条件单
- **WHEN** 用户刷新公式选股分组或触发条件单检查
- **THEN** 公式历史与条件单快照为 `weekly` 最近 80 根（周均线等按周线根数计算）

#### Scenario: 回测与训练
- **WHEN** 运行历史回测或开启单人训练
- **THEN** 回测默认周期为周线（年化按 52 周计）；训练序列来自 `weekly` 表，推进一根 = 推进一根周线；形成中 K 线以周线为原料合成

### Requirement: 不接入 `tdx_daily.db`
The system SHALL 不读取、不拷贝、不分发、不同步、不备份 `tdx_daily.db`；主库缺失 `daily` 表时所有 4 周期查询正常工作。

#### Scenario: 新库单文件启动
- **WHEN** `Documents` 仅有新 schema 的 `tdx.db`（无 `daily` 表、无 `tdx_daily.db`）
- **THEN** App 正常启动与加载；四周期 K 线、行情、公式、回测、训练均可用；日志无 `no such table: daily` 类查询失败（残留无效路径除外）

### Requirement: 设备侧日线依赖链路停用
The system SHALL 停用补缺口、清单标的自动更新、到点调度与合并主库；`LiveDataStore` 仅保留 4 周期表只读能力。

#### Scenario: 启动与本地更新页
- **WHEN** App 启动或打开个人中心「本地更新」区域
- **THEN** 不启动 `TdxSyncManager` 定时调度；不显示「清单标的自动更新」「补缺口」卡片；自选页刷新按钮只做本地刷新

#### Scenario: 增量库仍可读 4 周期表
- **WHEN** `Documents/tdx_live.db` 存在（含或不含 `live_daily` 表）
- **THEN** `LiveDataStore` 正常可用：按 `file` 读取 `live_weekly/monthly/quarterly/yearly` 切片并参与「live 覆盖 main」合并；`live_daily` 被忽略不读；指纹监视/热重载正常

### Requirement: 持久化 metaID 重锚
The system SHALL 在新主库 `metaList` 就绪后，把旧持久化数据里已漂移的 `metaID` 按 `code`（+`name`）重锚到新库 id；无法匹配的保留原值并记日志。

#### Scenario: 模拟盘持仓/委托恢复
- **WHEN** 旧 `sim.json` 中某持仓 `metaID=383, code="600519.SH", name="浦发银行"` 在新库（id=200）下载入
- **THEN** 该记录 `metaID` 更新为 200 并落盘一次；行情/下单/预警/清单并集指向 600519 对应新标的

#### Scenario: 训练会话与首页指数配置
- **WHEN** `train_session` 中存在旧 `meta_id` 但 code/name 可匹配，或布局 JSON 的 `indices` 参数仍是旧纯数字 id
- **THEN** 训练会话 `meta_id` UPDATE 为新 id（匹配不到保留）；布局旧数字 id 判定失效并回落默认前 N 只，不按新库同号 id 错配

## MODIFIED Requirements

### Requirement: DatabaseManager K 线读取
原实现读取五张周期表（含 daily）。改为只读 `meta + weekly/monthly/quarterly/yearly`；不再提供 `fetchDailyData` / `readMainDaily` / `readMainLastRows`；按批引擎取数 `db_query_batch` 只传 4 个表名。

### Requirement: LiveDataStore 增量库读取
原实现为五表读写层（含 `live_daily` 写入与设备侧重算周期）。改为只读 4 表：`periodTables = ["weekly","monthly","quarterly","yearly"]`；`slice` / `coveredFiles` / 指纹 / 热重载保留；写入与周期重算 API 删除。

### Requirement: 行情字段快照口径
原字段基于日线最近 2 根/80 根计算。改为基于周线最近 2 根/80 根计算；表头标题与说明文案同步为周线口径，字段 rawValue 不变。

### Requirement: 指标模板周期目录
原按 5 周期目录同步/落地指标模板。改为按 4 周期（无 `daily` 目录）；旧 `daily` 目录文件不再读取。

## REMOVED Requirements

### Requirement: 日线周期与 daily 表数据
**Reason**: parser 新主库不再生成 `daily` 表（日线拆分仅服务 parser 增量生成）；Kline 明确不再使用日线周期/日线表。
**Migration**: 最小周期统一改为周线；相关默认值、取数、缓存、公式/条件单/回测/训练与持久化容错按本 spec 调整。

### Requirement: 设备侧补缺口 / 清单标的自动更新 / 到点调度 / 合并主库
**Reason**: 整条链路以 `live_daily` 为核心、依赖主库日线锚点与日线落库，与「停用 daily 表」不一致。
**Migration**: 主库更新改由 PC 侧 `tdx_parser.py` 快速增量生成后整库推送 `tdx.db`；App 侧移除这些入口与调度，保留 `LiveDataStore` 对 4 周期增量库的只读合并能力。
