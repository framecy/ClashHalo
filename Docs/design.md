# ClashHalo Design System (Quiet Precision · v3)

工程级 UI 规范。实现真相源是 `Sources/UI/DesignTokens.swift` 与共享组件（`PageToolbar` / `Card` / `ContentUnavailable` / `dsCardChrome` / `dsInsetChrome` / `dsOverlayChrome` / `dsTableSurface` / `dsPageScrollInsets` / `SidebarStatusRow`）。高保真可交互验收原型：`preview.html`（仓库根目录，浏览器直接打开，含 10 个一级页面、设计规范页与关键交互演示，全部为 Mock 数据）。

- **目标平台**：macOS 14+ 原生 SwiftUI，现代 macOS 工具型密度，支持 Light / Dark 跟随系统（禁止页面级 `preferredColorScheme`）。
- **设计主张 — Quiet Precision（Claude 纸感温度 + Cursor 工程精度）**：暖石纸感壳层 + 墨色高对比 CTA（`ink`）+ 中性选中胶囊（`segSelected`）。品牌紫（Medium Purple U，`#65428A`）退居点睛色：焦点环、当前生效描边、轻量状态徽标与 TUN 专属状态，不做主 CTA 底色、不铺满业务开关。
- **已废弃的旧样式**：L0–L3 数字层级编号、`cardBg` 主名（仅保留兼容别名）、常驻第二筛选横条（`PageFilterStrip` 已删除）、实心品牌紫主按钮/侧栏胶囊/分段器、亮色 `chromeBg` 横带、卡内白套白，以及原生窗口顶部的「ClashHalo」名称横带。

---

## 1. 产品气质与信息优先级

ClashHalo 是**网络运维工具**。先让人看懂「现在通没通、卡在哪、我这一下点下去会发生什么」，再谈装饰。

| 要 | 不要 |
|---|---|
| 明度单调递进的安静画布 | 深侧栏 → 灰画布 → 白卡 → 浅白输入框的来回跳色 |
| 只有「正在点击的动作」最醒目 | 满屏实心紫按钮、大紫侧栏胶囊、大阴影白块 |
| 卡内用浅井分区、浮层用材质抬升 | 白卡里面再叠白卡（white-on-white） |
| 一句话说清后果的确认与反馈 | 只弹 toast 解释 busy、把内核英文报错直接甩给用户 |

信息层级：系统/内核可用状态 → 当前页任务（标题与唯一主 CTA）→ 数据面（表格、拓扑、配置卡）→ 辅助说明与次级操作。

---

## 2. 表面层级（Surface Contract · 唯一主名）

### 2.1 一条公理

> 表面色只表达**相对所在容器的关系**，不表达「全局第几层」。业务代码只认主名 `surfaceBg` / `insetBg` / `controlBg` / `overlayBg` / `windowBg` / `sidebarBg`。

- **外壳与画布**：侧栏 `sidebarBg` 始终比画布 `windowBg` 暗半档（Light 与 Dark 方向一致）；一级顶栏 `chromeBg` 与画布同色（`chromeBg == windowBg`），只用底部 1pt `separator` 分界，严禁再出现比卡片还白的顶栏。
- **抬升面 `surfaceBg`**：卡片、表格容器、设置弹窗面板、拓扑节点图形块一律用 `surfaceBg`，比画布亮一档。**旧名 `cardBg` 已降级为 `static let cardBg = surfaceBg` 的兼容别名，业务代码一律禁止引用（门禁硬拦，零文件豁免）**。
- **浅井 `insetBg`**：卡片内部的分组块、折叠行、预览区、只读代码摘录、订阅策略组多选清单用 `insetBg`（比白卡暗一点、但不深到像输入框）。
- **输入井 `controlBg`**：输入框、下拉选择器、分段器轨道、可编辑 YAML 编辑器用 `controlBg`。Light 下同时比 `windowBg` 和 `surfaceBg` 都暗一档，读作「内凹槽」；Dark 下用 `#2D2D2B`（比卡片 `#212121` 亮一档）并配 `controlBorder` 描边。**不变量：`controlBg` 绝不等于 `surfaceBg` 或 `windowBg`。**
- **动作与输入分离**：按钮是「把手」，不是「凹槽」。次要按钮 `.dsButton(.secondary)` 用 `surfaceBg` + `controlBorder` 细描边，与输入框的 `controlBg` 井色明确区分。
- **浮层 `overlayBg`**：Toast、图表 hover 提示、popover 列表、命令面板、拓扑角标一律用 `overlayBg`（或 `dsOverlayChrome()`）。

