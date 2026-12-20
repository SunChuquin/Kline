# Tasks

> 交付纪律（遵循 `.trae/skills/kline-device-validation-loop`）：每个 Task/阶段独立可编译；收尾用
> `bash scripts/kline_deploy_mac.sh "<提交描述>"` 构建安装到 Xcode 当前选中设备（xcodebuild 必须非沙箱）。
> 模拟器/真机上的功能正确性由用户手动验收，不自行定性。

- [x] Task 1: 周期体系收缩为 4 周期（最小 = 周线）
  - [x] SubTask 1.1: `KlinePeriod` 删除 `.daily`，同步 `granularityRank` / `periodDateRange` / `folderName`
  - [x] SubTask 1.2: 所有默认与兜底改 `.weekly`：`ChartConfigStore.selectedPeriod`、`KlineChartView(period:)`、`KlineDetailView.sourcePeriod`、`LinkedViewStore.defaultPeriods = [.weekly, .monthly]`、`setViewCount` 兜底、`KlineDetailView.defaultLinkedPeriod` 兜底
  - [x] SubTask 1.3: `KlineDetailView` 删除 `dailySeries` 及日线加载/预计算/钻取分支（只保留 4 周期）
  - [x] SubTask 1.4: 旧持久化容错：`LinkedViews.json` 周期数组容错解码（丢弃未知周期，不足 2 个回落默认并落盘，`currentSchema` 2→3）；`CustomIndicator.applicablePeriods` 容错解码（丢弃 "日线"，防止整组自定义指标被清空）
  - [x] SubTask 1.5: `KlineChartView.verifyPeriodSignature` 去 daily 推断档；`ChartLayoutKit` 训练标记恒等分支改周线；`KlineData.KlineDataGroup` 死结构删除或改 4 周期
  - [x] SubTask 1.6: 同步检查 `FormulaCenterView` / `FormulaEditorView` / `SystemIndicatorStore` / `CustomIndicatorStore` 遍历 `allCases` 的行为（自动 4 周期）；旧 `daily` 指标目录不再读写
  - 验收：编译通过；周期选择器仅 4 档且默认周线；含 "日线" 的旧 `LinkedViews.json` / 自定义指标数据启动不崩、不丢数据

- [x] Task 2: 数据层去 daily（DatabaseManager + 引擎/桥接）
  - [x] SubTask 2.1: `DatabaseManager` 删除 `fetchDailyData`、`readMainDaily`、`readMainLastRows`；`fetchBars` / `fetchPeriodTable` / `runBarsQuery` 去 `.daily`/`"daily"`；`fetchPeriodLimitedViaEngineBatch` 仅 4 表
  - [x] SubTask 2.2: `tdx_eval.py load_bars_from_db` 允许表集合去 `"daily"`
  - [x] SubTask 2.3: `db_write.py` 只保留 `db_query_batch`（删除 `main_db_merge` / `live_upsert_daily` / `live_trim`）；`DbWriteBridge` 删除 `mainDBMerge` / `liveUpsertDaily` / `liveTrim`
  - [x] SubTask 2.4: `DatabaseManager.dbAuditContext` / 日志去 daily 口径；确认全仓无 `FROM daily`、`table: "daily"`、`.daily` 生产引用
  - 验收：新 schema 主库（无 `daily` 表）下四周期读取、引擎按批取数、指标求值均正常；无 `no such table: daily` 错误日志

- [x] Task 3: 行情 / 公式 / 条件单 / 回测 / 训练切到周线（依赖 Task 1、2）
  - [x] SubTask 3.1: `MarketRowCache` 所有 `table: "daily"` → `"weekly"`（行预取 / 迷你走势 / 公式历史 / 条件单快照）；注释同步
  - [x] SubTask 3.2: `MarketField` 表头文案与相关说明改周线口径（rawValue 不变）；行情/自选/首页/模拟/条件单/预警中“日线/当日”文案改“周线/本周”
  - [x] SubTask 3.3: 公式选股（`FavoritesStore` / `StrategyPickRunner` / `StrategyPickListView`）改周线 80 根与文案
  - [x] SubTask 3.4: 条件单/预警（`SimCondRule` / `SimCondEngine` / `SimStore` / `SimCondEditorView`）注释与文案改周线口径
  - [x] SubTask 3.5: 回测：`BacktestParams.period = .weekly`；年化 252 → 52；`BacktestParamView` 说明改本地周线库
  - [x] SubTask 3.6: 训练：`TrainingSessionController.begin` / `anchorClose` 改 `fetchWeeklyData`；`dailyBars(for:)` → `weeklyBars(for:)`；`LinkedReplaySupport` 形成中K线原料改周线；`ChartLayoutKit` / `TrainingSetupSheet` / `KlineChartView` 注释与文案同步
  - 验收：新库下行情列表有数值（周线口径）、四周期 K 线有图、公式选股/条件单/回测/训练均可触发

