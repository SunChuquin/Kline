# Checklist

## 周期体系（Task 1）

- [x] `KlinePeriod` 仅有 weekly/monthly/quarterly/yearly 四个 case，相关 switch/rank/日期范围/目录名完整
- [x] 默认周期与兜底均为 `.weekly`（ChartConfigStore / KlineChartView / KlineDetailView / LinkedViewStore / BacktestParams）
- [x] 周期选择器只显示 4 档，默认选中周线
- [x] `KlineDetailView` 不再有 `dailySeries` 与日线加载/预计算/钻取分支
- [x] `LinkedViews.json` 含 "日线" 时容错解码不崩溃；有效周期不足 2 个回落 `[周线, 月线]` 并落盘（schemaVersion 升级）
- [x] `CustomIndicator.applicablePeriods` 含 "日线" 时容错解码，自定义指标列表不被清空
- [x] `KlineChartView.verifyPeriodSignature` 不再推断 `.daily`；`ChartLayoutKit` 训练标记恒等分支改为周线
- [x] 旧 `Documents/indicator/daily`、`Documents/formula/daily` 不再读写且不报错

## 数据层去 daily（Task 2）

- [x] `DatabaseManager` 无 `fetchDailyData` / `readMainDaily` / `readMainLastRows` 及任何 `daily` SQL 分支
- [x] `fetchBars` / `fetchPeriodTable` / `fetchPeriodLimitedViaEngineBatch` 仅处理 4 个周期表
- [x] `tdx_eval.py` 允许表集合不含 `daily`；`db_write.py` 仅保留 `db_query_batch`；`DbWriteBridge` 已删除三个写 op
- [x] 主库无 `daily` 表时四周期读取、指标求值、按批取数均正常，无 `no such table: daily` 日志
- [x] 代码/同步清单/备份白名单均无 `tdx_daily.db` 引用（不接入独立日线库）

## 行情 / 公式 / 条件单 / 回测 / 训练（Task 3）

- [x] `MarketRowCache` 全部取数走 `weekly`（行预取 / 迷你走势 / 公式历史 / 条件单快照）
- [x] `MarketField` 表头与说明文案为周线口径且 rawValue 未变；相关页面无残留“日线/当日”误导文案
- [x] 公式选股按周线 80 根计算，提示文案更新
- [x] 条件单/预警快照与均线按周线口径工作
- [x] 回测默认周线、年化按 52 周计算、说明文案更新
- [x] 训练序列走 `weekly`；形成中 K 线聚合源改周线；推进逻辑与 UI 文案一致
- [x] 新库在模拟器上：行情列表数值非空、四周期 K 线正常、公式/条件单/回测/训练可触发

## 设备侧链路停用 / 增量库只读（Task 4）

- [x] `KlineApp` 启动不再调用 `TdxSyncManager.shared.start()`
- [x] `LocalUpdateView` 不再展示「清单标的自动更新」「补缺口」卡片组与基准缺失弹层
- [x] `FavoritesRefreshButton` 只做本地刷新，不再依赖 `WatchlistSyncManager` / `TdxSyncConfig`
- [x] 6 个日线强依赖文件（TdxSyncManager / GapBackfill / WatchlistSyncManager / TencentQuoteFetcher / TdxSyncConfig / MainDBMerger）已移除或彻底断开引用
- [x] `LiveDataStore.periodTables` 只有 4 张周期表；`slice` / `coveredFiles` / 指纹 / 热重载正常
- [x] `LiveDataStore` 写入/聚合 API 已删除；`LiveStatusSnapshot` / `LiveReloadSummary` 无 daily 计数
- [x] 旧 `tdx_live.db` 含 `live_daily` 表时被忽略、不影响可用性与合并结果

## metaID 重锚（Task 5）

- [x] `SimStore` 在 `metaList` 就绪后按 `code`（+`name` 消歧）重锚持仓/委托/成交/条件单/预警的 `metaID`，变更落盘一次，未匹配保留并记日志
- [x] `TrainingStore` 重锚 `train_session.meta_id` 及条件/预警 payload 中的 metaID
- [x] 首页布局指数参数改用 `meta.file` 持久化（`WidgetParamCandidateProvider` / `HomePageModel.indexRows`）
- [x] 旧布局中的纯数字 `indices` 参数被判定失效并回落默认前 N 只，不出现错配

## 测试与验证（Task 6）

- [x] `DbWriteParityTests` / `BacktestAndCalibrateBatchTests` 等单测已更新并通过
- [x] 新增持久化容错测试（LinkedViews / CustomIndicator 含 "日线"）通过
- [x] 全仓搜索无生产代码 `.daily` / `"daily"` / `FROM daily` 残留（测试 fixture 的纯函数输入键除外）
- [x] 模拟器放入新 `tdx.db`（无需 `tdx_daily.db`）后：无日线周期选项、四周期 K 线有图、行情列表有数据、启动无补缺口/自动更新调度（已由启动截图 + UI test03 + SH#600000 四周期数据抽查验证）