### 2.2 色板（Light / Dark 标定值 · Quiet Precision 标定）

| 角色 | 唯一主名 Token | Light | Dark | 相对关系与气质 |
|---|---|---|---|---|
| 侧栏外壳 | `DS.Palette.sidebarBg` | `#EAE9E4` | `#131313` | 暖石米灰，恒比画布深半档 |
| 画布 / 一级顶栏 | `DS.Palette.windowBg` / `chromeBg` | `#F4F3F0` | `#191919` | 温润暖纸色；顶栏与画布完全同色 |
| 抬升面 | **`DS.Palette.surfaceBg`** | `#FFFFFF` | `#212121` | 干净白卡浮在暖纸上，仅靠 6% 发丝边 + 极弱暖影（`cardBg` 仅为兼容别名，禁用） |
| 卡内浅井 | `DS.Palette.insetBg` | `#F6F5F2` | `#1B1B1B` | 卡内信息分组，不与输入框混淆 |
| 输入井 | `DS.Palette.controlBg` | `#EEEDE8` | `#2D2D2B` | 温润内凹色，聚焦时 `accent` 外发光环 |
| 墨色主 CTA / 通用开关 | `DS.Palette.ink` / `onInk` | `#1F1F1D` / `#FFFFFF` | `#F2F1EC` / `#1F1F1D` | 近黑墨底白字（Dark 为象牙白底墨字） |
| 中性选中胶囊 | `DS.Palette.segSelected` | `#FFFFFF` | `#3A3936` | 分段器与侧栏/设置左导航选中 |
| 浮层 | `DS.Palette.overlayBg` | `#FFFFFF` @ 0.96 | `#2A2A28` @ 0.96 | 配 `dsOverlayChrome()` 柔阴影 |

### 2.3 放置矩阵（强制）

| 位置 | 用什么 | 禁止 |
|---|---|---|
| `PageToolbar` 一级顶栏 | `chromeBg` + 通栏 1pt `separator` | 近白顶栏、自绘不同色顶栏、原生「ClashHalo」标题横带 |
| 页面网格上的兄弟卡 | `Card` 或 `dsCardChrome()`（内部 `surfaceBg` 填充 + 圆角 10） | 手写 `.background(surfaceBg)`、用 `dsInsetChrome` 冒充卡片 |
| `List` / `Table` 数据面 | 统一 `.dsTableSurface()`（`surfaceBg` 圆角容器，水平 20 / 顶 16 / 底 20） | 裸用 `List`/`Table` 自带底色直接撞画布 |
| 卡片内分组 / 折叠行 / 只读预览 / 多选清单 / 配置诊断摘录 | `dsInsetChrome()`（或 `dsControlChrome` 兼容别名）、`insetBg` 底、`NestedControlSurface`（柔和 0.28–0.35 描边） | `surfaceBg` / `cardBg` 底（白套白）；把只读分组填成 `controlBg` 冒充输入框 |
| 输入框 / `DSMenuPicker` / `DSSegmentedControl` 轨道 / 可编辑 YAML `TextEditor` | `controlBg` 底 + `controlBorder` | 用 `surfaceBg` 做输入框填充 |
| 次要按钮 `.dsButton()` | `surfaceBg` + `controlBorder`（圆角 6，高 32） | 用 `controlBg` 做按钮填充 |
| 图表 hover 提示 / Toast / popover / 命令面板 / 拓扑角标 | `overlayBg` 或 `dsOverlayChrome()` | 拿 `surfaceBg` 当半透明浮层底 |
| 拓扑画布里的「节点图形块」 | **`DS.Palette.surfaceBg`**（不再豁免 `cardBg` 旧名） | `cardBg` 旧名 |
| 特权预授权独立面板（`PrivilegedPrompt`） | `.background(DS.Palette.surfaceBg)`（不透明安全面板，原生窗口圆角裁切） | 半透明白底浮层、`cardBg` 旧名 |
| 二维码底（`QRShareSheet`） | 保留纯白 `Color.white`（保证扫码对比度）+ 圆角 `control` + `border` 外框 | 无边裸贴画布 |

