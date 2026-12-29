# Kline 全市场指标截面数据（Cross-Section）构想

> 目标读者：围绕「全市场横截面数据」长期迭代的开发者与协作者们。
> 依据：2026-12-29 仓库代码 + 最近一次 CNB 缓存构建产物（3746 标的 × 4 周期 = 14984 条，原始 979.6 MiB / 上传 583.3 MiB）。
> 前提（已确认并接受，不是问题）：**周更、默认指标配置（主 MA+CMK / 副 CDJ+COL+MACD）、周线为最小粒度**。

---

## 0. 一句话

CNB 周更缓存已经把「全市场 × 4 周期 × 默认配置」的指标曲线离线算好、躺在设备本地（约 1 GB 行存 pack）。只要在构建期顺手多产出一份**按日期切块的列存截面（panel）**——最新截面约 1.2 MB，历史窗口/全历史按需可选——设备端就能从「只能看单标的」升级为「任意日期看全市场横截面」，支撑排名、分布、选股、回测、市场宽度等一整个应用层。

---

## 1. 现状事实（地基）

### 1.1 周更指标缓存

| 项 | 事实 |
|---|---|
| 覆盖 | 沪深主板 + 沪深京指数 + 扩展行情指数 = **3746 标的** × 4 周期（周/月/季/年）= **14984 条** |
| 配置 | 固定默认：主图 MA + CMK；副图 CDJ / COL / MACD（[Indicators.swift](file:///Volumes/home/repositories/Kline2/tools/IndicatorCacheBuilder/Sources/IndicatorCacheBuilder/Indicators.swift#L155-L159) `DefaultConfig`），默认参数 |
| 每条 entry | 27 条曲线 = 19 条有效线 + 8 条常量参考线（CDJ/COL 的 Q/W/E/R：15/85/35/65、-5/105/35/65） |
| 大小 | pack：周 727 MB / 月 182 MB / 季 70 MB / 年 27 MB（合计 ~1006 MB，含 manifest 21 MB = 979.6 MiB raw）；上传 gzip 后 583.3 MiB |
| 曲线根数 | 周线最长 1828（中位 844）、月 432（198）、季 144（66）、年 36（16） |
| manifest | 21.0 MB，其中 **~18.25 MB** 是 14984 条逐条重复的 `configFingerprint` 全文本（1181 字符/条 × 14984，JSON 转义后占 87%），纯冗余（顶层已按周期存了 `configFingerprints`/`partFingerprints`） |

### 1.2 设备端布局（行存）

- 按 `(metaId, period)` 变长 entry 存 pack，manifest 记 `offset/length`（[IndicatorDiskCache.swift](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorDiskCache.swift#L459-L469)）。
- 启动 `ensurePrepared()` 只解码 manifest 建内存索引（[L617-L645](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorDiskCache.swift#L617-L645)）；曲线按需 `loadEntry → readSlice` 切片读盘（[L852-L932](file:///Volumes/home/repositories/Kline2/Kline/Chart/IndicatorDiskCache.swift#L852-L932)）；**不常驻 RAM**，`ChartCacheStore` 内存 LRU 只有 12 个标的（[ChartCacheStore.swift](file:///Volumes/home/repositories/Kline2/Kline/Chart/ChartCacheStore.swift#L83-L87)）。
- 这决定：行存极适合「单标的看图」（一次 pread 读 194 KB 解码）；但「横截面」在行存里要遍历 3746 条变长 entry，不可取。

### 1.3 为什么补一份列存（与行存互补）

- 行存 = 按**标的**切变长块；列存 = 按**日期**切变长块。同一份数据的两个转置视图，不是每套参数一份。
- 列存定位 O(1)：`offset = blockOffset + header + colIdx × count × 4`（manifest 记 `date → (offset, count, length)` 亦可）。
- 一次截面 = **3746 × 4B = 14,984 B ≈ 14.6 KiB 连续 pread**；排序 3746 个 float ~1 ms，纯连续内存，SIMD 友好；不用常驻 RAM。
- 不存在「稀疏/稠密」问题：日期块只放当天实际有 bar 的标的（变长块），最新一天 3746 只都有值，天然满列。

体积估算（19 条线 + uint32 成员表，float32）：

| 覆盖范围 | 体积 |
|---|---:|
| **最新一期 4 周期截面** | **≈ 1.2 MB** |
| 最近 12 期（4 周期） | ≈ 14 MiB |
| 最近 52 期周线 | ≈ 15 MiB |
| 最近 260 期周线（5 年） | ≈ 74 MiB |
| 全历史变长日块（4 周期真实有效值 ~8400 万个 × 4B） | ≈ 350 MB |

> 备注：早先估算的「全历史稠密 662 MiB」是最朴素定长列（1828 × 3746 平铺）的记账；按日期变长块 + 成员表，全历史 ≈ 350 MB；而最新截面两种布局等价（~1.2 MB）。

---

## 2. 数据设计

### 2.1 文件布局

```
Documents/XsecCache/
  manifest.json          # schemaVersion、datasetFingerprint、每周期 columns 元信息、dates 日期轴、blocks 索引
  xsec_weekly.bin        # 周线截面列文件
  xsec_monthly.bin
  xsec_quarterly.bin
  xsec_yearly.bin
```

- manifest 每周期：`columns`（列名/单位/格式化提示）、`dates`（int32 yyyymmdd[]）、`blocks`（date → offset/count/length）。
- 日期块内部（**线优先**，便于按列一次连续读）：

```
[count int32][metaId × count (uint32，升序)][col0: count × float32][col1: count × float32]...
```

- 查询某日某列：`blockOffset + header + colIdx × count × 4` 一次 pread。
- 成员表优化（可选）：全市场 3746 只时可用 3746-bit bitmap（469 B/日）+ 漏网索引，替代 15 KB metaId 数组。
- 排名/分布默认**只统计 `meta.type == 沪深主板`**（3746 里含 沪深京指数/扩展行情指数），指数可作对照。

### 2.2 列清单（v1 建议，四组）

**A. 基础行情列**（构建期从主库 K 线顺手带出，字段对齐 [MarketField.swift](file:///Volumes/home/repositories/Kline2/Kline/Market/MarketField.swift)）

| 列 | 说明 |
|---|---|
| `close` `open` `high` `low` `prevClose` | 当根 K 线价 |
| `changePct` | 涨跌幅（%） |
| `amplitude` | 振幅（%） |
| `volume` `amount` | 成交量、成交额（DB 字段 `vol`/`amo`） |
| `volRatio` | 量比 = 当根成交量 / 近 5 期均量 |
| `pct3d` `pct5d` `pct10d` `pct20d` `pct60d` | 近 N 期涨幅（行情页现有列的直接数据源） |

**B. 默认指标 19 条有效线**（8 条常量参考线不入列，前端按常量补画）

- MA：`M1` `M2` `M3` `M4`（PERIOD(5,10,20,60)）
- CMK：`STOR` `MIDR` `WEKR` `WEKS` `MIDS` `STOS`
- CDJ：`K` `D` `J`；COL：`K` `D` `J`；MACD：`F` `A` `M`

**C. 派生列**（构建期算好，四周期统一口径）

| 列 | 说明 |
|---|---|
| `bias` | 距 MA20 乖离率 `(close − MA20) / MA20` |
| `maAlign` | 均线排列档位（0–4，如 `close>MA5>MA10>MA20>MA60`） |
| `distHigh` / `isNewHigh` | 距 N 期新高百分比 / 创 N 期新高标志 |
| `distLow` / `isNewLow` | 距 N 期新低百分比 / 创新低标志 |
| `streak` | 连涨/连跌周期数（带符号） |
| `volatility` | 近 N 期收益率标准差 |
| `rangePos` | 收盘落在近 N 期高低区间的位置 [0,1] |
| `turnRatio` | 成交额 / 近 N 期均额（量能温度） |
| `goldCross` / `deadCross` | 各指标金叉/死叉标志（或由前端从线值现算） |

**D. 排名/统计层**（倾向 App 端现算，不落盘）

- 全市场排名、百分位、z-score、分位桶：在同一次 14.6 KiB 读上现算（排序 3746 float ~1 ms）。
- 如未来发现某些榜单高频，可离线产出预排序 rank 侧车（每日期每题 ~7.5 KB，可选）。

### 2.3 构建与下发链路

- 构建：现有 [cnb_indicator_cache_pipeline.py](file:///Volumes/home/repositories/Kline2/scripts/cnb_indicator_cache_pipeline.py) 合并后新增一步导出（或 CLI 增加 `--export-xsec latest|recent|full`）；校验 `datasetFingerprint` 与主库一致；gzip 推 CNB（沿用 `indicator-cache` 分支或新开 `indicator-xsec`）。
- 体积很小（latest 1.2 MB / recent 14 MiB），可随缓存一起下发；全历史档（~350 MB）作为可选开关。
- 设备侧新增 `XsecStore`（建议 `Kline/Chart/XsecStore.swift` 或 `Kline/Data/`）：只解析小 manifest；按需 pread 日期块；与 `IndicatorDiskCache` 解耦，仅共享 `datasetFingerprint` 校验。
- metaId 重锚：每周主库整库替换会重排 metaId；截面与同周主库配套生成、一起下发，fingerprint 校验通过才替换（与 `IndicatorDiskCache` 的接受逻辑一致）。

---

## 3. 畅想：有了任意历史日期截面能做什么

### 3.1 市场宽度 / 市场温度计

- 每个日期算全市场广度指标：站上 MA20/MA60 占比、MA 多头排列占比、MACD>0 占比、CDJ 超买/超卖家数、金叉/死叉家数、创新高/新低家数、涨跌家数（首页 [HomePageModel.swift](file:///Volumes/home/repositories/Kline2/Kline/Home/HomePageModel.swift) 已有最新聚合，可对齐历史序列）。
- 「市场宽度曲线」叠加指数或单独页；通过历史分位识别极端日（如「超买家数近 5 年 99 分位」）、回放复盘。
- 四周期各一份 → 周/月/季/年四个尺度的广度温度。

### 3.2 排名与分布

- 任意日期任意列的 Top/Bottom N 榜单（点进主图）。
- 分布直方图、分位数、偏度、集中度；「当前值在历史分位」。
- 单标的相对强弱：当日横截面百分位 + 历史排名曲线（自选页 / 详情页「市场位置」卡片）。
- 热力图 / 树图：按任意列着色分档看全市场。

### 3.3 选股 / 筛选 / 公式

- **任意历史日期的条件选股**（条件 = 截面 A/B/C 列，多条件与/或），「回到 2020-03-27 当天会选出哪些」。
- **多周期共振**：周/月/季/年同日截面联合筛选（周线金叉 + 月线站上 MA5 + 季线向上）。
- 公式语言（[FormulaEngine.swift](file:///Volumes/home/repositories/Kline2/Kline/Formula/FormulaEngine.swift) / [StrategyFormula.swift](file:///Volumes/home/repositories/Kline2/Kline/Formula/StrategyFormula.swift)）新增**横截面函数**：`RANK(...)`、`PERCENTILE(...)`、`CROSS_SECTION(...)` —— 公式第一次能引用「其他标的」。
- 接入现有 [StrategyPickRunner.swift](file:///Volumes/home/repositories/Kline2/Kline/Formula/StrategyPickRunner.swift) 选股与 [SimCondEngine.swift](file:///Volumes/home/repositories/Kline2/Kline/Trading/SimCondEngine.swift) 条件式模拟引擎（条件可支持「横截面排名进入 Top X」）。

### 3.4 回测与轮动

- **横截面轮动回测**：按列排名 Top N / Bottom N 定期调仓（动量 / 反转 / 量能 / 均线多头），接入 [StrategyBacktestEngine.swift](file:///Volumes/home/repositories/Kline2/Kline/Backtest/StrategyBacktestEngine.swift)。
- 因子检验：单列 IC、分组收益、多空组合，全部在截面数组上跑（每期 3746 个 float）。
- 多周期多因子组合（周频调仓 + 月/季过滤）。

### 3.5 行情 / 自选界面

- 行情页现有指标列（涨跌幅 / 振幅 / 量比 / MA5–60 / 近 N 期涨幅，[MarketField.swift](file:///Volumes/home/repositories/Kline2/Kline/Market/MarketField.swift)）改由截面直接喂数，且**任意历史日期可排序/筛选**。
- 新增指标列排序（任意 19 线 + 派生列）、榜单页（金叉榜、新高榜、超卖榜…）。
- 自选股排名监控与提醒：排名进入 Top N / 分位突破阈值 → 提醒。
- 详情页「市场位置」模块：全市场分位、排名、相对强弱曲线。

### 3.6 图表叠加（与前后讨论衔接）

- 截面聚合曲线当「指标」叠加在主/副图：如「全市场站上 MA20 占比」叠加在指数或个股副图上。
- 叠加其他标的的指标曲线（限默认配置、按日期对齐、归一化）：截面天然提供「同期对比」数据（如叠加某标的相对市场分位线）。

### 3.7 训练 / 模拟 / 复盘

- 训练回放时的「当日市场状态」面板（宽度、分位、排名）。
- 训练成绩加「同期相对全市场名次」。
- 模拟持仓归因：持仓在截面中的排名 / 相对强度变化。

### 3.8 数据导出 / 研究

- 导出某日全市场截面 CSV 给 Python 引擎做二次分析，或 Python 引擎直接读截面文件。

---

## 4. 分期路线图（建议）

| 阶段 | 内容 |
|---|---|
| **Phase 0 数据地基** | pipeline 产出 v1 列（A+B+C 基线）；`XsecStore` 读取 + 校验；先 latest 快照（~1.2 MB） |
| **Phase 1 展示** | 详情页「市场位置」分位/排名；行情页列排序接截面；1 个榜单页/分布图 |
| **Phase 2 筛选** | 历史日期条件选股 + 多周期共振 |
| **Phase 3 深度应用** | 轮动回测 + 市场宽度时间序列（扩到近 52/260 期或全历史档）；公式语言横截面函数 |

> 每阶段遵守项目设备验证流程（`kline-device-validation-loop` 规则）。

---

## 5. 风险 / 边界（务必记牢）

1. **仅默认配置**：用户改参数/换指标 → 配置指纹变化，截面不可用，相关 UI 必须降级提示，不可用错数据。
2. **周更滞后**：截面反映最新已闭合周线主库，不是盘中；若视图 cutoff 截断，也需统一口径。
3. **metaId 可能重锚**：截面与主库同版本配套；fingerprint 校验失败整份失效。
4. **体积取舍**：latest 1.2 MB / recent 14 MiB / full ~350 MB，需产品决策；按档位下发。
5. **精度**：float32（7 位有效数字）用于排名/分布/筛选足够；若当精确展示值，需 float64（体积×2）或回行存取原值。
6. **8 条常量参考线不入列**（Q/W/E/R）。
7. **不常驻 RAM**：按需 14.6 KiB 连续读，查询毫秒级。
8. **manifest 冗余**：现有 21 MB 中 ~18 MB 是逐条 `configFingerprint` 重复文本——如改动 manifest 结构，可顺带外移到周期级，省 18 MB 与启动解码耗时。

---

## 6. 命名与落点建议（供后续实施）

- **构建**：`scripts/cnb_indicator_cache_pipeline.py` 增加 `--xsec latest|recent|full` 与导出步骤；`tools/IndicatorCacheBuilder` 增加 `--export-xsec`。
- **设备**：`Kline/Chart/XsecStore.swift`（或 `Kline/Data/`）单例；API 草案：`values(period:date:column:) -> [Float]`、`rank(...)`、`distribution(...)`。
- **文档**：本文件即长期蓝本；每完成一个 Phase 回来补「实施记录」。

---

## 附录 A：与行存的关系速查

| | 行存（现状） | 列存（本构想） |
|---|---|---|
| 切分维度 | 按 (标的, 周期) 变长块 | 按 (周期, 日期) 变长块 |
| 定位方式 | manifest `(metaId, period) → offset/length` | manifest `date → offset/count`（或固定偏移计算） |
| 单次读取 | ~194 KB（周线一条 entry） | 14.6 KiB（一日一列） |
| 典型用途 | 单标的看 K 线/指标图 | 全市场排名、分布、宽度、选股、回测 |
| 存储位置 | `Documents/IndicatorCache/`（1 GB） | `Documents/XsecCache/`（latest ~1.2 MB） |
| 生成时机 | CNB 周更（现有管线） | CNB 周更同一趟顺手导出 |
