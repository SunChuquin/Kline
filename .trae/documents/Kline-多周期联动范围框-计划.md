# 多周期联动范围框模式 · 实施计划

## 1. 概要

在现有「联动多图模式」工具栏新增一个模式按钮，开启后：

- 所有视图显示同一段**逻辑时间范围**对应的双竖线范围框；
- 初始范围取**最右侧视图当前屏幕最右三根 K 线**覆盖的时间区间；
- 每个视图按自身周期，用现有 `KlinePeriod.periodDateRange` 把日期映射成要框住的 K 线下标；
- 任一视图都可拖动任意一侧竖线，只改共享范围的一端，另一端保持不变，其他视图实时重映射；
- 主图视口、单视图十字光标各自独立，互不联动；
- 复用现有 `LinkRangeAxisOverlay` 的视觉（蓝色半透明竖线 + 淡蓝底纹 + 面板分段 + 越界裁剪），不新造一套绘制。

核心状态分工：

| 状态 | 归属 | 作用 |
|---|---|---|
| `DualLinkSync.rangeSelection` | 多视图共享 | 唯一真值：逻辑起止日期（YYYYMMDD） |
| `rangeLinkEnabled` | KlineDetailView | 新模式总开关 |
| `visibleCount` / `endOffset` / `panOffset` | 每个 KlineChartView | 各自主图视口，和范围框完全隔离 |
| `selectedIndex` / `secondCursorIndex` | 每个 KlineChartView | 各自单视图十字光标，不发布、不接收 |

## 2. 现状分析（已确认）

### 2.1 联动工具栏与模式开关