---

## 3. 颜色与数据色

1. 所有颜色走 `DS.Palette.*`，禁止 raw RGB / `.red` / `.green`。
2. 品牌色家族退居点睛：`accent` 只用于聚焦外发光环、当前生效描边、链接与强调图形；`accentSoft` 用于轻量徽标底，`accentStrong` 用于徽标文字。
   - **选中态中性化**：分段器选中 = `segSelected` 白胶囊 + 接触微影 + primary 字；侧栏选中 = segSelected 石墨底 + primary 半粗字。位置指针不抢品牌动作的颜色。
   - **主按钮墨色契约**：`.dsButton(.prominent)` 一律用 `DS.Palette.ink` 底 + onInk 字（Light 近黑白字，Dark 暖白墨字），不再用 accent 实心紫。
3. 数据可视化色独立于品牌色：下载/代理 `download`（绿 `#16B372`）、上传 `upload`（红 `#E04545`）、直连 `info`（蓝 `#007AFF`）、未归属 `roleOther` 灰；正文色一律用 `downloadText` / `uploadText` / `errorText` 等 `*Text` 变体。
4. 状态图形用 `ok` / `warn` / `error` / `info`；状态文字用 `okText` / `warnText` / `infoText` / `errorText`。
5. 中性叠色：`track`（进度/热力格底，primary 6%）、`fillFaint`（极弱行底 4%）、`fill`（行 hover 7%）、`hairline`（8%）。

---

## 4. 字阶 · 间距 · 圆角

- **字阶**：`dsPageTitle` 20 Semibold（收紧字距）· dsSection 17 Semibold · dsCardLabel 13 Semibold · dsBody 12 · dsMono 12 等宽（域名/IP/代码）· `dsStatValue` 22 Semibold 常规无衬线 + 等宽数字 · dsCaption 11。
  - 卡片标题（`Card`）统一为 `icon`（13pt 单色 secondary）+ 标题 `dsCardLabel`（13 Semibold primary）；旧版 `dsBodyBold` + 全 secondary 字色把标题压得和注释一样灰，已推翻。
- **间距（8pt 基准网格，允许 4 细分）**：`xs=4 · s=8 · m=12 · l=16 · xl=20 · xxl=24 · xxxl=32`。卡片内边距统一 `l=16`，卡片间距 `l=16`，页面左右 inset `DS.Layout.pageContentInset = 20`（与侧栏头、顶栏同源）。
- **圆角（嵌套递减，不跳级）**：`bar=3`（热力格/细条）→ `control=6`（所有按钮、输入框、下拉框、分段器、卡内子表面）→ `card=10`（顶层兄弟卡片/表格容器）→ `panel=12`（独立浮层面板/授权弹窗）。禁止卡内再出现 `card=10`。

---

## 5. 共享组件契约

### 5.1 Shell 与 `PageToolbar`

#### 窗口顶部样式（hiddenTitleBar）

主窗口使用 `.windowStyle(.hiddenTitleBar)`（`ClashHaloApp.swift`）+ `window.titleVisibility = .hidden`（`MainWindowCloseGuard` 兜底），**彻底去掉原生窗口标题横带（不再出现只写「ClashHalo」的白色横条）**。保留原生红黄绿交通灯与系统侧栏收起按钮；自绘 `appHeader`（56pt）与 `PageToolbar`（56pt）在其下方自然衔接且底部分割线对齐。


