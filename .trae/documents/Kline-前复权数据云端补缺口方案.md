# Kline 前复权数据「本地常开 PC 生产 + 云端小包分发」方案

> 状态：方案分析（未实施）
> 目标：用 `https://data.tdx.com.cn/vipdoc/hsjday.zip` + 官方 `gbbq.zip` 生成**前复权**日线/周期线，
> 以**最小差分包**合入设备主库；盘中仍走腾讯 API；**设备不下载/不解压 530MB 整包**。
> 生产端放在**一台常开的本地 Windows PC**（境内网络），只把几 MB~几十 MB 的结果上传云端。

---

## 1. 结论

**方案可行，且比 GitHub Actions 更适合当前约束。**

推荐架构：

```
本地常开 PC（境内网络）                         云端（CNB / GitHub）               iPad
┌─────────────────────────────┐          ┌──────────────────────┐      ┌─────────────────────┐
│ 21:30 定时任务               │          │ qfq-data 分支         │      │ 17:30 / 回前台       │
│ ① 下载 hsjday.zip 530MB     │  小包    │  patch_<seq>.db      │ 小包 │ ① 拉 manifest        │
│ ② 下载 gbbq.zip 6MB         │ ───────► │  manifest.json       │ ───► │ ② 校验 sha256        │
│ ③ Python 解算前复权          │ 5~30MB   │  status.json         │ 5~30MB│ ③ 主库五表 UPSERT    │
│ ④ 与 mirror.db 差分          │          │                      │      │ ④ 清增量库 + 热刷新  │
│ ⑤ 上传 patch + manifest     │          │                      │      │ ⑤ 失败回退腾讯补缺口 │
└─────────────────────────────┘          └──────────────────────┘      └─────────────────────┘
```

关键点：

1. **530MB 整包只在境内 PC 下载一次/每天一次**，实测本机 30.7 MB/s，约 18 秒；设备完全不碰。
2. PC 用上传文件里的 `tdx_fq.py` 同一套仿射复权算法（已与通达信导出逐行核对，6128 行零误差）。
3. PC 维护一份 `mirror.db`（设备主库副本），每天只产出**真正变化**的行：新交易日 + 除权改写的历史行。
4. 设备只下载差分包，走现有 `MainDBMerger` 的「五表 UPSERT + 单事务」路径，改动面可控。
5. 云端优先用**已存在的 CNB `sunchuquin/kline-data`**（境内实测约 1MB/s）；GitHub Release 只做小包备份。
6. GitHub Actions 不作为主生产端：境外 runner 拉国内 530MB 源不稳定/慢（历史已有 502 实证），
   且定时任务长期无人提交会被停用；它最多做「监控/备份」。

---

## 2. 实测依据（2026-12-06 核对）

### 2.1 数据源

| 项 | 实测值 | 说明 |
| :--- | :--- | :--- |
| `hsjday.zip` | **555,582,185 B ≈ 530 MiB** | `Last-Modified: 2026-12-04 07:58 UTC` = 北京 15:58，与官网“更新日期 15:58”一致 |
| 包内文件 | **12,274 个 `.day`** | `sh` 5,981 / `sz` 5,929 / `bj` 364；全部是 `vipdoc/{sh,sz,bj}/lday/*.day` |
| 解压后 | **915.9 MiB** | 32 字节/条，约 2,860 万条日线 |
| 指数覆盖 | `sh000001`、`sh000300`、`sh000905`、`sh999999`、`sz399001`、`sz399006` 均在包内 | 上交所/深交所指数可直接映射 |
| `gbbq.zip` | **6,355,668 B ≈ 6.1 MiB** | 官方资料库：`https://www.tdx.com.cn/products/data/data/dbf/gbbq.zip` |
| gbbq 包内容 | `gbbq` 6,045,431 B + `gbbq.map` + `infoharbor*.txt` + `base.dbf` 等 | 除权除息 + 名称/资料；`Last-Modified 2026-12-04 12:48 UTC` = 北京 20:48 |
| 本机 TDX 本地数据 | `C:\new_tdx64\vipdoc\{sh,sz,bj}\lday` 文件数与整包完全一致（5981/5929/364） | 可作为整包下载失败时的兜底源 |
| 本机 gbbq | `T0002\hq_cache\gbbq` 5,653,177 B，mtime `2026-12-04 23:29` | 客户端同步版；官方 zip 优先，本地兜底 |