- [KlineDetailView.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Chart/KlineDetailView.swift#L580-L788)：`toolbarRow` 联动分支依次是「边」按钮（约 670-693）、光标联动按钮 `personalhotspot`（约 712-748）、镜像、设置、快捷交易。
- 状态：`dualLink`（默认 true，约 193 行）、`cursorLinkEnabled`（约 196 行）、`cursorClearToken`（约 198 行）、`edgeAdjust`（约 200 行）。
- 联动 tile 入口：`tile(_:)` 约 1084-1107 行，统一把 `cursorLinkEnabled` / `cursorClearToken` / `linkSync` 传给所有 tile。

### 2.2 共享联动对象

- `DualLinkSync` 在 [KlineDetailView.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Chart/KlineDetailView.swift#L117-L132)：
  - `@Published cursorDate`、`@Published sourceRange`、`sourcePeriod`、`sourceID`；
  - 所有 tile 共享同一个实例（KlineDetailView 的 `@State linkSync`，约 252 行）。

### 2.3 现有「光标联动 + 不可编辑范围框」

- [LinkedReplaySupport.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Chart/LinkedReplaySupport.swift#L590-L600)：`linkRangeIndices` 仅在 `cursorLinkEnabled`、来源周期严格大于本视图周期时生效，用 `lowerBound` 把来源日期区间映射成本视图 K 线下标。
- [LinkedReplaySupport.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Chart/LinkedReplaySupport.swift#L919-L975)：`LinkRangeAxisOverlay` 纯渲染组件，画两根 0.5pt 竖轴 + 两轴间 0.06 透明度底纹，按 panels 分段、随 `panOffset` 亚像素平移、可只显示部分。
- [KlineChartView.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Chart/KlineChartView.swift#L699-L713)：在装饰 overlay 中渲染 `LinkRangeAxisOverlay`，整层 `allowsHitTesting(false)`。

### 2.4 多周期时间映射

- `KlinePeriod.granularityRank` 与 `KlinePeriod.periodDateRange(_:date:)` 在 [KlineData.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Data/KlineData.swift#L119-L170)：日=当天；周=周一~周日（固定 firstWeekday=2）；月/季/年=整段。
- 已有 `lowerBound`（第一个 date ≥ target）、`containingIndex`（最后一个 date ≤ target，但 target 早于首根时兜底 0）、`nearestIndex`，均在 [LinkedReplaySupport.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Chart/LinkedReplaySupport.swift#L576-L585) 及之后。
- 上述周期口径已有 `PeriodAggregationContractTests` 覆盖，本功能直接复用，不新增一套映射。

### 2.5 手势与视口

- [ChartGestureHandlers.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Chart/ChartGestureHandlers.swift#L14-L315)：单指 `chartDragGesture` 统一处理光标拖动、主图平移、垂直缩放、副图滑动；双指手势在独立 UIKit 层，先于单指判断 `drag.twoFingerActive`。
- `DragState` 在 [ChartGestureSupport.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Chart/ChartGestureSupport.swift#L20-L50)，是引用类型，高频拖动写它不会触发整页重绘。
- 平移只改 `endOffset` / `panOffset`；缩放只改 `visibleCount`；`startIndex` / `endIndex` 由它们派生（KlineChartView.swift 约 409-442 行）。
- 单视图十字光标：`cursorLinkEnabled == false` 时 `renderCursorIndex` 退回本地 `selectedIndex`，点击/拖动/清除全部按单图逻辑执行。这正是新模式要保留的行为。

### 2.6 钻取与训练态

- 钻取快照：`drillInSnapshot`（约 243-246 行）保存 `cursorLinkEnabled` / `edgeAdjust` / `pinEnabled`；`startDrillIn`（约 1597-1617 行）清联动残留；工具栏返回（约 597-610 行）恢复快照。
- 训练态复用同一联动页，仅通过 `trainingMaxDate` 收紧各 tile 的 `endIndex` 上界。新模式无需额外分支，初始范围和拖动都应尊重该上界（拖动候选索引夹在 `startIndex...endIndex` 内即可）。

### 2.7 部署闭环

- Windows 唯一部署命令（前台阻塞，timeout=600000ms）：
  `python c:/Users/sunck/home/projects/ios/TrollRestore/build_and_deploy.py "<提交描述>"`
- 退出码 0 / 6 / 7 均按技能约定处理；禁止手动下载 IPA、手动上传或绕开脚本。

## 3. 关键设计决策

**D1. 范围框不驱动历史复盘/未来淡化。**
新模式的共享状态只有逻辑时间范围，不写 `cursorDate`、不写 `sourceRange`，因此不会触发大周期合成 K 线、未来淡化或 as-of 指标重算。现有「光标联动」的复盘/淡化/范围框机制完整保留、不改动；验收 10.4 按「回归不破坏」验证。理由：需求把新模式的差异限定为「禁止跨视图光标联动 + 范围框可编辑」，且拖动需要逐帧平滑，不能每帧触发重型 as-of 重算。

**D2. 新模式的日期→K 线下标映射按「包含该日期的周期」取整，并在数据边界处夹取。**
- 左端：若某根 K 线的周期覆盖 startDate → 取该根；否则取其后第一根；startDate 早于本视图首根 → 取首根；晚于末根周期 → 隐藏。
- 右端：取最后一根 date ≤ endDate 的 K 线；endDate 晚于本视图末根 → 夹到末根。
- 与旧 `linkRangeIndices` 的区别：旧模式右端超出数据时整框隐藏；新模式初始范围就锚定在最新三根 K 线上，若沿用旧口径，日线等小周期视图（周日尚无数据）会整框消失，违背「所有视图均显示范围框」。该夹取只在新模式生效，旧模式代码不动。

**D3. 边界绘制沿用现有组件语义（K 线中心）。**
`LinkRangeAxisOverlay` 的竖轴位置是 `(index - startIndex + 0.5) * candleSpacing`，所以范围框表示「首根到末根的中心之间」。当某视图的周期很粗、整个选区只覆盖一根 K 线时，两根轴会重合为一条线；这是复用现有组件的自然退化，不另造视觉。

**D4. 拖动只在发起视图当前可见窗口内取 K 线。**
候选索引夹在 `startIndex...endIndex` 与 `0...sortedData.count-1`；左边界不得越过当前映射的右边界，右边界不得越过左边界。不支持拖到屏幕外自动滚动（需求未要求，也避免与主图平移/惯性机制冲突）。

**D5. 与「边」的关系。**
- 开启范围框模式时若 `edgeAdjust == true`，自动关闭「边」（否则 `suppressCrosshair` 会让单视图十字光标失效，与需求七冲突）。
- 开启「边」时若范围框模式开启，自动关闭范围框模式并清空选区，避免两套可拖覆盖层抢手势。

**D6. 钻取单图。**
进入钻取前把 `rangeLinkEnabled` 与 `rangeSelection` 一并存入 `drillInSnapshot` 并清空；返回时恢复。这样不会在钻取单图里残留范围框，也不丢用户原状态。

**D7. 关闭新模式不自动打开光标联动。**
只复位 `rangeLinkEnabled` / `rangeSelection` / 光标；`cursorLinkEnabled` 保持关闭，由用户自行开启。

## 4. 详细改动

### 4.1 KlineDetailView.swift

#### 4.1.1 共享模型

在 `DualLinkSync` 上方新增：

```swift
/// 多周期联动范围框的共享逻辑时间范围（起止日期，YYYYMMDD，含首尾）。
struct LinkedRangeSelection: Equatable {
    var startDate: Int
    var endDate: Int
}
```

在 `DualLinkSync` 内新增：

```swift
/// 多周期联动范围框：所有视图共享同一段逻辑时间范围；nil = 未开启/未初始化。
/// 只有范围框的左右边界由它驱动，主图视口与单视图光标不经过这里。
@Published var rangeSelection: LinkedRangeSelection? = nil
```

#### 4.1.2 新模式状态

在 `cursorLinkEnabled` 附近新增：

```swift
/// 「多周期联动范围框」模式开关：开启后所有视图显示可编辑的共享范围框；
/// 与 cursorLinkEnabled 互斥（两种模式不能同时开启）。
@State private var rangeLinkEnabled = false
```

#### 4.1.3 工具栏按钮

在 `toolbarRow` 的 `if effectiveDual` 分支内、「边」按钮之后、光标联动按钮之前插入新按钮（仅联动多图显示）：

- 图标：`arrow.left.and.right.square`（iOS 15 可用，表示左右边界选择）；
- 尺寸/圆角/背景：与「边」按钮完全一致（`normW × btnH`，`contentShape(Rectangle())`）；
- 颜色：`rangeLinkEnabled ? AppColors.accent : (cursorLinkEnabled ? AppColors.textTertiary.opacity(0.35) : AppColors.textTertiary)`；
- `.disabled(cursorLinkEnabled)`；
- `.accessibilityLabel(rangeLinkEnabled ? "关闭多周期联动范围框" : "开启多周期联动范围框")`；
- `.accessibilityIdentifier("kline.rangeLinkButton")`。

光标联动按钮（`personalhotspot`）同步修改：

- 颜色在 `rangeLinkEnabled` 时用 `AppColors.textTertiary.opacity(0.35)`；
- `.disabled(effectiveDual && rangeLinkEnabled)`；
- action 开头加 `guard !rangeLinkEnabled else { return }`。

#### 4.1.4 开关动作

新增 `toggleRangeLinkMode()`：

```swift
private func toggleRangeLinkMode() {
    guard !cursorLinkEnabled else { return }
    if rangeLinkEnabled {
        rangeLinkEnabled = false
        linkSync.rangeSelection = nil
        cursorClearToken = UUID()          // 清掉新模式期间的单视图光标
    } else {
        edgeAdjust = false                 // 见 D5
        cursorClearToken = UUID()          // 清所有视图原有十字光标
        linkSync.cursorDate = nil          // 清光标联动残留
        linkSync.sourceRange = nil
        linkSync.sourceID = nil
        linkSync.rangeSelection = nil      // 由最右侧视图重新发布初始范围
        rangeLinkEnabled = true
    }
}
```

「边」按钮 action 在 `turningOn` 时追加：

```swift
rangeLinkEnabled = false
linkSync.rangeSelection = nil
```

光标联动按钮的单图→联动分支追加 `rangeLinkEnabled = false`、`linkSync.rangeSelection = nil`；联动内切换开关时因按钮已禁用，不会再进来，但仍加 guard 兜底。

#### 4.1.5 钻取快照

- `drillInSnapshot` 类型扩展为：
  `(cursorLinkEnabled: Bool, edgeAdjust: Bool, pinEnabled: Bool, rangeLinkEnabled: Bool, rangeSelection: LinkedRangeSelection?)`
- `startDrillIn`：先保存上述快照，再 `rangeLinkEnabled = false`、`linkSync.rangeSelection = nil`（与现有清光标残留一起）。
- 工具栏返回恢复快照时，恢复 `rangeLinkEnabled` 与 `rangeSelection`（顺序：先写 selection，再写开关，避免 base tile 的 onChange 误判为「未初始化」而覆盖旧选区）。

#### 4.1.6 tile 透传

`tile(_:)` 签名改为 `tile(_ v: LinkedViewConfig, isRangeBaseTile: Bool)`，在 `dualLinkArea` 的 `ForEach(Array(views.enumerated()), ...)` 中按 `i == views.count - 1` 传入。**不要在 `tile(v)` 内部再读 `linkedViews`**：body 期重复调用 `configs(for:nameHint:)` 有触发「Modifying state during view update」的风险（`isDetailViewLoaded` 注释已有同类告警），直接用 `dualLinkArea` 已取到的 `views` 数组判断最右格。

`LinkedKlineTile` 构造参数增加：

```swift
rangeLinkEnabled: rangeLinkEnabled,
isRangeBaseTile: isRangeBaseTile,
```

### 4.2 LinkedKlineTile.swift

- 新增两个属性（带默认值，避免影响其它潜在调用形态）：

```swift
/// 多周期联动范围框模式总开关
var rangeLinkEnabled: Bool = false
/// 是否最右侧视图（初始范围基准视图）
var isRangeBaseTile: Bool = false
```

- `kline(series:)` 构造 `KlineChartView` 时透传这两个参数。

### 4.3 KlineChartView.swift

#### 4.3.1 新属性

- struct 属性区新增：

```swift
/// 多周期联动范围框模式：本视图是否显示/编辑共享范围框
let rangeLinkEnabled: Bool
/// 是否最右侧视图：负责在模式开启且选区为空时发布初始范围（最右三根）
let isRangeBaseTile: Bool
```

- init 末尾新增同名参数，默认 `false`，赋给属性。所有既有调用点无需改动。

#### 4.3.2 范围框渲染

- 新增计算属性（放 `linkRangeIndices` 附近或 KlineChartView 的可见窗口区）：

```swift
var activeRangeIndices: (left: Int, right: Int)? {
    rangeLinkEnabled ? editableRangeIndices : linkRangeIndices
}
```

- 把 body overlay 中现有的 `if let rg = linkRangeIndices` 改成 `if let rg = activeRangeIndices`，其余 `LinkRangeAxisOverlay(...)` 参数与 `.equatable()` 不变。
- 因为 `cursorLinkEnabled == false`，`linkRangeIndices` 在范围框模式下恒为 nil，不会两种框同时出现。

#### 4.3.3 初始范围与状态复位

- 在现有 `.onAppear` 末尾追加 `publishInitialLinkedRangeIfNeeded()`。
- 新增：

```swift
.onChange(of: rangeLinkEnabled) { on in
    if on {
        publishInitialLinkedRangeIfNeeded()
    } else {
        // 模式关闭：清掉可能残留的拖拽 latch（选区由外层清）
        drag.rangeDragDecided = false
        drag.rangeDragEdge = nil
        drag.rangeDragActive = false
    }
}
.onChange(of: isRangeBaseTile) { _ in
    publishInitialLinkedRangeIfNeeded()
}
```

> iOS 15 的 `onChange` 使用现有代码同款单参数闭包签名。

### 4.4 LinkedReplaySupport.swift（KlineChartView extension）

#### 4.4.1 初始范围发布

```swift
/// 模式开启且共享选区为空时，由最右侧视图用「当前屏幕最右三根 K 线」发布初始范围。
/// 只在 isRangeBaseTile 生效；其他视图即使先出现也不会抢发。
func publishInitialLinkedRangeIfNeeded() {
    guard rangeLinkEnabled, isRangeBaseTile,
          linkSync.rangeSelection == nil,
          !sortedData.isEmpty else { return }
    let right = min(endIndex, sortedData.count - 1)
    let left = max(0, right - 2)
    let start = KlinePeriod.periodDateRange(period, date: sortedData[left].date).0
    let end = KlinePeriod.periodDateRange(period, date: sortedData[right].date).1
    linkSync.rangeSelection = LinkedRangeSelection(startDate: start, endDate: end)
}
```

说明：`endIndex` 已包含训练态/当前视口的右缘语义；即使 tile 初始 `visibleCount` 尚未从持久化恢复，`endOffset == 0` 时 `endIndex` 仍是当前窗口最右一根，符合「当前屏幕最右侧三根」。

#### 4.4.2 日期 → 本视图下标映射

```swift
/// 新模式的共享逻辑范围 → 本视图要框的左右 K 线下标（按日期映射，绝不按索引换算）。
var editableRangeIndices: (left: Int, right: Int)? {
    guard rangeLinkEnabled, let sel = linkSync.rangeSelection,
          !sortedData.isEmpty else { return nil }
    guard let right = lastBarIndex(atOrBefore: sel.endDate),
          let left = rangeLeftIndex(for: sel.startDate),
          right >= left else { return nil }
    return (left, right)
}

/// 左端：优先取「周期覆盖 startDate」的那根；否则取其后第一根；
/// startDate 早于本视图首根 → 夹到首根；晚于末根周期 → nil（无重叠）。
private func rangeLeftIndex(for date: Int) -> Int? {
    guard !sortedData.isEmpty else { return nil }
    if date < sortedData[0].date { return 0 }
    guard let ub = lastBarIndex(atOrBefore: date) else { return nil }
    let (_, e) = KlinePeriod.periodDateRange(period, date: sortedData[ub].date)
    if e >= date { return ub }
    return lowerBound(date)   // 日期落在 K 线间隙：取其后第一根；超出末根时返回 nil
}

/// 最后一个 date ≤ target 的下标；target 早于首根返回 nil。
private func lastBarIndex(atOrBefore target: Int) -> Int? {
    guard !sortedData.isEmpty, target >= sortedData[0].date else { return nil }
    var lo = 0, hi = sortedData.count - 1, ans = 0
    while lo <= hi {
        let mid = (lo + hi) / 2
        if sortedData[mid].date <= target { ans = mid; lo = mid + 1 }
        else { hi = mid - 1 }
    }
    return ans
}
```

右端直接复用 `lastBarIndex(atOrBefore: sel.endDate)`：
- 日线 endDate 是周日 → 取周五（每周最后一个交易日）；
- 周线 endDate 落在某周内 → 取该周；
- 月/季/年线 → 取包含该日期的粗周期；
- endDate 超过本视图最新数据 → 夹到最新一根（D2）。

#### 4.4.3 命中测试与拖动更新

```swift
/// 手指起点是否落在某根可见范围框竖轴的容差内；返回命中的边界。
func linkedRangeEdge(atX x: CGFloat, startIndex: Int,
                     candleSpacing: CGFloat, panOffset: CGFloat) -> RangeDragEdge? {
    guard let rg = editableRangeIndices else { return nil }
    let xl = (CGFloat(rg.left - startIndex) + 0.5) * candleSpacing + panOffset
    let xr = (CGFloat(rg.right - startIndex) + 0.5) * candleSpacing + panOffset
    let tol = max(6, min(12, candleSpacing * 0.6))
    let dl = abs(x - xl), dr = abs(x - xr)
    guard min(dl, dr) <= tol else { return nil }
    return dl <= dr ? .left : .right
}

/// 拖动一侧边界：把该边界改成本视图当前手指所在 K 线对应的周期起/止日期，发布到共享对象。
/// 另一侧日期完全不动；其他视图通过 editableRangeIndices 实时重映射。
func dragLinkedRange(edge: RangeDragEdge, toX x: CGFloat,
                     startIndex: Int, candleSpacing: CGFloat) {
    guard rangeLinkEnabled, var sel = linkSync.rangeSelection,
          let rg = editableRangeIndices, !sortedData.isEmpty else { return }
    var idx = startIndex + Int((x / candleSpacing).rounded(.down))
    idx = min(max(idx, startIndex), endIndex)
    idx = min(max(idx, 0), sortedData.count - 1)
    switch edge {
    case .left:  idx = min(idx, rg.right)
    case .right: idx = max(idx, rg.left)
    }
    let (s, e) = KlinePeriod.periodDateRange(period, date: sortedData[idx].date)
    switch edge {
    case .left:  sel.startDate = s
    case .right: sel.endDate = e
    }
    if sel != linkSync.rangeSelection { linkSync.rangeSelection = sel }
}
```

### 4.5 手势接入

#### 4.5.1 DragState 新增字段（ChartGestureSupport.swift）

```swift
/// 本次单指手势是否已判定过「起点是否命中范围框竖轴」
var rangeDragDecided = false
/// 命中的范围框边界；nil = 本次手势不是范围框编辑
var rangeDragEdge: RangeDragEdge? = nil
/// 命中后是否已超过最小位移（避免轻点竖轴误改范围）
var rangeDragActive = false
```

并新增：

```swift
enum RangeDragEdge { case left, right }
```

#### 4.5.2 onChanged 分支（ChartGestureHandlers.swift）

插入位置：双指守卫、面板起点守卫之后，`isLinkedFrozenView` / 第二光标分支之前。

```swift
if rangeLinkEnabled {
    if !drag.rangeDragDecided {
        drag.rangeDragDecided = true
        drag.rangeDragEdge = linkedRangeEdge(atX: value.startLocation.x,
                                             startIndex: startIndex,
                                             candleSpacing: candleSpacing,
                                             panOffset: panOffset)
    }
    if let edge = drag.rangeDragEdge {
        drag.isDragging = true
        if abs(value.translation.width) >= 3 || abs(value.translation.height) >= 3 {
            drag.rangeDragActive = true
        }
        if drag.rangeDragActive {
            dragLinkedRange(edge: edge, toX: value.location.x,
                            startIndex: startIndex, candleSpacing: candleSpacing)
        }
        return   // 不进入光标/平移/缩放/副图滑动任何分支
    }
}
```

要求：
- 命中后每一帧都直接 return，因此范围框拖动绝不触发主图平移、光标拖动、惯性、副图切换；
- 3pt 阈值保证轻点竖轴不改范围；
- 每帧只改共享日期并让 SwiftUI 重绘 overlay，`MainChartCanvas` 有 `.equatable()`，不会重画 K 线。

#### 4.5.3 onEnded 收尾

在 `onEnded` 最开头（早于 `wasPan` / 惯性判定 / 一切提前 return）：

```swift
let wasRangeDrag = drag.rangeDragEdge != nil
drag.rangeDragDecided = false
drag.rangeDragEdge = nil
drag.rangeDragActive = false
if wasRangeDrag {
    // 与既有收尾保持同一口径，只是不做惯性/重算：范围框拖动没有改变视口
    drag.isDragging = false
    drag.cursorDragging = false
    drag.secondCursorDragging = false
    drag.dragMode = .none
    drag.lastPanWidth = 0
    drag.lastPanHeight = 0
    drag.beginLogged = false
    drag.twoFingerActive = false
    linkUserDragging = false
    panOffset = 0
    return
}
```

保证既不会把范围框拖动当成轻点去清除/创建光标，也不会触发惯性，同时不会把 `beginLogged` 等手势过程状态带进下一次手势。

### 4.6 不改动的部分

- `publishLinkCursor` / `applyLinkCursor` / `linkRangeIndices` / 复盘合成 / 未来淡化 / as-of 指标：全部原样保留。
- `cursorLinkEnabled` 的所有既有含义与手势分流：不改。
- 主图平移/缩放/惯性、副图滑动、双指手势：只在 `rangeLinkEnabled` 且起点命中竖轴时被让路，其余路径不变。

## 5. 多周期映射示例（验收口径）

默认双视图：左日线、右周线，最新周为第 W3 周。

1. 开启模式：右周线发布 `(W1 周一, W3 周日)`。
2. 右周线：左轴在第 W1 根周 K 中心，右轴在第 W3 根周 K 中心。
3. 左日线：左端 → 第一根 date ≥ W1 周一的日 K（周一/节后首日）；右端 → 最后一根 date ≤ W3 周日的日 K（周五/最新交易日）。框住三周的全部交易日。
4. 在左日线把左轴拖到 W2 周三：发布 startDate = 周三；右周线左轴自动落到「包含周三的那根周 K」（W2），右轴保持 W3 不动。
5. 在右周线把右轴拖到 W2：发布 endDate = W2 周日；左日线右轴落到 W2 最后一个交易日，左轴保持不动。
6. 月线/季线视图：分别取「包含 startDate / endDate 的月/季 K」，两轴可能重合为一根（D3）。

## 6. 分阶段实施与真机验收

### 阶段 A：模式入口 + 共享选区 + 初始范围 + 静态范围框

改动：4.1（模型/状态/按钮/初始发布接线）、4.2、4.3、4.4.1、4.4.2，以及 4.3.2 的静态渲染。
验收：开启后所有视图出现同一时间段的框；最右视图是最右三根；其他视图按日期映射；关闭后全部清除；与光标联动按钮互斥。
构建：执行 Windows 闭环命令，真机验收后再进入阶段 B。

### 阶段 B：可编辑双边界 + 双向同步 + 清理

改动：4.5、4.4.3，以及 4.1.4 的关闭清理、4.1.5 的钻取快照。
验收：任意视图拖任意一侧；另一侧不动；所有视图实时同步；主图平移不改变选区；框出屏隐藏/回屏恢复；单视图十字光标正常且不联动；关闭无残留。
构建：再次执行闭环命令并真机验收。

提交描述建议：
- 阶段 A：`feat(linked-range): 联动多图新增多周期范围框模式入口与初始范围`
- 阶段 B：`feat(linked-range): 范围框双边界可编辑并跨视图双向同步`

## 7. 验收清单（对应需求第十节）

### 10.1 模式开启及互斥
- [ ] 光标联动关闭时，可开启范围框模式，按钮高亮。
- [ ] 光标联动开启时，范围框按钮变灰不可点。
- [ ] 范围框模式开启时，光标联动按钮变灰不可点。
- [ ] 关闭范围框模式后，光标联动按钮恢复可点，且不自动开启。
- [ ] 两种模式不可能同时处于开启状态。

### 10.2 初始范围框
- [ ] 开启后所有 tile 均显示范围框。
- [ ] 最右侧视图框住当前屏幕最右三根 K 线。
- [ ] 左侧小周期视图按实际交易日映射（周→日框住整周交易日）。
- [ ] 不同周期框住同一逻辑日期区间；数据边界处按 D2 夹取。

### 10.3 范围框拖拽
- [ ] 左右竖线都能独立拖动。
- [ ] 拖一侧时另一侧完全不动。
- [ ] 拖左边界，所有视图左边界同步；右边界不动。
- [ ] 拖右边界，所有视图右边界同步；左边界不动。
- [ ] 从任意视图发起均可（左/右/中间视图）。
- [ ] 映射结果符合 `periodDateRange` 的周一起点/月末/季末口径。
- [ ] 拖动过程逐帧连续更新，无松手才更新。

### 10.4 多周期渲染回归
- [ ] 光标联动开启时，大周期复盘合成、未来淡化、as-of 指标仍正常（未被本功能修改）。
- [ ] 小周期双竖轴范围框（旧）仍正常。
- [ ] 指标曲线与 K 线保持一致。
- [ ] 新模式期间不出现合成 K 线 / 未来淡化（D1）。

### 10.5 主图拖动
- [ ] 各视图主图仍可独立左右拖动/缩放。
- [ ] 拖动一个视图的主图，其他视图视口不动。
- [ ] 拖动主图不改变共享选区，范围框随数据移动。
- [ ] 部分出屏只显示可见部分；完全出屏隐藏；回屏自动恢复。
- [ ] 范围框拖动不会触发主图平移。

### 10.6 十字光标
- [ ] 每个视图可独立点出/拖动/清除十字光标。
- [ ] 光标只在当前视图显示，其他视图无跟随光标。
- [ ] 光标操作不改变共享选区、不影响其他视图视口。
- [ ] 双指缩放仍会按既有行为清除本视图光标。

### 10.7 模式关闭
- [ ] 所有范围框消失。
- [ ] `rangeSelection` / 拖拽 latch 全部清空。
- [ ] 光标联动按钮恢复可用。
- [ ] 原有多图布局、指标、缩放、副图滑动均正常。
- [ ] 钻取单图往返后状态正确（D6）。

## 8. 风险与注意事项

1. **初始范围依赖最右 tile 已创建 KlineChartView**：tile 加载中（转圈）时 KlineChartView 尚未出现，范围框会晚于数据就绪出现；其 `onAppear` 会补发初始范围，属预期。
2. **粗周期视图可能两轴重合**（D3）：复用组件的既有几何语义，不额外美化。
3. **拖动夹在可见窗口内**（D4）：用户需先平移到目标区域再拖边界；不会触发自动滚动。
4. **范围框与「边」互斥**（D5）：开启其一自动关闭另一，避免 `suppressCrosshair` 与可拖竖轴冲突。
5. **部署脚本默认 `git add -A`**：仓库当前有一个未跟踪文档 `.trae/documents/Kline-前复权数据云端补缺口方案.md`，闭环部署时会一并提交；如需排除，执行阶段先用 `--files` 指定本功能文件（脚本支持），或先与用户确认。
6. **无本地 Xcode**：只能通过 Windows 闭环云端构建验证编译；失败时读取 `c:/Users/sunck/home/projects/ios/build_logs` 的日志修正。

## 9. Critical Files

- [KlineDetailView.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Chart/KlineDetailView.swift) — 共享选区模型、模式开关、工具栏按钮、互斥、钻取快照、tile 透传。
- [LinkedKlineTile.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Chart/LinkedKlineTile.swift) — 两个新参数透传。
- [KlineChartView.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Chart/KlineChartView.swift) — 新属性、overlay 渲染切换、初始发布/模式复位钩子。
- [LinkedReplaySupport.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Chart/LinkedReplaySupport.swift) — 日期映射、初始发布、命中测试、边界拖动更新。
- [ChartGestureHandlers.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Chart/ChartGestureHandlers.swift) — 单指手势中的范围框分支与 onEnded 收尾。
- [ChartGestureSupport.swift](file:///c:/Users/sunck/home/projects/ios/Kline/Kline/Chart/ChartGestureSupport.swift) — `RangeDragEdge` 与 DragState 字段。