- `NavigationSplitView` + 自绘侧栏；侧栏头 `controlHeight`(32) icon + 名称 + 版本，高 `chromeHeight` = `12 + 32 + 12 = 56`，与右侧 `PageToolbar` 底部分割线像素级对齐。
- `PageToolbar` 是全站唯一一级顶栏：`title`（可选）→ `leading`（分段器/搜索）→ `Spacer` → `actions`（右对齐按钮组）。高 56、`chromeBg` 底、底部通栏 `separator`。所有标准控件高 32、圆角 6。
- **一级页顶栏高度锁死契约**：10 个一级页面全部传非空 `title`（仪表盘用 `greeting()` 问候语，其余 9 页用页面名：代理节点、配置、订阅、规则、连接、日志、网络、网络拓扑、设置），高 `chromeHeight = 56` 且不写 `padding(.vertical:)`（由 `.frame(height: 56)` 锁死 + `.clipped()` 防溢出）。`actions` 与 `leading` 内控件使用 32pt 固定高或 `fixedSize()`，裸 `Text` 计数设 `.frame(height: DS.Layout.controlHeight)` 对齐基线。
- **单一顶栏公理（第一性原理）**：每个一级页面从窗口内容顶边往下**只有一条** 56 + 1pt 分割线 = **57pt** 的顶栏，**彻底禁止在顶栏下方常驻第二条筛选/操作 chrome 横条**（原 `PageFilterStrip` 已废止删除）。原因：筛选条与顶栏同色、只隔一条浅线，视觉上是同一个顶栏，常驻 49pt 第二横条会让规则/连接页的「顶栏」变成 106pt，而代理/仪表盘只有 57pt。
  - 高频筛选（如规则的类型/动作、代理的过滤/排序、连接的协议）直接放进 `PageToolbar` 的 `leading`（与搜索框并排，全站同一位置语法）。
  - 低频或高级筛选（如连接的 来源/类别/策略组/进程、规则的 仅启用/按类型分组）收进顶栏右侧的 **「筛选 N / 视图 N」按钮 Popover**（`activeFilterCount` 徽标显示生效筛选数）。
  - 二级条件动作（如网络页 DNS 的刷新/清空缓存）放 `PageToolbar` 的 `actions`，禁止按 tab 动态增删整行横条。
  - `PageToolbar` 实测最小理想宽度必须 ≤ `880pt`（保证默认窗口 1180 在侧栏拉满至 280pt 时主区 900pt 仍不裁切右侧按钮；实测目标 57.0pt 高）。
- **首行内容顶距统一契约**：全站一级页面的首行内容顶边统一为 `57 + 16 = 73pt`（`.padding(.top, DS.Spacing.l)`）。日志通栏流用 `s = 8` 紧凑顶距；规则页「待应用更改」横幅作为圆角 `control` 状态卡内嵌在内容流里（顶距 `l = 16`）。
- **侧栏与内嵌左导航同构契约**：主侧栏与设置页 `GeneralPage` 左侧分区导航共用同一组行几何——行内左右 `s = 8`、上下 `s = 8`（配合 `lg = 20` 图标槽，行高固定 36pt）、图标字号 `md`、图标与文字间距 `s = 8`、行间距 `DS.Layout.navRowSpacing = 2`（禁止魔法数 `3` 或 `m=12` 行内边距）、外层水平内边距与 `pageContentInset` 同源。

### 5.2 `Card` 与卡片头

```
┌─ dsCardChrome (r=10, surfaceBg, border) ───────────────┐
│ [icon 13 secondary] 标题 dsCardLabel primary    动作区 │
│ ───────────────────────────────────────────────────── │
│ 内容（直接放指标/图/表，或 insetBg 浅井块）             │
└────────────────────────────────────────────────────────┘
```

- 兄弟卡一律 `dsCardChrome()`；紧凑指标卡（`BarStat` / `MiniStat`）与图表大卡同半径 10，但高度可收敛（`statHeight = 64`）。

### 5.3 按钮与禁用态

- `.dsButton()` 变体：`.secondary`（默认，白底细边）、`.prominent`（实心 `accent` 白字，**每个工具栏最多一个主 CTA**）、`.warning`（`warn.opacity(0.22)` 底 + `warnText` 字）、`.destructive`（`error` 底白字实心红，**仅用于确认弹窗内的最终不可逆按钮**，例如「清空全部」确认弹窗里的最终按钮；普通列表里的清理/重置动作用 `.secondary` + 确认弹窗，不在工具栏摆一排红按钮）、`.plain`（纯文字链接色）。
- 所有用户触发的长耗时内核操作走 `withEngineBusy` / `engine.isBusy` 串行化：busy 时开关/提交按钮 `disabled` 并在原位显示 `dsMiniProgress()` 或 `controlSize(.small)` spinner + 当前正在做什么的文案（如「正在切换配置…」「正在开启 TUN…」）。**只靠 toast 解释 busy 视为缺陷**。

### 5.4 表单与校验（Sheet 弹窗）