### 2.2 与主库标的的覆盖关系

主库清单 `src/data/universe.txt` 共 **3,611** 只（SH 1,756 / SZ 1,556 / 62# 250 / 27# 26 / 102# 23）。

| 覆盖情况 | 数量 | 说明 |
| :--- | ---: | :--- |
| `hsjday.zip` 可映射 | **3,335 / 3,611** | `SH#/SZ#/BJ#` 直接映射；`62#/102#` 的 000/399/980 段按代码在 sh/sz 中查找 |
| 不可映射 | **276** | `62#` 227 只、`27#` 26 只、`102#` 23 只（恒生/中证/国证定制指数） |
| 腾讯 API 当前覆盖 | 3,312 / 3,611（CNB `live/manifest.json` 2026-12-04） | 与 hsjday 高度重叠；hsjday 多覆盖约 23 只，且能给出**完整历史 + 复权改写** |

> 结论：hsjday 解决的是**前复权历史质量**与**沪深京全量日线**；它**不解决**那 276 只扩展行情指数。
> 这 276 只继续走现有的腾讯/电脑侧兜底（其中腾讯仅覆盖 `27#HSI/HSCEI/HSTECH` 等少数）。

### 2.3 主库口径（已从旧文档与代码确认）

| 项 | 事实 | 依据 |
| :--- | :--- | :--- |
| 主库价格 | **前复权** | [复权差分重灌通道](../documents/live-sync/modules/复权差分重灌通道.md) 第 2 节 |
| 主库规模 | 1,379.7MB；`meta` 3,611；`daily` 1,400.8 万行 | 旧 spec 实测 |
| 五张表 | `daily/weekly/monthly/quarterly/yearly`，主键 `(meta_id,date)` | [tdx_parser.py](file:///c:/Users/sunck/home/projects/ios/Kline/src/tdx_parser.py) |
| 周期线 `date` | 该周期**首个交易日**；周 = 该标的当周第一个交易日；月/季/年同理 | 旧 spec §7 实测 |
| 主库写入 | 设备侧只读打开；写走引擎 `db_write.py` 的 `main_db_merge`（单事务） | [MainDBMerger.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Data/MainDBMerger.swift)、[db_write.py](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/PyScripts/db_write.py) |
| `.day` 成交量 | 个股已经是**股**（实测 `amt/(vol*close) ≈ 0.99~1.04`）；指数是另一套口径（0.14~0.48） | 本机 600000/601398/000001/300750/688981/920001 实测 |
| `.day` 成交额 | 元（个股 600000 实测 804,847,040） | 同上 |
| 复权算法 | 逐事件仿射：`P' = (P - a/10 + c*q/10) / (1 + s/10 + q/10)`；最新一根不变 | [tdx_fq.py](file:///c:/Users/sunck/.trae-cn/attachments/e4965044-dbf8-4bed-90a4-187feb6789d1_88ce987b-ce08-4913-99a7-4b64bc6d4891_tdx_fq.py) |

> **重要**：个股 `.day` 的 `vol` 已经是股，不需要再 ×100；`tdx_fq.py` 里的 `amt/(v*c)>20` 只是一个
> 针对历史异常行的兜底（600010 实测零误差）。新脚本**原样复用**该规则，不另造一套。

### 2.4 网络/通道实测

| 通道 | 实测 | 结论 |
| :--- | :--- | :--- |
| 本机下载 hsjday（20MB range） | **30,750,525 B/s ≈ 30.7 MB/s** | 530MB ≈ 18 秒 |
| 本机下载 gbbq.zip | 275,410 B/s ≈ 275 KB/s（6.1MB / 23s） | 可接受；也可直接用本机 TDX 的 gbbq（0 秒） |
| CNB 匿名 raw | 约 **1 MB/s**（旧文档实测） | 设备下载 10MB ≈ 10 秒 |
| GitHub Release / raw | 旧文档实测 raw 约 62 KB/s | 只做备份，不做主源 |
| GitHub Actions 拉国内源 | 旧文档实证：境外 runner 访问东财 502 | **不把整包下载放在 Actions** |

---

## 3. 为什么不用 GitHub Actions 做生产端

| 维度 | GitHub Actions | 本地常开 PC（推荐） |
| :--- | :--- | :--- |
| 530MB 整包下载 | 境外 runner 跨境拉 `data.tdx.com.cn`，慢且可能被拒/超时 | 境内 30.7MB/s，约 18 秒 |
| gbbq 下载 | 同样跨境；官方 `www.tdx.com.cn` 本身也慢 | 可用本机 TDX gbbq，秒级 |
| 定时可靠性 | 公开仓库 cron 可被延迟；**60 天无提交会自动停用** | Windows 任务计划，稳定可控 |
| 运行上限 | 单 job 6 小时（本任务够用，但不是问题重点） | 无 |
| 调试 | 每次改脚本要 push、等 workflow | 本地直接跑、看日志 |
| 成本 | 公开仓库免费 | 电费（PC 本来就常开） |
| 结论 | **不适合做 530MB 日更生产** | **推荐** |

> GitHub Actions 仍可保留一个**轻量监控**：每天读 `status.json`，超过 2 个交易日未更新就发通知。
> 但不要让它下载整包。

---

## 4. 总体设计

### 4.1 PC 侧日任务（21:30 北京时间）

为什么是 21:30：`hsjday.zip` 约 15:58 更新，官方 `gbbq.zip` 约 20:48 更新；21:30 两者都已就绪。
如果 21:30 发现 ETag/Last-Modified 未变（非交易日或源未更新），再等 22:30 重试一次。

步骤：

1. **下载**（`curl.exe`，带浏览器 UA；`urllib` 会被反爬 JS 页拦截）：
   - `hsjday.zip` → 工作目录；记录 `ETag` / `Last-Modified`。
   - `gbbq.zip` → 解出 `gbbq`；失败则回退 `C:\new_tdx64\T0002\hq_cache\gbbq`。
2. **读取 universe**：`src/data/universe.txt`（3,611 只，`file/code/name/type`）。
3. **逐只解算前复权**（复用 `tdx_fq.py` 的 `read_day` + `affine_params`）：
   - 直接从 zip 成员读取，不整包解压（省 916MB 磁盘与解压时间）。
   - 映射：`SH#600000 → sh/lday/sh600000.day`；`SZ# → sz/`；`BJ# → bj/`；`SH#999999 → sh999999`；
     `62#/102#` 按 code 在 `sh`/`sz` 中查找（000 段优先 sh，399/980 段优先 sz）。
   - 生成前复权日线（OHLC 用仿射变换；`vol/amo` 保持原值）。
4. **生成周期线**：按主库口径（`date` = 周期首个交易日；OHLC 聚合；`vol/amo` 累加）。
   可直接复用 [tdx_parser.py](file:///c:/Users/sunck/home/projects/ios/Kline/src/tdx_parser.py) 的
   `precompute_monday_cache_by_range` / `period_key` / `handle_data` 逻辑。
5. **与 `mirror.db` 差分**：逐只比对五张表，收集新增/变化的行；浮点容差 `1e-6`。
   - 新交易日 → 追加行。
   - 新 gbbq 事件 → 该只**全历史**前复权价变化 → 输出该只全部受影响行（这正是“整段重灌”）。
   - 原始 `.day` 历史被修正（无 gbbq 事件）→ 同样由差分自动捕获。
   - 基线有、新输出没有的 `(file,date)`：**只统计不删除**（退市/停牌尾部历史）。
6. **写补丁**：`patch_<seq>.db`（五表 + `bkt_meta` + `patch_info`），`VACUUM` 压缩。
7. **上传**：CNB `qfq-data` 分支 `qfq/` 目录；同时写 `manifest.json` / `status.json`。
8. **本地应用**：上传成功后，把同一补丁应用到 `mirror.db`，使下一轮差分是增量的。
   - 上传失败则不应用，下一轮会重新生成同样差分（幂等）。

### 4.2 前复权口径（与主库一致）

复用 `tdx_fq.py`，不做第二套实现：

- `load_xdxr`：`pytdx.reader.gbbq_reader.GbbqReader` 解 `gbbq`，只取 `category=1`（除权除息）。
- `affine_params`：逐事件仿射；`每10股` 的派息/配股价/送转/配股；事件按日期排序；最新一根 `A=1,B=0`。
- 价格保留 2 位小数；`vol/amo` 保持原始（不复权）。
- 新鲜度检查：沿用 `check_gbbq_freshness`（全市场最新除权日早于今天 N 天则告警；N 默认 10）。
- **验收金标准**：同一只票、同一天，与 `tdx_fq.py` 在本机 `C:\new_tdx64` 上的输出逐字段一致
  （价格 0.01、量额 1e-6）；抽 10 只（沪/深/北/科创/指数）通过才发布。

### 4.3 `mirror.db`：为什么需要、怎么来

**为什么需要**：前复权一次新除权会改写该只**从上市首日到除权前**的全部价格；不知道“设备主库现在是什么值”，
就无法只发变化行。`mirror.db` 是“设备主库当前状态”的副本。

**怎么来（一次性）**：

- 从 iPad 取一次 `Documents/tdx.db`（USB/AFC 或局域网导出），复制到 PC 的 `C:\kline-qfq\mirror.db`；
- 或使用用户已有的 `C:\Users\sunck\home\tdx.db`（1.38GB，与设备同源）复制一份；
- 记录 `sha256`、`meta` 行数、各表 `MAX(date)` 作为基线指纹。

**日常**：PC 每轮把已发布的补丁应用到 `mirror.db`，保持与设备主库同步。
若设备做过 USB 全库替换/回滚，重新复制一次 `tdx.db` 并重建基线（`--rebaseline`）。

**兜底**：没有基线时，`--bootstrap` 模式生成一份全量前复权补丁（3,335 只全历史五表），
通过 USB/局域网一次性导入设备；体积大（预计数百 MB），只做一次，不走日常下载。

### 4.4 云端发布

**主通道：CNB `sunchuquin/kline-data` 的独立分支 `qfq-data`**

- 不能复用现有 `data` 分支：CNB 的 `live/` 流水线每天用 **orphan commit 强推** `data`，
  会把同一分支上的 `qfq/` 目录覆盖掉。
- `qfq-data` 分支只放：
  ```
  qfq/manifest.json
  qfq/status.json
  qfq/patch_000042.db
  qfq/patch_000043.db
  ...
  ```
- 保留最近 **30** 个补丁；每轮用 orphan commit 重建，旧对象不可达 → 仓库体积恒定（约几十 MB）。
- 匿名下载地址（已实测可用格式）：
  `https://cnb.cool/sunchuquin/kline-data/-/git/raw/qfq-data/qfq/manifest.json`
- CNB 单文件 raw 上限 100MiB；日常补丁应远低于此。若某天峰值超过，按 50MB 分片（`patch_<seq>_s<i>.db`）。

**备份通道：GitHub Release `data-qfq`（prerelease）**

- 资产：`manifest.json`、最近 3~5 个 `patch_*.db`、`status.json`。
- 设备下载失败 CNB 时自动回退 GitHub；GitHub 在国内慢，但日常包小，可接受。
- 不把 530MB 整包或大 bootstrap 放 GitHub。

**令牌**：PC 用 CNB 访问令牌（仅 `contents:write` 到 `kline-data`），存 Windows 凭据管理器；
不写入仓库、不打印到日志。GitHub 备用通道用 fine-grained PAT 或 `gh` 登录态。

### 4.5 补丁格式（设备可直接 ATTACH）

```sql
-- patch_<seq>.db
CREATE TABLE bkt_meta(
  file TEXT PRIMARY KEY, code TEXT, name TEXT, type TEXT, updated_at INTEGER);
CREATE TABLE bkt_daily(
  file TEXT, date INTEGER, open REAL, high REAL, low REAL, close REAL, vol REAL, amo REAL,
  PRIMARY KEY(file, date));
-- bkt_weekly / bkt_monthly / bkt_quarterly / bkt_yearly 同构
CREATE TABLE patch_info(key TEXT PRIMARY KEY, value TEXT);
-- patch_info: run_id, seq, trade_date, generated_at, base_max_date, universe, covered
```

- `file` 是端到端唯一键（3,611/3,611 唯一）；`code` 有重复，**不能用**。
- 只包含“变化的行”，不是全量；设备用 `INSERT OR REPLACE` 覆盖。
- 行数参考：常态 22~24 只/交易日发生除权（旧文档实测），峰值上百只；
  每只全历史约 2,000~6,000 根日线 + 周期线 → 常态约 5~20MB，峰值约 30~60MB（待 Phase 2 实测）。

### 4.6 manifest.json

```json
{
  "schema": 1,
  "channel": "qfq-daily",
  "run_id": "20261206-2130",
  "seq": 42,
  "prev_seq": 41,
  "trade_date": 20261205,
  "generated_at": 1796500000,
  "source": {
    "hsjday_etag": "\"6b1272be-211d82e9\"",
    "hsjday_last_modified": "Fri, 04 Dec 2026 07:58:54 GMT",
    "gbbq_last_modified": "Fri, 04 Dec 2026 12:48:58 GMT",
    "gbbq_max_event_date": 20261204
  },
  "universe": 3611,
  "covered": 3335,
  "missing_sample": ["27#HSI", "62#H11014"],
  "rows": {"daily": 0, "weekly": 0, "monthly": 0, "quarterly": 0, "yearly": 0},
  "bytes": 12345678,
  "sha256": "…",
  "patches": [
    {"file": "patch_000042.db", "seq": 42, "date": 20261205, "bytes": 12345678, "sha256": "…"}
  ],
  "status": "ok"
}
```

- `seq` 单调递增；设备记录 `lastAppliedSeq`。
- 设备发现 `lastAppliedSeq + 1 < patches[0].seq`（中间包已被清理）→ 提示需要整库重同步。
- `status.json` 额外写 `last_success_at`、`error`、`hsjday_bytes`、`elapsed_sec`，供设备 UI/监控读取。

---

## 5. 设备侧设计

### 5.1 新增组件

| 文件 | 职责 |
| :--- | :--- |
| `Kline/Infrastructure/QfqPatchService.swift`（新增） | 拉 manifest → 比较 seq → 下载补丁 → sha256 校验 → 调应用器；Wi-Fi/蜂窝策略；失败回退 |
| `Kline/Data/QfqPatchApplier.swift`（新增） | 在 `DatabaseManager.dbQueue` 上调用引擎 `main_apply_patch`；更新 `meta.last_date`；清增量库；reload |
| `Kline/PyScripts/db_write.py`（修改） | 新增 op `main_apply_patch`：`ATTACH` 补丁库 → 五表 `INSERT OR REPLACE ... SELECT` → `meta.last_date` → 单事务 |
| `Kline/Python/DbWriteBridge.swift`（修改） | 新增 `mainApplyPatch(dbPath:patchPath:)` |
| `Kline/Infrastructure/TdxSyncManager.swift`（修改） | 17:30 档：腾讯补缺口 + 合并主库后，再触发 `QfqPatchService`；失败保持原行为 |
| `Kline/Infrastructure/TdxSyncConfig.swift`（修改） | 新增开关、CNB/GitHub 源、`lastAppliedSeq`、Wi-Fi-only 阈值 |
| `Kline/Profile/LocalUpdateView.swift`（修改） | 显示“前复权云端补丁”状态、最后日期、大小、手动检查/应用 |
| `KlineTests/QfqPatchContractTests.swift`（新增） | 补丁表结构、ATTACH 应用、meta.last_date、幂等、坏包拒绝 |

### 5.2 设备应用流程

```
17:30 到点
  → GapBackfill（腾讯，全市场；现有逻辑）
  → 自动合并主库（现有）
  → QfqPatchService.checkAndApply()
       ├─ 拉 manifest（CNB 主源，GitHub 备源）
       ├─ seq <= lastAppliedSeq → 结束
       ├─ 按 seq 顺序下载缺失补丁
       ├─ sha256 + SQLite 表结构校验
       ├─ main_apply_patch（dbQueue，单事务）
       ├─ 清空增量库（避免旧 raw/腾讯行遮蔽主库新前复权值）
       ├─ loadMetaList + notifyMainDBChanged + reload
       └─ 记录 lastAppliedSeq / trade_date
  → 失败：保留腾讯合并结果，UI 显示“云端补丁暂不可用”，下次再试
```

补充：

- **盘中 11:00 / 14:30 / 15:05 完全不变**，仍走腾讯，只覆盖清单标的。
- 17:30 的腾讯补缺口仍保留：它覆盖 276 只 hsjday 不可映射的标的；随后云端补丁覆盖 3,335 只的前复权数据。
- 若设备落后超过 30 个补丁（或 `seq` 不连续）→ 不自动应用，提示“请用 USB/局域网做一次全库同步”。
- 大包（>20MB）默认仅 Wi-Fi；蜂窝下提示或等下次 Wi-Fi。
- 补丁应用是幂等的：同一 `seq` 重复下载/应用结果一致；`lastAppliedSeq` 防止重复。

### 5.3 与现有链路的冲突处理

| 冲突 | 处理 |
| :--- | :--- |
| 增量库已有腾讯 raw 行，会遮蔽主库新前复权值 | 补丁应用成功后**清空增量库**；下一次盘中腾讯会重新写入 |
| 腾讯 bfq 与主库 qfq 的锚点校准 | 前复权“最新一根不变”，主库最新日仍是 raw 价；腾讯锚点校准继续有效 |
| 同一天腾讯先写、云端补丁后写 | 云端补丁 `INSERT OR REPLACE` 覆盖；以 qfq 为准 |
| 276 只不可映射标的 | 腾讯补缺口/合并主库保留；云端补丁不包含它们 |
| 主库被 USB 全库替换 | PC `mirror.db` 重新基线化；设备 `lastAppliedSeq` 清零或按新基线重置 |

---

## 6. 可行性量化

### 6.1 时间（PC 侧，估算）

| 步骤 | 估算 |
| :--- | :--- |
| 下载 hsjday.zip（530MB） | ~18s（实测 30.7MB/s） |
| 下载/解 gbbq.zip | 0~23s（优先本机 TDX gbbq） |
| 从 zip 读取 3,335 只 + 仿射复权 | 30~90s（约 830 万根日线；Phase 1 实测） |
| 与 mirror 差分 + 写补丁 | 10~60s |
| 上传 5~30MB 到 CNB | 5~30s |
| **合计** | **约 2~4 分钟/天** |

### 6.2 体积

| 项 | 估算/实测 |
| :--- | :--- |
| 整包下载 | 530MB（只在 PC，设备 0） |
| 解压后 | 916MB（PC 可选择不落盘，直接从 zip 读） |
| `mirror.db` | 1.38GB（一次性） |
| 日常补丁 | 常态 5~20MB；除权峰值 30~60MB（Phase 2 实测校准） |
| 设备首次 bootstrap | 数百 MB，走 USB/局域网，不走日常下载 |
| CNB 保留 30 包 | 约 0.3~1.5GB（orphan commit，仓库对象只存一份） |

### 6.3 设备侧耗时

- 补丁应用：`ATTACH` + 五表 `INSERT OR REPLACE`；参考旧链路 86 万行 / iPad mini 4 约 21.5s，
  日常 15 万行预计 **3~6s**；峰值 50 万行约 **10~15s**。
- 清增量库 + reload：< 1s。
- 下载 10MB @ 1MB/s：约 10s。
- **端到端（17:30 档）增加约 15~30s**，可接受；失败不影响腾讯链路。

### 6.4 成本与可靠性

- CNB 免费额度内（旧文档核算月耗约 2.75%）；本方案不新增 CI 计算，只上传小文件。
- PC 常开电费忽略；无云服务器费用。
- 单点故障：PC 宕机/断网 → 设备回退腾讯（部分标的），UI 显示云端数据过期。
- 建议 PC 用 SSD、至少 10GB 空闲；Windows 任务计划设为“无论用户是否登录都运行”，失败重试 2 次。

---

## 7. 风险与对策

| 风险 | 影响 | 对策 |
| :--- | :--- | :--- |
| PC 宕机/断网 | 无新补丁 | 设备回退腾讯；`status.json` 超过 2 个交易日未更新则 UI 告警 |
| gbbq 更新晚于 21:30 | 当天除权未处理 | 22:30 重试；或次日补丁修正；沿用新鲜度告警 |
| 前复权口径与主库不一致 | 历史价格错 | Phase 1 用 `tdx_fq.py` 金标准抽 10 只逐字段核对；全量对比 mirror 中无事件标的 |
| 补丁过大（峰值/首次） | 下载慢 | 日常只发差分；首次走 USB/局域网；>50MB 分片；>20MB 仅 Wi-Fi |
| CNB `data` 分支被 live 流水线强推覆盖 | qfq 文件丢失 | **使用独立 `qfq-data` 分支**，不复用 `data` |
| CNB 单文件 100MiB 上限 | 大包失败 | 分片 <50MB；bootstrap 走 GitHub Release/USB |
| 令牌泄露 | 仓库被写 | Windows 凭据管理器；最小权限；定期轮换；日志脱敏 |
| 设备 seq 断层 | 漏应用 | manifest 列最近 30 包；断层则提示整库重同步 |
| 增量库旧值遮蔽主库 | 图表显示旧价 | 补丁应用成功后清空增量库 |
| 276 只扩展指数 | 仍不更新 | 明确列为已知限制；继续用腾讯/电脑侧兜底，后续可接中证/国证官方源 |

---

## 8. 实施阶段与验收

### Phase 1 · PC 离线解算 + 金标准（不改 App）

- 新增 `tools/qfq_sync/`（PC 端脚本，不入 iOS target）：
  - `tdx_qfq.py`：从 `tdx_fq.py` 抽 `read_day` / `load_xdxr` / `affine_params`；
  - `build_patch.py`：universe → 读 zip → 前复权 → 五表 → patch；
  - `run_daily.ps1`：下载 + 调用 + 日志 + 退出码；
  - `config.json`：路径/源/令牌引用。
- 验收：
  - 10 只样本（沪/深/北/科创/指数）与 `tdx_fq.py` 输出逐字段一致；
  - 无事件标的与 `mirror.db` 历史逐行一致（容差 1e-6）；
  - 单只已知除权样本：`新价 = 旧价 × A + B`，与通达信前复权图一致；
  - 记录单次运行耗时、峰值内存、补丁体积。

### Phase 2 · 差分 + 补丁 + 本地 mirror

- 实现 `mirror.db` 差分、`patch_<seq>.db`、`manifest.json`、`state.json`；
- 连续跑 3 个交易日（可先用历史日期回放）；
- 验收：
  - 同日重跑 → 0 行变化（幂等）；
  - 补丁应用到 `mirror.db` 后，五表 `MAX(date)` 前移，抽查 5 只价格正确；
  - 除权样本的历史改写行数 = 该只全历史行数（符合预期）；
  - 无事件标的的补丁行数为 0。

### Phase 3 · 云端发布

- 建 CNB `qfq-data` 分支；PC 用令牌 push orphan commit；
- 写 `manifest.json` / `status.json`；
- 验收：
  - 另一网络匿名 `curl` 下载 manifest 与 patch，sha256 一致；
  - 连续 3 天只保留最近 30 包，clone 体积不增长；
  - GitHub Release 备份通道可下载。

### Phase 4 · 设备导入（Debug 开关，不自动触发）

- 新增 `main_apply_patch` 引擎 op + `DbWriteBridge.mainApplyPatch`；
- 新增 `QfqPatchApplier`，用本地文件/局域网上传的补丁在**设备主库副本**上验证；
- 验收：
  - `PRAGMA integrity_check` 通过；
  - 五表行数/`MAX(date)` 正确；
  - 未受影响标的不变；
  - 坏包（sha256 错/缺表）被拒绝且主库回滚。

### Phase 5 · 设备自动链路 + UI

- `QfqPatchService` 下载/校验/应用；
- 17:30 链路接入（腾讯 → 合并 → 云端补丁 → 清增量库 → reload）；
- `LocalUpdateView` 状态与手动按钮；
- 验收：
  - 真机端到端：17:30 后主库最新日 = 补丁 `trade_date`；
  - 除权股历史与前复权图一致；
  - 断网/无补丁时腾讯链路照常；
  - 蜂窝下大包不下载；
  - 设备重启后 `lastAppliedSeq` 保持。

### Phase 6 · 基线/迁移/监控

- 一次性 `mirror.db` 基线；`--bootstrap` 全量补丁路径；
- `status.json` + 监控（PC 心跳/设备 UI 告警）；
- 连续观察 2 周，确认补丁体积、失败率、设备耗时；
- 验收：2 周内无主库损坏、无漏补、无重复应用；失败可回退。

---

## 9. 假设与待确认

1. **云端主通道用 CNB `qfq-data` 分支**（境内快、已有仓库）；GitHub Release 仅备份。
   若你希望只用 GitHub，可把主备对调，但设备下载会明显变慢。
2. **一次性从 iPad 复制 `tdx.db` 到 PC 做 `mirror.db`**；若不方便，则走 `--bootstrap` 全量补丁（USB 一次性）。
3. **PC 每天 21:30 跑**（hsjday 15:58 + gbbq 20:48 之后）；设备 17:30 应用的是“前一晚”的补丁，
   当天除权在次日补丁修正。若要求当天 23:00 前修正，可把设备触发改到 22:30/回前台。
4. **276 只扩展指数暂不覆盖**（27#/62#/102# 定制段），继续走腾讯/电脑侧；后续可接中证/国证官方源。
5. **主库是前复权**这一前提已从旧文档确认；若实际有库是 raw，需要先做一次全库前复权重灌。
6. 设备自动应用默认**仅 Wi-Fi**、单包 >20MB 需确认；可在设置里改。

---

## 10. 关键文件清单

**PC 端（新增，建议 `tools/qfq_sync/`）**

- `tdx_qfq.py`、`build_patch.py`、`publish.py`、`run_daily.ps1`、`config.example.json`

**设备端（修改/新增）**

- 新增 `Kline/Infrastructure/QfqPatchService.swift`
- 新增 `Kline/Data/QfqPatchApplier.swift`
- 修改 `Kline/PyScripts/db_write.py`（`main_apply_patch`）
- 修改 `Kline/Python/DbWriteBridge.swift`
- 修改 `Kline/Infrastructure/TdxSyncManager.swift`
- 修改 `Kline/Infrastructure/TdxSyncConfig.swift`
- 修改 `Kline/Profile/LocalUpdateView.swift`
- 新增 `KlineTests/QfqPatchContractTests.swift`

**复用/参考**

- [tdx_fq.py](file:///c:/Users/sunck/.trae-cn/attachments/e4965044-dbf8-4bed-90a4-187feb6789d1_88ce987b-ce08-4913-99a7-4b64bc6d4891_tdx_fq.py)（复权金标准）
- [tdx_parser.py](file:///c:/Users/sunck/home/projects/ios/Kline/src/tdx_parser.py)（周期口径）
- [MainDBMerger.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Data/MainDBMerger.swift)（主库五表合并）
- [LiveDataStore.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Data/LiveDataStore.swift)（增量库/热刷新）
- [GapBackfill.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Infrastructure/GapBackfill.swift)（腾讯补缺口）
- [TdxSyncManager.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Infrastructure/TdxSyncManager.swift)（17:30 调度）
- 旧链路参考：[复权差分重灌通道](../documents/live-sync/modules/复权差分重灌通道.md)（补丁格式/五表/陷阱）

---

## 11. 一句话总结

把 530MB 的整包下载和 Python 解算放在**境内常开 PC**，每天只上传**变化行**（常态几 MB~几十 MB）到
**CNB `qfq-data` 分支**；设备 17:30 先跑腾讯兜底、再下载小补丁并五表 UPSERT 进主库。
这样既拿到 hsjday 的全量前复权历史，又避免设备下载/解压大包，也绕开 GitHub Actions 跨境拉国内源慢的问题。
