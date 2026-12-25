# Kline 指标计算与缓存原理教程

> 目标读者：想弄清「指标到底什么时候算、在哪里算、算了几遍、能不能复用」的开发者。
> 依据：2026-12-25 当前仓库代码（`f2b30f6`）。文中行号会随改动漂移，定位以符号名为准。
> 结论先行：**当前确实是「各算各的」——不仅主图/副图/不同指标各自独立求值，同一个指标公式内部的每个输出行也各自独立求值**；结果层缓存很完整，但中间表达式层没有共享。优化空间明确，先做「公式内单遍求值」即可拿到约 1.5~2.4 倍的计算提速（实测见 §4）。

---

## 0. 结论速览

1. **计算不是按「(标的, 周期) 里所有指标合并求值」**：主图各指标公式、三个副图公式各自作为一段公式文本送进 Python 引擎；引擎内部没有跨公式的中间结果共享。你举的「主图和副图都算 `MA(C,5)`」在机制上完全可能发生（例如主图 MA + 自定义副图），内置公式里也存在真实的跨指标重叠（`MA(CLOSE,20)` 在 MA/BOLL/XS2，`EMA(CLOSE,12)` 在 GMMA/MACD/TRIX 等）。
2. **更严重、必然发生的重复在同一公式内部**：为了让主图能做「输出行级缓存」和「行级错误隔离」，公式被拆成「每条输出线一个 unit」，每个 unit 都携带一份完整依赖闭包，求值时每个 unit 都从空的变量表重新执行依赖。KDJ 7 条语句按 unit 求值会执行 17 条（RSV 算 3 遍、K 算 3 遍、D 算 2 遍）；CMK 10 条语句执行 26 条（HV/LV 各 5 遍、HLC 4 遍）。这与选了哪些指标无关。
3. **默认组合实测**（主 MA+CMK，副 CDJ+COL+MACD，800 根合成 K 线）：当前 80 次函数调用；同一公式改为单遍共享变量表只需 31 次（−61%）；本机 CPython 13 全路径耗时 39.0ms → 16.6ms（约 **2.35 倍**），所有输出值逐位一致。
4. **优化优先级**：先做「**同一公式内单遍求值**」（收益最大、改动集中在 Python 求值器、不破坏现有缓存与错误隔离），再做「**同一次调用内公共子表达式记忆化**」（补齐跨指标重复 + 同一表达式内重复调用，在方案 A 之上再降约 7%~25% 调用，视组合而定）。
5. **现有缓存没有白做**：已有 4 层结果缓存（视图内存 / ChartCacheStore LRU / 磁盘 pack+manifest / 全市场预热），解决的是「算过的结果不要重算」。但缓存未命中时（首次建缓存、数据集或构建指纹变化、改指标、前台首屏近似 + 后台全量预取）上述重复会被完整放大。

---

## 1. 先建立地图：数据、公式、结果、缓存

### 1.1 基本对象