- 弹窗表单：标签在上（`dsBodyMedium`），控件整行宽（高 32、圆角 6、`controlBg` 底）；不同组之间间距 `l=16`，标签与控件之间 `xs/s`。不用原生 `Form`。
- 设置页表单行：左 label `dsBody`，右控件列宽 `fieldTrailing = 160`。
- **三行固定占位防跳动**：失效提示紧贴控件下方（`dsCaption` + `warnText`）；底部错误行固定占位 `Text(errorMessage ?? " ")`（`dsBody` + `errorText`）；输入过程中只清错不报错。
- **已失效原值必须可见**：`DSMenuPicker` 找不到匹配项时保留显示原值并标「（已失效）」，同时下方给出中文指引（「目标「X」在当前配置里已不存在，请重新选择」）。
- 带初值的弹窗一律 `.sheet(item:)`，快照数据（`knownTargets` 等）放进 target 结构体，不进 `body` 现算。

### 5.5 开关与徽章

- 开关唯一实现 `DSCompactSwitch`（32×18，滑块 14、内缩 2）；开态色：普通业务开关默认墨色 `ink`，系统代理显式传 `ok`、TUN 显式传 `accent`；关态轨道 `secondary.opacity(0.22)`。busy 时 disabled 且透明度 0.55。
- 计数/状态徽章：`Capsule` 或圆角 6 小标签，`tint.opacity(0.12–0.14)` 浅底 + `*Text` 深字，禁止大面积实心高饱和色块当普通标签。

### 5.6 五态契约（Empty / Loading / Error / Disabled / Success）

每个页面和数据卡必须明确五态，禁止「无数据 = 永远显示暂无活跃数据」与「加载中 = 显示 0」混淆：

| 态 | 表现 |
|---|---|
| 空状态 Empty | `ContentUnavailable` 居中弱图标 + 一句话原因 + **一个直接可做的下一步按钮**（如「尚未接入任何节点 → 导入订阅」）；如确实无引导必要才用纯文案「暂无活跃数据」。 |
| 加载中 Loading | 首屏骨架条（`insetBg` 呼吸块）或居中原位 Progress；指标数字不闪 0。后台静默轮询保留旧数据，不清空列表。 |
| 出错 Error | 页内横幅（浅 `error.opacity(0.10)` 底 + 中文人话原因 + 影响范围说明 + 「重试」按钮）。区分**数据过期（stale）**与**完全无数据**：有旧数据时顶部标「上次更新于 HH:mm:ss · 连接中断」，不抹掉旧数据。 |
| 禁用 Disabled | 控件 `opacity 0.45`（开关 0.55）+ `disabled`；成组禁用时在附近给一行 `dsCaption` 说明原因（如「内核未连接，开启系统代理不可用」）。 |
| 成功 Success | 全局唯一 Toast（底部居中 `ultraThinMaterial` capsule + 6pt `kind` 色点），文案与动作动词一致（「已保存并应用配置」「已切换到 香港 03」）；同时原地状态立即反映结果。 |

---



### 5.6.1 开关开态色与分段器宽度补充契约（实机核验修订）

- 普通业务开关（规则启用、监听启用、偏好开关）唯一组件仍是 `DSCompactSwitch`（32×18），默认开态色已改为 **墨色 `DS.Palette.ink`**（避免列表一屏 20 颗浓紫开关）。只有具有全局语义的开关显式传色：侧栏系统代理 `onColor: .ok`、TUN 模式（侧栏与网络 TUN 设置项）`onColor: .accent`。
- 顶栏 `leading` 内的 `DSSegmentedControl` **必须显式给定 `.frame(width:)` 紧凑宽度**（例如网络页 5 段固定 440pt、连接页 3 段 216pt），禁止不写宽度让分段器吃满 `Spacer` 拉成 900pt 巨型横条。
- `DSMenuPicker` 固定宽度必须按中文文案实测容纳（「全部协议」+ 上下箭头需 ≥112pt，连接页协议下拉定为 118pt），禁止截断成「全部…」。
- 拓扑/分组的嵌套表面 `NestedControlSurface` 使用 `insetBg` 底 + 柔和角色描边（不透明度 0.28–0.35，线宽 1pt），禁止 `0.7` 高饱和粗虚线框套虚线框。