- [x] Task 4: 停用设备侧日线链路 + `LiveDataStore` 只读化（Task 2 后可并行于 Task 3）
  - [x] SubTask 4.1: `KlineApp` 移除 `TdxSyncManager.shared.start()`；`LocalUpdateView` 删除「清单标的自动更新」「补缺口」卡片组及状态/弹层/基准缺失逻辑；`FavoritesRefreshButton` 改为本地刷新（`model.refreshCurrentGroup()`）
  - [x] SubTask 4.2: 移除 `TdxSyncManager.swift` / `GapBackfill.swift` / `WatchlistSyncManager.swift` / `TencentQuoteFetcher.swift` / `TdxSyncConfig.swift` / `MainDBMerger.swift` 及其工程引用（`GlobalConfirmRouter` 保留）
  - [x] SubTask 4.3: `LiveDataStore`：`periodTables` 去 `daily`；`schemaSQL` / 统计 / 切片 / 缓存 / `allIncrementRows` 仅 4 表；删除写入与聚合 API（`upsertDaily` / `rebuildCurrentPeriodBars` / `rebuildGapPeriods` / `trim` / `newestDates` / `_dailyRowsLocked`）；`LiveStatusSnapshot` / `LiveReloadSummary` 去 `dailyCount`；保留 `slice` / `coveredFiles` / 指纹 / `reloadAsync` / `startWatching`
  - [x] SubTask 4.4: 清理 `ProfileDetailView` / `DatabaseManager.bumpDataVersion` 等状态与日志中的日线口径
  - 验收：编译无残留引用；启动日志无调度/补缺口；`tdx_live.db`（含或不含 `live_daily`）仅按 4 表参与合并与热重载

- [x] Task 5: 旧持久化 metaID 重锚（可与 Task 3/4 并行）
  - [x] SubTask 5.1: `SimStore` 在 `metaList` 就绪后对 `positions/orders/fills/conditionalOrders/alertRecords` 按 `code`（+`name` 消歧）重锚 `metaID`；有变更走既有落盘一次；未匹配保留并记日志
  - [x] SubTask 5.2: `TrainingStore` 重锚 `train_session.meta_id` 及 `train_cond` / `train_alert` payload 中 metaID（按 code+name）
  - [x] SubTask 5.3: 首页布局指数参数持久化键改为 `meta.file`：`WidgetParamCandidateProvider.candidates(.indices)` / `defaultOrder` 输出 `file`；`HomePageModel.indexRows(selectedIDs:)` 按 `file` 解析；旧纯数字 id 失效回落默认前 N 只；更新相关注释
  - 验收：含旧 metaID 的 `sim.json` 样本在新库启动后指向正确标的；含旧数字 `indices` 的布局回落默认而非错配

- [x] Task 6: 测试更新与端到端验证（依赖 Task 1-5）
  - [x] SubTask 6.1: 更新 `DbWriteParityTests`（移除已删 ops 用例，保留 `db_query_batch` 4 表）、`BacktestAndCalibrateBatchTests`（daily → weekly）及全部 `KlinePeriod.daily` 测试引用
  - [x] SubTask 6.2: 新增持久化容错测试：`LinkedViews.json` / `CustomIndicator.applicablePeriods` 含 "日线" 时不崩且按规则回落/保留
  - [x] SubTask 6.3: 跑相关单测（非沙箱 `xcodebuild test`，指定已 GUI 启动的模拟器 UDID）
  - [x] SubTask 6.4: 替换模拟器沙盒 `Documents/tdx.db` 为新库（**无需 `tdx_daily.db`**；执行前先向用户列影响清单并征得同意），按 `kline-device-validation-loop` 构建安装，交用户验证：周期仅 4 档且默认周线、四周期 K 线正常、行情列表有数据、公式/条件单/回测/训练可用、启动无补缺口/自动更新调度

# Task Dependencies
- Task 2 depends on Task 1（`KlinePeriod` 收敛与调用方编译修复）
- Task 3 depends on Task 1、Task 2
- Task 4 depends on Task 2（`DbWriteBridge` / `db_write.py` 清理）和 Task 1（编译层面）
- Task 5 可独立并行
- Task 6 depends on Task 1-5