| 概念 | 代码位置 | 说明 |
|---|---|---|
| K 线数据 | `KlineItem`（`Kline/Data/`） | `[KlineItem]` 按 `date` **升序（旧→新）** 送入指标引擎；数据库查询本身是 DESC，图表与预热都会先翻成升序 |
| 指标公式 | [`SystemIndicatorStore`](file:///Volumes/home/repositories/Kline2/Kline/Formula/SystemIndicatorStore.swift#L17-L100) | 每个周期一套目录 `Documents/indicator/<weekly/monthly/quarterly/yearly>/*.tdx`；**参数直接写在模板文本里**（没有占位符；`formula(for:values:period:)` 传 `[:]` 原样返回模板） |
| 主图选择 | `ChartConfigStore.mainIndicators(for:)` | 主图可多选 `SCOPE=main` 的 `.tdx` 指标 + 可选自定义指标；默认 `["MA", "CMK"]` |
| 副图选择 | `ChartConfigStore.subSelections(for:)` | 固定 3 个槽位，按周期记忆；默认 `CDJ / COL / MACD`（[`defaultSubSelections`](file:///Volumes/home/repositories/Kline2/Kline/Chart/ChartConfigStore.swift#L184-L196)） |
| 一次计算请求 | [`PrefetchCalcRequest`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L138-L169) | `calcStart/calcEnd` + 裁剪后的 `data/volumes/turnovers` + `mainFormulas/mainIDs` + 3 个 `subs` |
| 求值输出 | `TDXOutputLine` | 值序列 + `opts`（线型/颜色/线宽）+ SAR 方向 + STICKLINE 第二端值 + 通道标注等 |
| 渲染曲线 | [`IndicatorLine`](file:///Volumes/home/repositories/Kline2/Kline/Chart/ChartTypes.swift#L42-L62) | `TDXOutputLine` 经 Swift 配色/样式组装后得到，写入缓存与绘制模型 |
| 配置指纹 | [`currentConfigParts`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L1477-L1506) | 4 段字符串：`main` + `subs[0..2]`，各段包含指标 id 与**完整公式文本**；`fullFingerprint` 用 `\u{1F}` 连接 |
| 数据指纹 | [`computeDatasetFingerprint`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorDiskCache.swift#L577-L594) | `schema=3 | build=CFBundleVersion | baseline=… | tdx.db:size:mtime | tdx_live.db:size:mtime` |

### 1.2 四层缓存各自管什么

| 层 | 位置 | 粒度 | 存什么 | 命中 / 失效 |
|---|---|---|---|---|
| ① 视图内存 | `IndicatorComputationStore`（[IndicatorPipeline.swift](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L17-L92)）+ `SubChartModel` | 每个 `KlineChartView` 实例 | `mainCurves`、`mainCache`（主图行缓存）、`coverageStart/End`、`bgCoverageEnd`、三副图 `curves` | 视图 init 时若 `entry.configFingerprint` 一致且曲线长度对齐 → 恢复；否则从空状态开始 |
| ② 图表缓存仓库 | [`ChartCacheStore.Entry`](file:///Volumes/home/repositories/Kline2/Kline/Chart/ChartCacheStore.swift#L17-L96) | `(metaId, period)`，内存 LRU 最多 12 个标的 | 主/副图曲线、`mainCache` 行缓存、覆盖区间、`prefetchDone`/`isPrefetching`、`configFingerprint` | 配置指纹变化 → [`invalidateIfConfigChanged`](file:///Volumes/home/repositories/Kline2/Kline/Chart/ChartCacheStore.swift#L152-L169) 清空；内存没有时按需从磁盘读 |
| ③ 磁盘缓存 | [`IndicatorDiskCache`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorDiskCache.swift#L475-L1092) | `Documents/IndicatorCache/`：`manifest.json` + 4 个周期 `pack_*.bin` | 二进制编码的 `Entry`（`EntryDiskCodec`）+ `EntryMeta` 偏移/长度/指纹 | 数据指纹变化整库失效；配置变化按 4 段 part 指纹做 `clean / partial / full` 增量重写 |
| ④ 全市场预热 | [`FullMarketIndicatorWarmup`](file:///Volumes/home/repositories/Kline2/Kline/Chart/FullMarketIndicatorWarmup.swift#L16-L431) | 全市场标的 × 4 周期 | 不是新存储，是批量生产者：算完写 ② 并落 ③ | 启动（DB + 引擎就绪、延迟 1.5s）或配置变化（防抖 1.5s）；`clean` 跳过、`partial` 只算变化 part |

补充：
- **草稿模式**（[`IndicatorDraftSession`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorDraftSession.swift#L23-L172)）会把当前标的所有周期 Entry 深拷贝到隔离字典 `draftEntries`，期间不写全量缓存/磁盘；提交才按变化周期/part 重算全市场缓存。
- **复盘/训练 as-of** 另有一层 `AsOfValueCache`（[`LinkedReplaySupport.swift`](file:///Volumes/home/repositories/Kline2/Kline/Chart/LinkedReplaySupport.swift#L181-L286)），按 `(标的, 周期, 来源周期, 日期, 配置指纹)` 缓存合成点的指标结果。

---

## 2. 执行流程：一次刷新从触发到落盘

### 2.1 打开页面 / 切换周期

1. `KlineDetailView.loadData` 查四个周期的 K 线数组（[`KlineDetailView.swift`](file:///Volumes/home/repositories/Kline2/Kline/Chart/KlineDetailView.swift#L2359-L2388)），`KlineChartView` 以 `(series, period, metaId)` 构造；切周期/换标的通过 `.id(series.sorted)` 让视图**重新创建**（[`KlineDetailView.swift`](file:///Volumes/home/repositories/Kline2/Kline/Chart/KlineDetailView.swift#L2337)）。
2. `IndicatorComputationStore.init`（[`IndicatorPipeline.swift`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L74-L92)）：
   - 一次性算全量跳空缺口 `computeGaps(all)`；
   - 取 `ChartCacheStore.entry(for: metaId, period:)`（内存没有则从磁盘 `loadEntry`）；
   - 若 `entry.configFingerprint == currentConfigFingerprint(period:)` 且 `entry.mainCurves` 的每条值数组长度等于当前数据根数 → 恢复 `mainCurves / mainCache / coverage / bgCoverageEnd`。
3. `onAppear`（[`KlineChartView.swift`](file:///Volumes/home/repositories/Kline2/Kline/Chart/KlineChartView.swift#L849-L889)）：`refreshCurves(force: isolatedSubs)`，单图随后立即 `startPrefetch()`；联动多图 tile 不在这里发起全量，等前台预热波次提交后再 `kickPrefetchAfterWarmup()`，保证「先近似上屏、再全量覆盖」。

### 2.2 前台首屏：`refreshCurves` → `recomputeMainCurves` + 3 × `recomputeSub`

入口 [`refreshCurves`](file:///Volumes/home/repositories/Kline2/Kline/Chart/KlineChartView.swift#L1281-L1287)。各重算函数先过三道闸门：

- `menuIsOpen`：指标/设置面板打开期间不算，只标记 `pendingMainRefresh / pendingSubCharts`，关闭后 `force` 重算；
- `drag.isDragging && !force`：拖拽中不算，标记 `needsRefreshAfterDrag`；
- `mainFullscreen`：主图放大（裸 K）清空主图曲线并返回。

然后按优先级判断：

1. **缓存恢复短路**：`bgCoverageEnd >= endIndex` 且配置指纹/长度对齐 → 直接从 Entry 恢复曲线（退出放大、切回周期等场景零计算）。
2. **复用短路**：`bgCovered && !force && 非空 && 长度对齐` → 直接返回；`!bgCovered && !force && 非空 && 长度对齐` → 也不在前台同步补算（显示全部时同步算会卡主线程），保持已覆盖曲线，未覆盖处 NaN 自然显示裸 K，等后台补齐。
3. **`force` 或首次进入**：真正计算。

计算范围选择（[`recomputeMainCurves`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L691-L789)、[`recomputeSub`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L1026-L1148)）：

- 后台已覆盖（`bgCovered`）→ 用 `[0 ..< bgCoverageEnd]`；
- 否则用 [`mergedCalcRange`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L630-L659)：需要区间 = `[可见窗口起点 - 50（预热）, 可见窗口终点]`，与已覆盖区间合并（只扩不缩），跨度上限 `maxCoverageSpan = 2000`；
- 公式引用缠论通道（`CHANBI`/`CHANSEG` 系列）时强制全量 `[0 ..< count]`：笔/段/中枢是整段历史结构算法，切片会算出不同结构（[`referencesChanChannel`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L231-L235)）。

**主图：行级缓存 + 两条引擎路径**（[`MainIndicatorCache`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L589-L613)）

- `mainCache.units[id]` 是 `UnitSet { formulaKey, units: [TDXOutputLineUnit], rows: [Row] }`；
- `formulaKey = "\(formula)|\(calcStart)|\(calcEnd)"`；`unit.text` 是 Python 拆分出来的「该行依赖闭包 + 该行语句」公式文本，也是 `row.key`；
- [`collectMainPendingUnits`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L836-L858)：
  - `formulaKey` 变了（首开 / 改指标 / 区间变化）→ 清空 `units/rows`，整条公式进 **formula 级波次** [`evaluateMainFormulasViaEngine`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L862-L900)；
  - `formulaKey` 没变但某行 `row.key != unit.text` → 只把过期行按 unit 文本进 **unit 级波次** [`evaluateMainPendingViaEngine`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L914-L968)（例如只改了一根均线的参数）。
- 结果回填后 `padToFull` 把裁剪区间结果前后补 NaN 到全量长度（[`padToFull`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L669-L689)），保证绘制下标始终与 `sortedData` 对齐。

**副图**

- `VOL` / `AMO`：不走 Python，本地取 `volumes / turnovers` 切片画柱 + 固定周期均线 `MA5 / MA10`（[`volMAFixedPeriods`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L276-L277)）；
- 自定义指标：自定义公式走 [`evaluateSubViaEngine`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L1184-L1241)；
- 系统指标：`SystemIndicatorStore.formula(for:kind:values:period:)` 取模板文本，同样走 `evaluateSubViaEngine`；
- 副图**没有行级缓存**，只有槽位级曲线缓存（`Entry.subCurves[0..2]`）。

### 2.3 同一帧合并：`PyTDXWave`

[`PyTDXWave`](file:///Volumes/home/repositories/Kline2/Kline/Python/PyTDXFormulaBridge.swift#L310-L415) 把同一 runloop tick 内的主图/副图请求攒起来，下一 tick 按 `barsKey = "wave|\(calcData.count)|\(calcStart)|\(calcEnd)"` 分组，同组文本（unit 文本 + 公式文本）合并成**一次** Python `text_eval` 调用，bars 只零拷贝传一份。要点：

- 同组内 unit 请求在前、formula 请求在后，结果按下标回填，防止分组重排错位；
- 代数保护：主图 `engineMainGen`、副图按 `SubChartModel` 的 `engineSubGens[ObjectIdentifier]`，配置/区间在求值途中变化则丢弃旧结果；
- 拖拽中不提交曲线（松手后 `recompute` 从缓存/结果组装）；
- 主图同波次多个单元回填只触发一次 `scheduleMainCommit` → `commitMainCurves` → 写回 Entry。

### 2.4 后台全量预取：`startPrefetch`

[`startPrefetch`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L1248-L1311) 的目标是「用精确全量结果覆盖前台近似值」，每个 `(标的, 周期, 配置)` 只跑一次：

1. 守卫：坐标为空 / 主图放大 / 已有 `prefetchToken` → 返回；`prefetchDoneFingerprint` 与配置指纹一致且已覆盖到数据末尾 → 返回；Entry 已 `prefetchDone`、覆盖到末尾、配置一致 → 返回；否则给 Entry 标 `isPrefetching = true`。
2. [`makeFullRequest`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L1543-L1568) 构造全量请求：`calcStart=0, calcEnd=count-1`，主图公式 + 3 副图公式（VOL/AMO 不送公式，只带固定均线周期）。
3. `Task.detached` 里 [`evaluatePrefetchViaPython`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L1336-L1371)：把主图非空公式 + 副图 `customFormula ?? formula` 拼成一个 `texts`，**一次** `PyTDXFormulaBridge.evaluateText(formulas:data:timeout:)` 调用；任一公式失败则整批返回 `nil`（保持前台近似曲线不被清空）。
4. 主线程校验 `prefetchToken` 与配置指纹未变 → [`commitPrefetch`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L1376-L1471) 重新组装 `IndicatorLine`、`padToFull`、更新副图模型、写回 Entry（`bgCoverageEnd = count-1`）；随后 `finishPrefetch` 标 `prefetchDone = true` 并回调 `onPeriodPrefetched(period)`。
5. `KlineDetailView.prefetchOtherPeriods`（[`KlineDetailView.swift`](file:///Volumes/home/repositories/Kline2/Kline/Chart/KlineDetailView.swift#L2395-L2412)）收到回调后，对其它已加载数据的周期调 [`prefetchOtherPeriod`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L1512-L1540)：后台 `evaluatePrefetch` + [`commitToCache`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L1572-L1634) 直接写 Entry（不碰可见视图），用户切周期时 init 就能直接恢复、无需等待。

### 2.5 启动全市场预热与磁盘缓存

[`FullMarketIndicatorWarmup`](file:///Volumes/home/repositories/Kline2/Kline/Chart/FullMarketIndicatorWarmup.swift#L39-L431) 是磁盘缓存的批量生产者：

1. `CombineLatest(DatabaseManager.isLoaded, PythonEngineHost.isLoaded)` 首次同时为真 → 延迟 1.5s 启动 `performCacheUpdate(reason: "startup")`。
2. 标的集合 = `MarketRowCache.prewarmMetas(for: .all, allMeta:)`（[`MarketRowCache.swift`](file:///Volumes/home/repositories/Kline2/Kline/Market/MarketRowCache.swift#L253-L273) 过滤市场类型）；周期 = 4 个 `KlinePeriod.allCases`。
3. `prepareDiskCache()` → `ensurePrepared`：校验 `manifest.schemaVersion == 3`、dataset 指纹、pack 文件完整性（旧 schema 2 只做字节搬运迁移，不重算）。
4. 对每个周期 [`periodUpdatePlan`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorDiskCache.swift#L806-L829)：
   - 无缓存 / 缺条目 / part 指纹缺失 → `.full`；
   - 所有条目的 `configFingerprint` 都等于当前 `fullFingerprint` → `.clean`（整周期跳过）；
   - 否则对比 `partFingerprints` 的 4 段（main + 3 subs）→ `.partial(changedParts)`。
5. `beginDiskRewrite(dirtyPeriods)` 新建周期 pack；逐 `meta × period` 串行：
   - 取数 `fetchBarsAsync`（DB 是 DESC，先转升序）；
   - `.partial` 且旧条目可安全复用（`old.prefetchDone` 且未变更 part 曲线长度与当前数据根数对齐，[`oldEntryReusable`](file:///Volumes/home/repositories/Kline2/Kline/Chart/FullMarketIndicatorWarmup.swift#L499-L511)）→ `makePartialEvalRequest` 只求值变化 part + `assemblePartialCurves` + `mergePartialEntry` 复用旧曲线；
   - 否则全量：`makeFullRequest` + `evaluateAsync`（`evaluatePrefetch`）+ `commitToCache`；
   - `appendRewriteEntry` 直接把编码后的 Entry 写入新 pack 文件并记录该条的偏移/长度（不把全市场曲线常驻内存；全局 `index` 索引在 `finishRewrite` 切换 manifest 时才更新），每 10 个任务检查内存，超过 `memoryAbortMB = 2600MB` 中止。
6. 结束时再次核对 `dataVersion / datasetFP / configParts` 未变且无失败 → `finishDiskRewrite` 原子切换 manifest、删除旧 pack、`discardMemoryEntries(forPeriods:)` 丢弃内存中的旧周期条目。

### 2.6 配置变化与草稿模式

- 非试算态：`IndicatorDraftSession.startObservingConfigIfNeeded` 订阅 `ChartConfigStore / CustomIndicatorStore / SystemIndicatorStore` 变化，防抖 1.5s → `hasPendingCacheUpdate()` → `performBackgroundCacheUpdate()`（按周期/part 智能重算，逻辑同上）。
- 试算态：`IndicatorDraftSession.begin` 置 `IndicatorDraftGate.suppressPersistence = true`、`SystemIndicatorStore.beginDraft()`、`ChartCacheStore.beginDraftCopy(metaId:periods:)`（深拷贝 `mainCache`）；期间图表只写副本 Entry。提交 → `performDraftCommitUpdate()` → 成功后持久化配置并丢弃副本；取消 → 恢复快照并 `bumpIndicatorConfigRevision()` 触发图表 `reloadCurvesFromCacheOnConfigRestore()`。

### 2.7 图 1：一次刷新的主链路

从 `刷新触发` 节点看起：先判缓存是否已覆盖且配置一致，命中直接复用；未命中才走「前台近似 → 一次 Python 波次 → 后台全量覆盖」。

```mermaid
flowchart LR
    classDef trigger fill:#eef4ff,stroke:#4a6fa5,stroke-width:1.5px
    classDef calc fill:#e3f2fd,stroke:#1565c0,stroke-width:1.5px
    classDef cache fill:#e8f5e9,stroke:#2e7d32,stroke-width:1.5px
    classDef bg fill:#ede7f6,stroke:#4527a0,stroke-width:1.5px

    A["刷新触发<br/>onAppear · 滑到未覆盖区 · 改指标"]:::trigger --> B{"Entry 已覆盖<br/>且配置指纹一致？"}:::trigger
    B -- "是" --> C["复用已存曲线<br/>本次零计算"]:::cache
    B -- "否" --> D["前台近似<br/>可见窗口 + 预热 50 根"]:::calc
    D --> E["PyTDXWave 同帧合并<br/>一次 text_eval 调用"]:::calc
    E --> F["后台全量预取 0..N-1 覆盖近似值<br/>写回 Entry · 链式预热其它周期"]:::bg
```

**图里没画出来的部分**：
- 主图内部还分「formula 级波次」和「unit 级波次」两条路（见 §2.2）；图里合并成了一个节点。
- 拖拽中、指标面板打开期间的重算会被挂起；`force`（首开/改配置）不走复用短路。
- 启动时的全市场预热（§2.5）与磁盘 pack/manifest 的原子重写不在本图，它写的是 §1.2 的第 ③ 层，正常启动后前台大多直接命中第 ①/②/③ 层缓存。

---

## 3. 计算原理：Python 引擎如何解析、拆分、求值

Swift 侧从 2026-10-16 起只保留输出模型与样式组装；**解析、拆分、求值全部在 [`tdx_eval.py`](file:///Volumes/home/repositories/Kline2/Kline/PyScripts/tdx_eval.py)**，Swift 经 [`PyTDXFormulaBridge`](file:///Volumes/home/repositories/Kline2/Kline/Python/PyTDXFormulaBridge.swift#L21-L304) 走文本通道调用（`__text__` + `texts` + `mode` + `__bin__` 二进制回传）。宿主引擎执行队列默认是串行队列 [`PythonEngineHost.workQueue`](file:///Volumes/home/repositories/Kline2/Kline/Debug/PythonEngineHost.swift#L144-L151)，所以「一次调用带多少公式」直接决定排队与固定开销。

### 3.1 协议与全部调用入口

| 场景 | Swift 入口 | 最终 Python 形态 | 送入的 texts |
|---|---|---|---|
| 主图首开 / 改指标 / 区间变化 | `recomputeMainCurves` → `evaluateMainFormulasViaEngine` | `PyTDXWave.submitFormula` → `evaluateWaveRaw` → `_run_text(mode="eval")` | 每条主图公式**整式文本** |
| 主图仅部分行过期 | `recomputeMainCurves` → `evaluateMainPendingViaEngine` | `PyTDXWave.submit` → `evaluateWaveRaw` | 过期行的 **unit 文本** |
| 副图（系统/自定义） | `recomputeSub` → `evaluateSubViaEngine` | `PyTDXWave.submit` → `evaluateWaveRaw` | 副图**整式文本** |
| 后台全量预取 / 其它周期 / 全市场预热 | `evaluatePrefetchViaPython` | `PyTDXFormulaBridge.evaluateText` → `runTextOp` → `_run_text(mode="eval")` | 主图各公式 + 3 副图公式（整式） |
| 复盘 / 训练 as-of | `evaluateAsOf`（[`LinkedReplaySupport.swift`](file:///Volumes/home/repositories/Kline2/Kline/Chart/LinkedReplaySupport.swift#L234-L286)） | `evaluateFormulasWithUnits` | 主图各公式 + 副图公式（整式） |
| 公式编辑器预览 / 选股 / 回测 | `evaluateText` | 同上 | 单条公式 |

注意：`splitUnits` / `evaluateUnitTexts` 仍有定义，但生产主链路的 unit 文本不是单独调 `splitUnits` 得到的，而是 formula 级 `_run_text` 返回的 `units` 里携带的 `text`（`decodeUnitEvals` 回填 `MainIndicatorCache.UnitSet.units`）。

### 3.2 解析：`_tokenize` → `_Parser` → AST

- [`_tokenize`](file:///Volumes/home/repositories/Kline2/Kline/PyScripts/tdx_eval.py#L1071-L1161) 把公式切成 `num/id/plus/minus/...` token（忽略 `{...}` 注释；支持 `:=` 赋值与 `:` 输出、单 `=` 作相等比较）；
- [`_Parser`](file:///Volumes/home/repositories/Kline2/Kline/PyScripts/tdx_eval.py#L1169-L1343) 生成 dict AST：`{"t":"num","v":…}` / `{"t":"var","n":…}` / `{"t":"un","op":…}` / `{"t":"bin","op":…}` / `{"t":"call","fn":…,"args":[…]}`；语句是 `{"n":名字,"o":是否输出,"e":AST,"opts":[样式]}`；无名字调用如 `STICKLINE(...);` 是匿名绘制语句 `o=True, anon=True`；
- **AST 与拆分结果有跨调用缓存** [`_ast_cache`](file:///Volumes/home/repositories/Kline2/Kline/PyScripts/tdx_eval.py#L1437-L1463)，挂在 Python 真 `__main__._ktdx_ast_cache` 上，key 分别是原始公式文本与 `"\x01split\x01" + 文本`。它只省「解析/拆分」的 CPU，不省「求值」的 CPU。

### 3.3 拆分：`_split_units`（重复计算的根源）

[`_split_units`](file:///Volumes/home/repositories/Kline2/Kline/PyScripts/tdx_eval.py#L1401-L1432) 对每个输出语句（`o == True`）做一次依赖闭包：

```text
对每个输出语句 st：
  needed ← st.e 里引用到的变量名
  队列 BFS：对 needed 里能在 stmt_map 找到的赋值/输出语句，把它的依赖继续加入 needed
  sub ← 按原语句顺序取出所有名字 ∈ needed 的语句，再追加 st
  unit = { name: st.n, stmts: sub, text: 这些语句重新拼接成的公式文本 }
```

KDJ 的实际拆分结果（Python 实测输出）：

| unit | `stmts`（按执行顺序） | 执行语句数 |
|---|---|---|
| `K` | `N, M1, RSV, K` | 4 |
| `D` | `N, M1, M2, RSV, K, D` | 6 |
| `J` | `N, M1, M2, RSV, K, D, J` | 7 |

其中 `J` 的 `unit.text` 就是：

```text
N:=9;M1:=3;M2:=3;RSV:=(((CLOSE - LLV(LOW,N)) / (HHV(HIGH,N) - LLV(LOW,N))) * 100);
K:SMA(RSV,M1,1);D:SMA(K,M2,1);J:((3 * K) - (2 * D));
```

`unit.text` 是**自包含**的：只靠文本就能独立解析求值，因此天生适合当缓存 key（参数改一个字 key 就变）。代价是：它把整条依赖链复制进了每个输出行；而求值时又是按 unit 独立执行的。

### 3.4 求值：`_run_text` → 逐 unit → 独立 `vars_map`

[`_run_text`](file:///Volumes/home/repositories/Kline2/Kline/PyScripts/tdx_eval.py#L1577-L1618) 的实际流程：

1. `_make_builtins(bars)`（[`tdx_eval.py`](file:///Volumes/home/repositories/Kline2/Kline/PyScripts/tdx_eval.py#L940-L951)）构造一次 `C/CLOSE/H/L/O/V/AMOUNT` 的 `float` 列表，**本次调用内所有 texts 共享**（省掉每个 unit 重复 float 化整段序列）；
2. 遍历 `texts`：
   - `_split_cached(text)` 按文本取（或算）拆分单元；
   - 对每个 unit 调 [`_eval_unit_text(u["stmts"], builtins, …)`](file:///Volumes/home/repositories/Kline2/Kline/PyScripts/tdx_eval.py#L1529-L1574)：
     - **新建空 `vars_map = {}`**；
     - 顺序执行 `unit["stmts"]`：每条 `_eval_expr` 递归求值（变量查 `vars_map` → 否则查 `builtins`；函数走 [`_eval_call`](file:///Volumes/home/repositories/Kline2/Kline/PyScripts/tdx_eval.py#L665-L767) 分发到 `_ma/_ema/_sma/_rolling/_sar/...`），结果写入 `vars_map[name]`；
     - 遇到输出语句（`o=True`）就按 `opts`/SAR 方向/`STICKLINE`/anon 组装一条行描述；`__bin__` 打开时值序列写入 `bin_out`，行里只留键 `"b"`（`"v2"` 对应 `"b2"`）；
     - 单元级 `try/except`：单行求值失败只记录该 unit 的 `error`，不影响同公式其它 unit（错误隔离）；
   - `_annotate_chan` 针对引用缠论通道/DRAWNULL 的 unit 行打 `brk`/`ck`/`k` 标记。

Swift 侧拿到的结果结构：`results[i].units[j] = {name, text, ok, lines}`。主图/副图/整式调用都只取各 unit 的**目标行**（`lines.last`，因为 `lines` 里可能还包含依赖闭包中碰巧是输出语句的中间行）。

一个容易忽略的细节：因为 `unit.stmts` 中依赖的输出语句（如 KDJ 里 `D` 的依赖 `K:`、`J` 的依赖 `K:`/`D:`）在 `unit.text` 里仍保留 `:`，所以 `_eval_unit_text` 产出的 `lines` 里 K、D 这些中间输出行也被完整算出来并做序列化，只是最后被 `.last` 丢掉了——**它们也是重复工作量的一部分**。

### 3.5 哪些复用了、哪些没复用

| 已有复用（别误以为完全没有） | 没有复用（重复的来源） |
|---|---|
| AST / split 文本缓存（`_ktdx_ast_cache`，跨调用持久） | 同一公式不同 unit 之间的 `vars_map`（每个 unit 从空开始） |
| `builtins` 每调用构造一次，所有 texts 共享 | 同一次调用内不同公式之间的中间表达式/函数结果（如都算 `MA(CLOSE,20)` 各算各的） |
| bars 通过 bin 通道零拷贝只传一份 | 跨调用的数值序列结果（除缠论通道外） |
| `PyTDXWave` 同帧同 `barsKey` 合并成一次调用 | 跨配置/跨会话的原始行结果（磁盘只存渲染后的 `IndicatorLine` 曲线） |
| 缠论通道缓存 `_chan_cache`：按 bars 指纹挂在 `__main__`，一次 `_ensure_chan` 后 10 条通道供所有引用通道的 unit 共享（[`tdx_eval.py`](file:///Volumes/home/repositories/Kline2/Kline/PyScripts/tdx_eval.py#L440-L462)、[#L647-L662](file:///Volumes/home/repositories/Kline2/Kline/PyScripts/tdx_eval.py#L647-L662)） | 主图与副图跨指标共享（主图行缓存只缓存主图，且只跟同一 `formula|calcStart|calcEnd` 比较） |
| 结果层缓存：视图内存 / Entry LRU / 磁盘 part 增量 / 预热 `clean` 跳过 | 前台近似（可见+50）与后台全量（0..N-1）重叠区间会算两遍（设计取舍） |

### 3.6 为什么当初要拆成「每行一个闭包 unit」

这不是疏忽，而是为了三个能力：

1. **主图行级增量**：只改 `MA5` 的参数时，`M1:MA(C,5)` 的 `unit.text` 变化，其余 `M2/M3/M4` 行 key 不变 → 只重算 1 行；新增 `MA120` 也只算新行；只改某一行参数不用整条公式重来。
2. **错误隔离**：某一行公式写错（未知变量/函数），只影响该行，其它行照常显示。
3. **缓存 key 自包含**：`unit.text` 同时包含该行参数与依赖闭包的参数，所以「参数变了 key 必变」不需要额外版本字段。

代价就是：**当所有行都过期时（首次打开、切换区间导致 `formulaKey` 变、后台全量预取、全市场预热），行级缓存一行也救不了，而逐 unit 求值会把共享闭包重复执行很多遍**。

### 3.7 图 2：KDJ 拆分与逐 unit 求值的重复

从 `KDJ 公式` 节点往下看：三条箭头是三个输出行各自的 unit，每个 unit 都背着自己的依赖闭包，最后汇到同一次求值循环里分别从头执行。

```mermaid
flowchart LR
    classDef formula fill:#eef4ff,stroke:#4a6fa5,stroke-width:1.5px
    classDef unit fill:#fff3e0,stroke:#ef6c00,stroke-width:1.5px
    classDef result fill:#ede7f6,stroke:#4527a0,stroke-width:1.5px

    F["KDJ 公式<br/>7 条语句 · 3 个输出行"]:::formula --> U1["unit K<br/>N M1 RSV + K"]:::unit
    F --> U2["unit D<br/>N M1 M2 RSV K + D"]:::unit
    F --> U3["unit J<br/>N M1 M2 RSV K D + J"]:::unit
    U1 --> R["每个 unit 新建 vars_map 从头执行<br/>RSV ×3 · K ×3 · D ×2<br/>7 条语句共执行 17 条"]:::result
    U2 --> R
    U3 --> R
```

**图里没画出来的部分**：
- 每个 unit 求值时 `vars_map` 重新清空（`_eval_unit_text` 内部 `vars_map = {}`），这是重复的直接原因；`builtins`（OHLCV 数组）是共享的，不算重复。
- KDJ 本身没有 `NOTEXT_*` 横线输出；对比 CDJ 还额外有 4 条 `NOTEXT_*:15,DOTLINE` 横线输出，实测 11 条语句按 unit 执行 22 条。
- `_split_units` 的闭包是按「语句名」传递的，同一语句在多个 unit 里出现多次（如 `K:`、`D:` 既被自己输出、又是 `J` 的依赖）。

---

## 4. 重复计算到底有多少：实测与拆解

### 4.1 重复的三种类型

| 类型 | 触发条件 | 典型例子 | 影响面 |
|---|---|---|---|
| **A. 同公式跨输出行** | 永远（只要公式有 ≥2 个输出行且共享依赖） | KDJ `RSV×3 / K×3 / D×2`；BOLL `MA(CLOSE,20)×3 / STD(CLOSE,20)×2`；CMK `HV×5 / LV×5 / HLC×4`；CDJ `RSV/VALUE/K×3`；MASS `E1/E2/DIFF×2` | 结构性必发，与指标组合无关，是当前最大头 |
| **A2. 同一表达式内重复函数调用** | 同一个函数调用在同一行表达式里出现多次 | COL `LLV(VOL,N)` 在一行里出现 2 次；CDJ `LLV(LOW,3)` 出现 2 次；BIAS 每行 `MA(CLOSE,N)` 出现 2 次；WR 每行 `HHV(HIGH,N)` 出现 2 次；BOLL `UB/LB` 各调一次 `STD(CLOSE,20)` | 与 A 不同，**单遍共享 `vars_map` 也消不掉**（两条语句都直接调用同一函数），需要方案 B 的调用级 memo |
| **B. 跨指标公式** | 所选指标恰好含相同规范子表达式 | `MA(CLOSE,20)`：MA / BOLL / XS2；`EMA(CLOSE,12)`：GMMA / MACD / TRIX；`LLV(LOW,9)`、`HHV(HIGH,9)`：KDJ / SDJ；`HHV(HIGH,10)`、`LLV(LOW,10)`：CMK / WR；`MA(CLOSE,6/12)`：BIAS / BIAS36 | 取决于组合；主图多选或选到相似指标时明显 |
| **C. 跨阶段/跨时间** | 冷缓存重建、前台近似+后台全量 | 可见段先算 `可见+50` 再算 `0..N-1`；数据更新（主库/增量库 mtime 变化）或 App `CFBundleVersion` 变化导致 dataset 指纹失效 → 全市场重算 | 已有缓存设计大幅缓解；配置变更只重算 changed part |

**关于你猜的「主图和副图都在计算 `ma(c, 5)`」**：
- 在**当前内置公式默认组合**里严格来说没有 `MA(C,5)` 的主/副重复——主图 `MA.tdx` 有 `M1:MA(C,5)`，但默认副图 `CDJ/COL/MACD` 都不含 `MA(C,5)`。
- 但机制上随时会发生：例如主图多选 `MA + BOLL` 时都算 `MA(CLOSE,20)`；主图 `EMA + GMMA` 时 `EMA(C,5/10/60)` 重复；副图同时选 `KDJ + SDJ` 时 `LLV(LOW,9)/HHV(HIGH,9)` 重复；自定义公式写了 `MA(C,5)` 更不用说。
- 所以你的优化直觉完全正确，只是**当前代码里最大、最稳的收益不在跨指标，而在同一公式内部**（类型 A）。

### 4.2 内置指标拆分开销统计（Python 实测）

说明：`输出行` = 拆分出的 unit 数（含 `NOTEXT_*` 横线）；`原语句` = 公式内去重后的语句条数；`按unit执行` = 当前实现每个 unit 各跑一遍 `stmts` 的总条数。

| 指标 | 输出行 | 原语句 | 按 unit 执行 | 重复变量（执行次数） |
|---|---:|---:|---:|---|
| MA | 4 | 4 | 4 | — |
| EMA | 4 | 4 | 4 | — |
| GMMA | 12 | 12 | 12 | — |
| BOLL | 3 | 4 | 8 | `M`×3、`MID`×3；`STD(CLOSE,20)` 调用×2（UB/LB 各 1） |
| MACD | 3 | 6 | 14 | `F`×3、`A`×2 |
| CDJ | 7 | 11 | 22 | `RSV/VALUE/K`×3、`D`×2 |
| KDJ | 3 | 7 | 17 | `RSV/K`×3、`D`×2 |
| RSI | 3 | 7 | 9 | `LC`×3 |
| BIAS | 3 | 6 | 6 | 语句无跨行重复；同一表达式内 `MA(CLOSE,N)` 调用×2（共 6 次而非 3 次） |
| BIAS36 | 3 | 4 | 5 | `A`×2 |
| CMK | 6 | 10 | 26 | `HV/LV`×5、`HLC`×4 |
| TRIX | 2 | 5 | 8 | `MTR/T`×2 |
| MASS | 2 | 5 | 9 | `E1/E2/DIFF`×2 |
| SDJ | 2 | 7 | 13 | `LOWV/HIGHV/RSV/K`×2 |
| XS | 4 | 8 | 12 | `VAR2/VAR3/VAR4`×2 |
| XS2 | 4 | 9 | 14 | `AA/CC/DD`×2 |
| WR | 2 | 4 | 4 | 语句无跨行重复；每行 `HHV(HIGH,N)` 调用×2（N=10 两次、N1=6 两次） |
| CCI | 1 | 3 | 3 | — |

可以直观看到：只有「每行都用不同参数、无共享依赖」的指标（MA/EMA/GMMA）没有类型 A 重复；WR/BIAS 虽然没有跨行重复，但存在类型 A2 的表达式内重复函数调用；而 CMK、CDJ、KDJ、MACD、MASS、SDJ、TRIX 这类带公共中间变量的公式，重复比例在 **1.4~2.6 倍**。

### 4.3 统一 Benchmark（本机实测）

方法：本机 macOS CPython 3.13，800 根随机游走合成 K 线（seed=7），直接加载 `Kline/Indicators/*.tdx` 的 `FORMULA` 段，走生产同款 `_run_text` 求值 + `__bin__` 输出组装；对照组是「同一公式内所有语句共享一个 `vars_map` 顺序执行一次」的原型（只改求值方式，不改函数实现）。函数调用次数通过包裹 `_eval_call` 统计（只统计 MA/EMA/SMA/REF/HHV/LLV/STD 等函数调用，不含运算符循环）。

| 组合 | 当前调用次数 | 单遍调用次数 | 调用量降幅 | 当前耗时 | 单遍耗时 | 加速 | 输出一致 |
|---|---:|---:|---:|---:|---:|---:|---|
| 默认：主 MA+CMK，副 CDJ+COL+MACD | 80 | 31 | −61.3% | 39.0 ms | 16.6 ms | **2.35×** | 逐位一致 |
| 典型：主 MA+BOLL，副 KDJ+RSI+MACD | 46 | 28 | −39.1% | 21.5 ms | 14.4 ms | **1.49×** | 逐位一致 |
| 全主图+热门副图：MA+CMK+BOLL+EMA+GMMA + BIAS+KDJ+MACD | 87 | 49 | −43.7% | 41.1 ms | 23.0 ms | **1.79×** | 逐位一致 |

> 局限说明：耗时是本机 CPython 合成数据，不代表 A8 真机绝对毫秒数；但「函数调用次数」是结构性事实，与平台无关，真机上耗时占比通常只会更偏向 Python 循环侧。输出一致性在 4 组组合（含 CDJ+KDJ+SDJ 高重复组）上对全部输出行做了容差 1e-9 与 NaN 位点比对，均为一致。

---

## 5. 优化方案：怎么避免重复计算

按「收益 / 风险 / 改动面」排序，建议 **A 先落地，B 视需要叠加，C 暂缓**。

### 5.1 方案 A（P0）：同一公式内单遍求值，共享 `vars_map`

**核心思想**：保留现有「拆 unit + `unit.text` 做行缓存 key + 单元错误隔离」的一切外部契约，只把「求值」从

```text
for unit in split(formula):
    vars_map = {}
    for st in unit.stmts: 求值并写 vars_map
```

改成

```text
vars_map = {}
for st in formula.stmts:           # 原公式全部语句，顺序执行一次
    val = eval(st.e, vars_map)
    vars_map[st.n] = val
    if st.o: 记录该输出行的结果
```

BFS 依赖闭包只在真正需要「单行增量重算」时使用；整式求值路径直接一遍搞定。

**改造点清单**：

1. **Python 求值器（`tdx_eval.py`）**
   - 为整式请求增加「单遍模式」（例如 text op 加 `mode: "eval_once"`，或让 `eval` 在整式文本上走单遍、保留 unit 路径供逐行重算）：`_split_cached(text)` 仍取 `units`（拿 `name/text` 元数据，成本极低且命中缓存），但只执行一次整条公式的 `stmts`，把输出语句结果按输出行顺序组回 `units[i].lines = [目标行]`；
   - 把 `_eval_unit_text` 里「输出行字典组装」（opts、SAR `d`、STICKLINE `b/b2/w/k`、anon、bin 键、`_finite_to_null`）抽成公共 helper，单遍路径与 unit 路径共用，保证输出结构与数值逐字节一致；
   - **陷阱**：`_annotate_chan(lines, unit_stmts, builtins)` 的 `brk`/`ck`/`k` 语义是按「该行所属 unit 的语句集」判断的（例如仅引用 CHAN 的行才断线、标 `ck`）。单遍路径必须按每个输出行自己的依赖闭包（或该行 unit 的 `stmts`）调用标注，不能拿整条公式的 `stmts` 一把标，否则 `brk`/`ck` 会扩散到普通行；
   - **错误隔离**：单遍任一语句抛异常时，回退到现有逐 unit 路径（返回相同的 unit 级 `error` 文案与占位），保证「一行写错不拖垮同行」的语义与错误消息完全不变；正常路径无感知，只有报错时多花一次。
   - 数值安全：现有函数实现（`_ma/_ema/_sma/_dma/_rolling/_sar/_cross/_barslast` 等）都返回新列表、不原地修改入参；共享的中间 list 只被读取，因此结果与逐 unit 完全相同（已实测逐位一致）。唯一副作用是 `SAR` 方向数组（放在 `sar_box`）和 `STICKLINE` 的绘制指令，这两个在单遍里按输出语句逐行处理即可。

2. **Swift 调用点**
   - [`evaluateSubViaEngine`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L1184-L1241)：副图整式 → 单遍（副图本来就没有行缓存）；
   - [`evaluatePrefetchViaPython`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L1336-L1371)：后台全量、其它周期、全市场预热（最热路径）→ 单遍；
   - [`evaluateMainFormulasViaEngine`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L862-L900)：主图首开/改指标/区间变化的 formula 级波次 → 单遍；完成后仍按返回的 `units`（含原 `text`）回填 `MainIndicatorCache.UnitSet`，这样后续只改单行参数时仍能走 unit 级增量；
   - [`evaluateMainPendingViaEngine`](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorPipeline.swift#L914-L968)：只提交少量过期行 → 保留 unit 路径；可选优化：当过期的行数占该公式一半以上时改走整式单遍并回填全部行（收益更大，逻辑也简单，但需把「回填整条公式 rows」与现有回填校验对齐）；
   - [`evaluateAsOf`](file:///Volumes/home/repositories/Kline2/Kline/Chart/LinkedReplaySupport.swift#L234-L286)：`evaluateFormulasWithUnits` 可接单遍后按 `units` 顺序返回，主图 as-of 依赖「每 unit 成功才占位」的规则不变。
   - `_split_cached` 与 `MainIndicatorCache` 结构、Entry/磁盘缓存格式、配置指纹都**不需要改**。

3. **验证**
   - 跑 `KlineTests/PyTDXEvalTests.swift` 的 golden fixture（逐位比对、无容差）；新增覆盖 BOLL/KDJ/CMK/CDJ/MASS/TRIX 等多输出共享依赖公式的 golden 用例；
   - 用 `FullMarketIndicatorWarmup` 落盘的 `full_warmup_metrics.log` 对比每任务 `计算 ms` 与总时长；
   - 可选：临时在 Python `_eval_call` 加计数器（调试开关）输出每批调用次数，确认降幅符合预期。

**预期收益**：上述 3 个组合实测 1.5~2.4 倍；全市场预热是「数千标的 × 4 周期」，收益线性放大。风险集中在 Python 求值器一个文件，Swift 侧只是调用模式切换。

### 5.2 方案 B（P1）：同一次调用内跨公式公共子表达式记忆化（CSE）

**核心思想**：解决类型 B（你最初猜的那类跨指标重复）。一次 `_run_text` 调用里所有 texts 共享同一段 bars 与同一个 `builtins`，因此可以在本次调用内建一个 `memo`：

```text
memo: dict[canonical_key, list[float]]

canonical_key = 规范化后的子表达式文本
  例如：C 与 CLOSE 统一；局部变量内联/常量折叠
        BOLL: M:=20; MID:MA(CLOSE,M)   →  "MA(CLOSE,20)"
        MACD: F:=EMA(CLOSE,12)-EMA(CLOSE,26) → "EMA(CLOSE,12)"、"EMA(CLOSE,26)"
求值 _eval_expr 的 call 节点时：
  key = canonical(expr)
  if key in memo → 直接返回 memo[key]（只读）
  else 求值并写入 memo（仅纯函数）
```

**要点**：

- **作用域仅限单次调用**：不跨调用常驻，避免不同 `(标的, 周期, 区间)` 的 bars 指纹把内存撑爆；同一次调用天然是同一份数据，语义安全。
- **规范化不能按原文本**：不同公式里的局部变量 `A/N/M` 含义不同，必须把局部变量展开为定义表达式（且只对常量/纯变量链展开可控部分）后再做 key；别名 `C/CLOSE`、`H/HIGH` 等要归一。
- **只缓存纯函数**：`MA/EMA/SMA/DMA/MEMA/REF/HHV/LLV/ABS/MAX/MIN/SUM/AVEDEV/STD/COUNT/IF/CROSS/BARSLAST/AND/OR/NOT` 都是输入→新列表的纯函数，可缓存；`SAR` 带方向副作用、`STICKLINE` 返回绘制指令，保守跳过（或连方向数组一起缓存）。
- **容量控制**：每次调用最多缓存 N 条（如 64 条）；单条长度 = bars 根数 × 8B（800 根 ≈ 6.4KB），几十条不到 1MB。
- **共享前提**：主图与副图必须进入同一次 Python 调用。前台由 `PyTDXWave` 按 `barsKey` 分组（`count|calcStart|calcEnd` 相同才同组）；后台全量 `evaluateText` 本来就是一次调用带全部公式，天然满足。若某次主图/副图区间不同会被拆成两次调用，此时无法共享（可先不管，或后续在 `refreshCurves` 里统一范围）。
- **顺带可覆盖**：
  - 跨公式共享 `REF(CLOSE,1)`、`LLV(LOW,9)`、`HHV(HIGH,9)`、`MA(CLOSE,20)`、`EMA(CLOSE,12)` 等高频基础序列；
  - **类型 A2 的表达式内重复也一起消掉**：因为 memo 的 key 是「函数调用节点」而不是「语句」，同一行里第二次出现 `MA(CLOSE,N)` / `HHV(HIGH,N)` / `STD(CLOSE,20)` / `LLV(VOL,20)` 也能命中。实测单看一个指标：方案 A 对 BIAS 的 `MA` 调用仍是 6（行内两次消不掉）、WR 的 `HHV` 仍是 4；方案 B 可把 BIAS `MA` 降到 3、WR `HHV` 降到 2；BOLL 经方案 A 后 `MA` 3→1、但仍剩 `STD`×2（UB/LB 各一次），方案 B 再降到 1。默认组合方案 A 的 31→29 正是 COL 行内 `LLV(VOL,20)`×2 与 CDJ 行内 `LLV(LOW,3)`×2 被合并。

**收益**（在方案 A 的单遍结果之上，继续统计跨公式 + 行内调用级重复）：

| 组合 | 方案 A 后调用 | 再加方案 B | 额外降幅 |
|---|---:|---:|---:|
| 默认：MA+CMK / CDJ+COL+MACD | 31 | 29 | −6.5% |
| 典型：MA+BOLL / KDJ+RSI+MACD | 28 | 22 | −21.4% |
| 全主图+热门副图 | 49 | 43 | −12.2% |
| 高重复：副 CDJ+KDJ+SDJ | 16 | 12 | −25.0% |

结论：默认组合的额外收益主要来自 COL/CDJ 的行内 LLV（跨指标重叠少）；BOLL/BIAS/WR 这类公式靠 B 才能消掉行内与跨行调用重复；**只要指标选得丰富或选到相似指标，收益就明显**。单独做 B 不如 A，两者叠加最划算。

### 5.3 方案 C（暂缓）：缓存/架构层补充

- **原始行结果落盘缓存**：当前磁盘只存渲染后的 `IndicatorLine` 曲线；若想「切换主图指标 / 重启后仍复用某行原始序列」，需要按 `(数据集指纹, metaId, period, 规范行表达式)` 另存原始行。但现有磁盘缓存已约 1GB，增加原始行会显著膨胀，且在配置变化时 part 增量、内存行缓存、磁盘曲线缓存已经覆盖大部分复用；建议先用 A/B 并读 `full_warmup_metrics.log` 看冷启动/配置变化耗时占比，再决定是否值得做。
- **主图 `formulaKey` 含 `calcStart|calcEnd`**：区间一变所有主图行 key 失效。但不同切片起点的 EMA/SMA 递归值本来就不同（预热 50 根只是近似，后台全量从 0 算），不能跨切片直接复用行结果；当前行为是正确性需要，不建议为「复用」放宽。
- **前台近似 + 后台全量的重叠**：前景算 `可见+50`、后台再算 `0..N-1` 是「先快后准」的取舍，A 会同时降低两边成本，没必要为省这一遍而延迟首屏。
- **算法级优化（`_ma`/`_rolling` O(N·P) 改滑窗 O(N)、numpy 向量化）**：滑窗会改变浮点累加顺序，破坏 golden 逐位一致；numpy 在 A8 上 import 成本 ~2s 且数值路径不同。都不建议在 A/B 之前做——**复用同一份已有结果是零数值风险的提速，改写算法是有数值风险的提速**。

---

## 6. 一页速查

- **一次刷新的数据流**：`refreshCurves` → 主图行缓存判断 / 副图公式 → `PyTDXWave` 同帧按 `barsKey` 合并 → `tdx_eval._run_text`（逐 formula → 逐 unit → 共享 `builtins`、独立 `vars_map`）→ 回填 `mainCache`/组装 `IndicatorLine` + `padToFull` → `ChartCacheStore.Entry` → `IndicatorDiskCache`（由 `FullMarketIndicatorWarmup` 在启动/配置变化时批量写入）。
- **四种缓存层级**：视图内存 → Entry 内存 LRU(12 标的) → 磁盘 pack+manifest（part 指纹增量）→ 全市场预热（生产者）。
- **重复根因**：结果缓存很全，但中间表达式没有共享；「按输出行拆 unit」换来了行级缓存与错误隔离，代价是整式求值时依赖闭包被重复执行；再加上跨公式无 CSE。
- **优化路线**：
  1. **A（先做）**：同公式单遍共享 `vars_map`（保留 split/unit/错误隔离；出错回退逐 unit；注意 `_annotate_chan` 必须按行归属 unit 调用、SAR/STICKLINE 输出组装与现实现逐行对齐）。实测 1.5~2.4×。
  2. **B（叠加）**：同一次调用内规范子表达式 memo（按函数调用节点、只纯函数、只本次调用、容量封顶、局部变量内联后再做 key），同时覆盖跨指标重复与表达式内重复调用。在 A 之上再降 7%~25%，视组合而定。
  3. **C（暂缓）**：原始行落盘、跨切片行复用、算法改写/numpy——先有 A/B 的实测日志再议。

---

## 附录：本文实测复现口径

- **被测代码**：`Kline/PyScripts/tdx_eval.py`（当前版本）与 `Kline/Indicators/*.tdx` 的 `FORMULA` 段（KDJ、BOLL、CMK、CDJ、COL、MACD 等）。
- **数据**：800 根合成 K 线（随机游走，seed=7，OHLC 齐全，volume/turnover 随机），升序。
- **当前耗时**：`_run_text(mode="eval", __bin__=1)` 全路径（含 split、逐 unit 求值、输出行/bin 数组组装）。
- **单遍耗时**：同一 `builtins` 下每公式只顺序执行一次全部语句，输出行组装/`__bin_out__` 与当前同构；仅用于验证重复比例，未改动仓库代码。
- **调用次数**：包裹 `_eval_call` 计数（MA/EMA/SMA/REF/HHV/LLV/STD 等函数调用次数）。
- **一致性**：对 4 组组合的全部输出行值做 `abs(x-y) <= 1e-9·max(1,|x|)` + NaN 位点比对，均一致；golden 级别还需跑 `KlineTests/PyTDXEvalTests.swift`。
- **探针脚本**：临时写在 `/tmp`（`analyze_tdx_dup*.py`、`bench_full.py`），未写入仓库；如需固化可转成 `KlineTests` 的性能/重复度测试。