### 5.7 右侧内容底部与左侧底部状态区契约（全页统一）

右侧详情区首行、末行与左侧底部状态栏（Proxy / TUN / 内核）的几何必须由 `DS.Layout` 锁定，禁止页面手写 `xl / l / s / m` 随机组合：

| 项 | Token（值） | 契约 |
|---|---|---|
| 内容首行顶距 | `DS.Layout.contentTopInset`（= `Spacing.l` = 16） | 顶栏（57pt）底部分割线到第一行卡片/表格的垂直距离全站恒为 16pt |
| 内容底部留白 | `DS.Layout.contentBottomInset`（= `Spacing.xl` = 20） | 右侧所有页面滚动容器、列表、表格（`dsTableSurface` / `dsPageScrollInsets`）最后一行距窗口底边恒为 **20pt**（废止旧版混用的 24 / 16 / 8 / 0） |
| 页面滚动容器壳 | `dsPageScrollInsets()` | 一次施加：水平 `pageContentInset`（20）+ 顶部 `contentTopInset`（16）+ 底部 `contentBottomInset`（20） |
| 侧栏底部状态行组件 | `SidebarStatusRow`（唯一实现，`ContentView.swift`） | Proxy / TUN / 内核 / Helper 更新提示行全部复用同一个行组件，禁止各写一份 `HStack`；行高由 `DS.Layout.sidebarStatusRowHeight`（36pt）锁死（离屏实测：正常与 busy 净高恒为 144pt，Helper 提示行出现时精确 +38pt，不挤动任何行高） |
| 侧栏底部行几何 | 行内左右 `s`（8）、图标槽 `lg`（20）、图标字号 `md`、图标文字间距 `s`（8） | 图标左缘 x=28、文字左缘 x=56，与主侧栏导航行像素级对齐 |
| 侧栏底部行间距 | `DS.Layout.navRowSpacing`（2） | 与上方导航列表行距一致；footer 顶部 `m`（12）、底部 `contentBottomInset`（20），与右侧底部留白对齐 |
| 菜单栏面板底部动作行 | 顶部分割线 + 固定高 `controlHeight`（32） | 禁止 `Divider().padding(.vertical:)` 叠出松散空白后再手摆小字按钮 |

### 5.8 设置页左导航契约（与 preview.html 同步）

原生 `GeneralPage` 与原型一致采用 **6 分区左侧内联导航**（宽 208，`sidebarBg` 底，选中 `segSelected` + `primary` 半粗字）+ 右侧卡片流：通用与外观、内核与路由、备份与同步、高级与诊断、权限与 Helper、关于 ClashHalo。顶栏只放 `PageToolbar(title: "设置")` 与全局设置搜索框；搜索时左栏分区行尾显示命中卡片计数胶囊，当前分区 0 命中时用 `dsInsetChrome` 浅井块展示其它分区的一键跳转按钮。卸载特权 Helper 必须经 `.confirmationDialog` 二次确认，确认弹窗内的「卸载」用实心红 destructive。

## 6. 关键业务交互与高风险确认契约

1. **配置切换（`ConfigPage`）**：切换不是静默写文件——在按钮原位进入 busy（进度条/spinner + 「正在切换…」），成功后 Toast「已应用配置「X」」，失败回滚运行配置并保留弹窗。当运行配置与活动 profile 分叉时，顶部显示 `insetBg` 浅井横幅「运行配置已偏离当前配置」，同时给出**双向选择**（「把运行配置存回配置」与「以配置为准（覆盖运行配置）」），不得默认把运行态当脏数据。
2. **清空全部 / 删除配置 / 删除订阅**：必须二次确认，写明不可逆后果（含「将自动关闭系统代理与 TUN、停止内核」「删除后需手动重开」）。确认按钮文案与动作同名（「清空全部」「删除配置」），不用泛泛的「确定」。
3. **规则编辑（`RuleFormView`）**：动作选「代理」时才显示目标下拉；目标不存在时行内 `warnText` 提示并保留原值；保存失败（写盘被拒 / 内核 reload 失败回滚）时弹窗**不关闭**，底部固定错误行显示中文原因，用户已填内容不丢。
4. **订阅绑定策略组（`SubscriptionsPage`）**：多选清单放在 `insetBg` 浅井容器里，提供全选/反选/清空；`include-all-providers: true` 的组显示勾选但置灰（说明文案解释原因）；一个组都不选时保存禁用并在固定行提示；取消导致组变空时提示「保存时将自动补 DIRECT，避免策略组失效」。
5. **代理节点切换**：点选节点 → 当前卡片立即呈「连接中」微状态（或延迟旁 mini spinner），内核确认后变成选中态并弹轻 toast「已切换至 <节点>」；开启「切换断连」时用一行 caption 说明「切换后会断开现有连接」。批量测速进行中展示整体进度与可取消状态。
6. **特权授权说明（`PrivilegedPrompt`）**：在 macOS 系统密码框出现**之前**，先展示自绘中文说明面板（`panel=12` 圆角，`surfaceBg` 底）：一句话说清为什么要 root、具体会执行哪 1–3 条操作（如「安装后台 Helper 服务，仅用于开启系统代理、TUN 与路由修复」「不会上传任何数据」）、风险边界。点「继续授权」才触发系统密码框，点「取消」绝不调起提权。

---

## 7. 动效与无障碍

- 动效只走 `DS.Motion` 并包 `DS.Motion.resolve(..., reduce: reduceMotion)`：press 0.12s（按钮按下 0.98）、micro 0.18s、hover 0.12s、numeric 0.16s（数字变化配 `.contentTransition(.numericText())`）、chart 0.24s、toast spring 0.3s（停留 2.4s）。
- 禁止路由切换大动画、`matchedGeometryEffect` 跨页、装饰性 `repeatForever`、分段器自定义弹簧滑块。
- 键盘可达：搜索框聚焦环用 `accent` 2pt 外描边，弹窗 Esc 取消、⌘K 命令面板，焦点顺序与视觉顺序一致；`accessibilityReduceMotion` 开启时取消位移和缩放。
- 所有可点击图标按钮必须有中文 `accessibilityLabel` 与 `.help(...)`。

---

## 8. 工程门禁（真实检查）

- 真相源：`Sources/UI/DesignTokens.swift` + `Docs/design.md` + 共享壳（`dsCardChrome` / `dsInsetChrome` / `dsOverlayChrome` / `dsTableSurface` / `dsPageScrollInsets` / `SidebarStatusRow`）。
- `Scripts/design-audit.sh`（CI `.github/workflows/ci.yml` 执行）硬拦：
  1. `Sources/UI`（除 `DesignTokens.swift`）的原始颜色字面量（`Color.red`、`Color.white` 等命名色与 `Color(red:)`/`NSColor(...)`/`#colorLiteral` 等构造；`Color.clear` 与语义色放行）、绕过 `DS.Motion.resolve` 的 `withAnimation` / `.animation`、`repeatForever`；
  2. `Sources/` 内旧名 `Palette.cardBg` 引用（除 `DesignTokens.swift` 定义处，无业务文件豁免，必须改用 `surfaceBg` / `insetBg` / `overlayBg` / `dsCardChrome`）；
  3. 旧版单参数 `onChange(of:)` 闭包、跨线程共享的静态 `JSONDecoder`、`KernelManager` 的 `@MainActor` 与 `switching` 互斥、`TunnelDNSLedger` 的 `txnLock` 与 `stateLock`。
  - 扫描器内嵌 Python 做 Swift 词法过滤（忽略注释、字符串字面量与 `/.../`、`#/.../#` 正则字面量，保留字符串插值代码），不依赖 `rg`；缺失目录或读取失败一律 fail-closed。
  - `Tests/DesignAudit/main.py` 已作为 `Scripts/run-tests.sh` 的 `design-audit` 预检执行，包含 105 个固定边界用例与基于 `swift-frontend -dump-parse` AST 的随机 fuzz 对拍（`DESIGN_AUDIT_FUZZ_COUNT` 可调整样本数）。
- 预览验收：每次改色阶或卡片壳，在浏览器打开 `preview.html`，切换 Light / Dark 与「DS v3 设计规范」页核对表面剖面；改动一级页或壳组件后，重新构建并用 computeruse 在真实窗口核验。

---

*最后更新：2026-12-28 · 对齐 v1.7.0 构建号、8 项设计门禁与编译器 fuzz 对拍*
