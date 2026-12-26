# ClashHalo Design System

工程级 UI 规范。实现真相源是 `Sources/UI/DesignTokens.swift` 与共享组件（`PageToolbar` / `Card` / `ContentUnavailable` / form rows）。本文件描述目标、令牌、组件契约和 Light/Dark 规则。

**目标平台**：macOS 14+，视觉语言对齐现代 macOS 系统风格（macOS 27 一代：语义色、材质分层、连续圆角、工具型密度）。
**主题**：完美支持 **Light / Dark**，跟随系统 Appearance，禁止页面级 `preferredColorScheme` 硬锁。
**品牌**：单一 accent（PANTONE Medium Purple U / `#65428A` 数字近似），无用户可选主题色。

---

## 1. 产品气质

ClashHalo 是**网络运维工具**，不是营销站点。

| 要 | 不要 |
|---|---|
| 密集、可扫描、状态优先 | 大 hero、装饰插画、营销卡片 |
| 系统控件 + 统一自定义壳 | 每页自创一套圆角/字号/灰阶 |
| 语义色表达状态 | 散落的 `.red` / `.green` / raw RGB |
| Light/Dark 同等可读 | 只调 dark、light 发灰或发白 |
| 8pt 网格 | 随机 5/7/9/11/13 间距 |

信息层级：

1. **系统状态**（核心 / 系统代理 / TUN）
2. **当前任务**（页标题 + 关键动作）
3. **数据面**（表格、列表、图、表单）
4. **辅助说明**（caption / toast / empty）

---

## 2. 表面层级（Surface）

现代 macOS 用“材质 + 实色抬升”表达层级。ClashHalo 固定四层：

| 层级 | Token | 用途 |
|---|---|---|
| L0 Window | `DS.Palette.windowBg` | 主内容底 |
| L1 Sidebar | `DS.Palette.sidebarBg` | 导航栏底（可叠 vibrancy） |
| L2 Elevated | `DS.Palette.cardBg` | Card / 面板 / 表格容器 |
| L3 Control | `DS.Palette.controlBg` | 输入框、chip 内底、选中条 |
| Overlay | `DS.Palette.overlayBg` | Toast、浮层详情卡 |
| Chrome | `DS.Palette.chromeBg` | 工具栏条带（轻材质实色） |

规则：

- **不要**在 Card 内再嵌套同视觉权重的 Card。
- 列表/表格直接坐在 L0 或 L2，不要额外包装饰壳。
- **Light：抬升靠「白卡片 + 弱描边 + 双层阴影」**——边界在，但不画成线框；阴影给呼吸与层次。
- **Dark：抬升靠更浅的实色表面 + 细亮边**，阴影几乎无效，禁止靠大阴影假分层。
- 页面网格上的兄弟卡一律 `dsCardChrome()`；禁止手写 `border + 单层弱阴影` 分叉。

---

## 3. 颜色

### 3.1 原则

1. 所有颜色走 `DS.Palette.*`。
2. 动态色用 `NSColor(name:dynamicProvider:)`，在 light/dark 分别标定，不靠“同一个 opacity 碰运气”。
3. 文本优先系统语义：`Color.primary` / `Color.secondary` / `Color.tertiary`（已自适应）；需要固定对比时用 `DS.Palette.okText` / `warnText` / `infoText` / `downloadText` / `uploadText` / `errorText`。
4. 状态色必须在 light/dark 都保持可辨，且不只依赖色相（可配合图标/文案）。

### 3.2 品牌与状态

| Token | 语义 | 使用 |
|---|---|---|
| `accent` | 品牌主色 / 主操作 / 选中（Medium Purple U） | `.dsButton(.prominent)`、当前节点、TUN on |
| `accentSoft` | 选中底 | 列表选中、chip 选中 fill |
| `accentStrong` | 强调描边/深色文字上的 accent | 少用 |
| `ok` | 成功 / 低延迟 / 在线 | 就绪点、延迟 <100ms |
| `warn` | 警告 / 中延迟 / 需关注 | 冲突、中延迟、升级提示 |
| `error` | 错误 / 高延迟 / 危险操作 | 失败、断开、ERROR 日志 |
| `info` | 中性信息 / 直连 / 冷数据 | 直连分布、信息 chip |
| `okText` / `warnText` / `infoText` / `downloadText` / `uploadText` / `errorText` | 正文文本用的深色语义变体 | 状态文字、延迟标签、图表摘要；正文对比度 ≥ 4.5:1 |

> 图形元素（状态点、图表线条、填充）继续使用 `ok/warn/error/info/download/upload`；正文文本优先使用 `*Text` 变体，避免浅色模式下高亮色文字对比度不足。

按钮变体：`secondary`（默认）、`prominent`（主操作，Dark 下采用 `accentSoft` 底 + `accentStrong` 文字以保证对比度）、`warning`（深色 `warnText` 字 + 半透明底色）、`destructive`、`plain`（无底色链接式按钮）。

共享组件补充约定：
- 搜索输入统一用 `DSSearchField`（内建放大镜、32pt chrome、清空按钮与无障碍标签）。
- 紧凑开关 `DSCompactSwitch` 对外暴露 `.isToggle` 语义；调用方 `accessibilityText` 必须带具体对象（如规则内容、监听名），不能全列表共用一个泛称。
- `DSMenuPicker` 增加 `accessibilityLabel`、当前值 `accessibilityValue`、空选项禁用态；选中值不在 `choices` 内时显示原值而非「—」；popover 最大高度 200pt。
- `PageToolbar` 统一 `title + leading + Spacer + actions` 布局，不依赖 `EmptyView` 类型分支。
| `upload` | 上传流量 | 仪表盘上传（数据色，不跟品牌 accent） |
| `download` | 下载流量 / 代理分布 | 仪表盘下载、流量分布「代理」环段（数据色，不跟品牌 accent） |

### 3.3 网络角色色（网络拓扑）

固定映射，禁止页面内 switch 再写 raw `.cyan/.orange`：

| Kind | Token |
|---|---|
| physical | `rolePhysical` |
| proxyTun | `accent` |
| tailscale | `roleTailscale` |
| zerotier | `roleZerotier` |
| oray | `roleOray` |
| otherTun | `roleOther` |

### 3.4 中性 fill / stroke

| Token | 典型用途 |
|---|---|
| `track` | 进度底条 |
| `fillFaint` | 极浅 hover / 行底 |
| `fill` | 选中段、分段底 |
| `hairline` | chip 底、弱分割 |
| `border` | 控件描边、卡片边（Light ~6% 黑；Dark ~10% 白） |
| `separator` | Divider 语义色（比 border 更弱） |
| `cardShadow` | 卡片环境阴影（Light only，外扩软影） |
| `cardShadowContact` | 卡片接触阴影（Light only，紧贴 y=1） |

Light 的 border **刻意偏软**，轮廓主要靠 surface 落差 + 双层阴影；Dark 的 border 用低透明亮边，避免“泥灰块”。

### 3.5 卡片 chrome（`dsCardChrome`）

```
background: cardBg
stroke:     border 1pt（弱）
shadow 1:   cardShadowContact  radius 2 / y 1   ← 贴地
shadow 2:   cardShadow         radius 16 / y 6  ← 环境抬升
```

Dark 下两层 shadow alpha=0，仅 stroke 生效。卡内子表面用 `dsControlChrome`（无阴影）。

### 3.5 对比要求

- 正文 vs 背景：可轻松阅读，不为了“高级灰”牺牲对比。
- `secondary` 只用于次要信息，不用于主数值。
- 危险按钮：系统 destructive 语义 + `error` 色，不只改文字色。
- Toast：material 背景 + `border`，文字用 primary。

---

## 4. 字体

使用 SF Pro / SF Mono，全部经 `Font.ds*`：

| Token | Size | Weight | 用途 |
|---|---|---|---|
| `dsPageTitle` | 22 | bold | 页标题（工具型，避免过大） |
| `dsSection` | 17 | semibold | 区块/问候 |
| `dsStatValue` | 20 | bold rounded | 仪表数字 |
| `dsLabel` / `dsCardLabel` / `dsLabelBold` | 13 | r/sb/b | 强调标签 |
| `dsBody` 系 | 12 | r/m/sb/b | 默认正文 |
| `dsMono` / `dsMonoBold` | 12 | mono | IP/端口/延迟/日志 |
| `dsCaption` | 11 | regular | 版本号、辅助 |

禁止：

- 页面内 `.font(.system(size: N))`（图标用 `DS.Icon.*` + `.font(.system(size: DS.Icon.x))` 除外，且优先封装）
- 负字距、随视口缩放字号
- 为“好看”把 body 提到 14+ 导致表格密度崩坏

---

## 5. 间距与圆角

### Spacing（8pt 网格）

`xs=4 · s=8 · m=12 · l=16 · xl=20 · xxl=24 · xxxl=32`

页面内容默认：`padding(.horizontal, DS.Spacing.xl)` + bottom `xxl`。
Card 内边距：`l`。
表单行垂直：`s`（8）统一，不再写 `padding(.vertical, 5)`。

### Radius

| Token | Value | 用途 |
|---|---|---|
| `chip` | 6 | 小标签 |
| `control` | 6 | 所有按钮 / tab / 输入控件；**卡内子表面** |
| `bar` | 3 | 图表柱条 |
| `card` | 10 | **顶层**主 Card / 统计卡 / 配置卡（`dsCardChrome` 默认） |
| `panel` | 12 | 侧栏浮层/大面板（连接详情等） |

不要超过 12。不要椭圆大卡片。

#### 嵌套圆角递减（强制）

同层级表面**必须同圆角**；内嵌于更大卡片的抬升面**必须更小一档**，禁止内层 ≥ 外层。

| 层级 | Token | 典型 |
|---|---|---|
| 浮层 / 大面板 | `panel` 12 | 连接详情浮层 |
| 顶层卡片（页面网格上的独立卡） | `card` 10 | `Card`、仪表盘统计条/内存卡、配置 profile 卡 |
| 卡内子表面 / 列表瓦片 / 选中块 | `control` 6 | SD-WAN 接口瓦片、代理节点 chip、分段选中胶囊 |
| 图内柱条 | `bar` 3 | 仪表盘柱图 |

规则：

1. **页面网格上的兄弟卡一律 `card`（10）**——含紧凑统计卡（`BarStat` / `MiniStat`）。禁止用 `dsControlChrome` 冒充卡片（那是控件壳，圆角 6，会与下方大卡视觉不一致）。
2. **仅当表面真正嵌在另一张卡内部**时用 `control`（6）。
3. 实现：顶层走 `dsCardChrome()` / `DS.Radius.card`；卡内子表面走 `DS.Radius.control` 或 `dsControlChrome()`。
4. 禁止 raw `cornerRadius(数字)`；禁止内层 `card` 套在外层 `card` 上却同半径（同权嵌套）。

### Icon

`sm=14 · md=16 · lg=20 · xl=28 · hero=48`

---

## 6. 组件契约

### 6.1 Shell

- `NavigationSplitView` + **自绘侧栏导航**（不用 `List(.sidebar)`，避免系统 contentMargins/listRowInsets 叠出 2–4pt 无法对齐）
- **全局 accent 统一**：`Assets.xcassets/AccentColor` + `ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME` + 根视图 `.tint(DS.Palette.accent)`。侧栏选中 / 系统开关 / Progress 与内容区重点色共用 PANTONE Medium Purple U，禁止继续依赖系统蓝
- **跨栏对齐**：侧栏顶栏与内容区 `PageToolbar` / chrome 顶栏同高  
  `DS.Layout.chromeHeight`（= `m + controlHeight + m` = 56）  
  水平 inset 统一 `DS.Layout.pageContentInset`；**分割线通栏**（`Divider().overlay(separator)`，禁止 inset hairline）
- 侧栏头：App icon(32) + 名称 + 版本；底部分割线与内容 chrome 底线对齐
- 侧栏分组：监控 / 代理 / 配置；首组额外 `sidebarSectionTop`，后续组 header 顶距 `l`；行 inset `sidebarRowVInset`
- **侧栏图标一律 outline**（禁止混用 `.fill` / half-filled）：`md` 字号 + `medium` 字重 + `.monochrome`；固定 `lg×lg` 槽位对齐；footer 状态图标同规
- **侧栏选中态与分段 Tab 同源**：选中 = `accent` 胶囊底 + 白字/白 outline 图标；未选 = 透明底 + `primary`；圆角 `Radius.control`。禁止系统 List 选中蓝
- 侧栏底：通栏顶分割线 + 系统代理/TUN/核心状态**平铺**。导航与 footer **共用** `pageContentInset` + 行内 `s` 水平 padding + 同宽图标槽，图标列像素级同左缘
- 详情区背景：`windowBg`
- Toast：底部居中 capsule + ultraThinMaterial

### 6.2 `PageToolbar`（全站唯一顶栏）

结构固定：**标题（可选）→ 页内控件（可选）→ 弹性空白 → 右对齐操作**。

- 标题：`dsPageTitle`，单行；仪表盘的问候语也走这里（不再把标题塞进 `ScrollView`）
- 页内控件：分段器 / 搜索框放左侧（设置、网络、日志、规则、连接页）
- 右：动作组中的标准文字按钮使用 `dsButton(...)`（固定 32pt）
- 高度锁死 `m + controlHeight + m`；底部通栏 1pt `separator`；水平内距 `pageContentInset`（与侧栏 `appHeader` 同源）
- **禁止页面内再手写顶栏**（不要复制 padding / frame(height:) / background / Divider）
- 两种写法：`PageToolbar(title:) { actions }`（只有操作）与 `PageToolbar(leading:actions:)`（页内控件 + 操作）
- 不放营销副文案

### 6.3 `Card`

```
[ icon + title (secondary)          actions ]
[ content                                      ]
```

- 背景 `cardBg`，描边 `border`
- Light 可加极弱阴影；Dark 无阴影
- `pad` 控制内容是否自带内边距

### 6.4 Form rows

`NumRow` / `ToggleRow` / `TextRow` / `PickerRow` / `StringListRow`：

- 左 label `dsBody`
- 右控件列宽 `DS.Layout.fieldTrailing`
- 输入统一 `inputStyle()` / `DSTextFieldStyle`
- 变更确认：失焦或「应用」按钮，保持现有交互

**弹窗表单（sheet）另一套**：标签在上、控件整行宽，与订阅 / 端口转发 / 规则编辑同源；
不用原生 `Form`（自带行内边距，令牌无法覆盖）。控件高度统一 32pt（同 §6.5）。

#### 表单校验与失效提示

两类提示语职责不同，不要混用，也不要用 toast 代替：

| 场景 | 形态 | 令牌 |
|---|---|---|
| 某个字段的**值已失效**（如引用的策略组已被删掉） | 控件**正下方**紧贴一行说明，随控件一起出现/消失 | `dsCaption` + `warn` |
| 点保存被拦下（完整校验失败） | 表单**底部错误行**，固定占位 `Text(errorMessage ?? " ")` | `dsBody` + `error` |

- **已失效的原值必须仍然可见**：下拉里保留该项并标「（已失效）」。`DSMenuPicker` 找不到匹配项时只会显示 `—`，用户看不出「原来指向的是谁」，也判断不了该换成什么。
- **错误行固定占位**：出现/消失不能改变表单高度、挤动底部按钮（§10.1 反馈要稳定）。
- **输入过程中只清除错误，不新报错**：边打字边红字属于噪音；校验在保存时拦人。
- **文案指出「哪个值、怎么办」**：如「目标「X」在当前配置里已不存在，请重新选择」。不要把内核英文报错直接透给用户——那正是这条规范要消灭的体验。
- 校验不得凭「拿不到数据」就判失效（例如内核未运行导致目标列表为空）：此时放行，交给写盘后的真实校验。

#### 多选清单（订阅 → 策略组）

订阅弹窗的「加入策略组」是**清单型多选**，不是表单行：

- 行 = `Toggle`（`.toggleStyle(.checkbox)`）+ 组名 `dsBody` + 右侧 caption `dsCaption`（已有 N 个订阅 / include-all-providers / include-all-proxies）；
- 清单位于 `controlBg` + `border` 的嵌套表面（圆角 `control`），最高 200pt；组数 > 8 时顶部出现搜索框；
- 头部：label `dsBodySemibold` + 「已选 N / M」`dsCaption` + 三个 `.dsButton(.plain)`（全选 / 反选 / 清空）；
- `include-all-providers: true` 的行置灰勾选、不可取消（订阅本来就全含）；`include-all-proxies: true` 仍可勾（订阅节点仍需 `use:`）；
- 一个都不选：清单下方固定一行 `dsCaption` + `error`「至少选择一个策略组…」，保存禁用；
- 配置里没有策略组：整块换成 `controlBg` 空态说明，保存禁用，**不代建组**；
- 取消后组会变空：清单下方 `dsCaption` + `warn` 预告「保存时自动补 DIRECT」。

### 6.5 Toolbar strip（连接/日志/规则）

下列视觉约定全部由 §6.2 的 `PageToolbar` 统一承载，页面只往里放控件。统一：

- 控件高度：`DS.Layout.controlHeight = 32`（tab / 按钮 / 搜索框 / 输入框同源）
- 标准文字/图文按钮（工具栏、卡片 CTA、sheet 底部操作）一律使用 `dsButton(...)`；它负责**按钮本体**的固定 32pt chrome，禁止只给外层容器设高度。
- 变体：默认 `.dsButton()`；主操作 `.dsButton(.prominent)`；需要关注的操作 `.dsButton(.warning)`；危险操作 `.dsButton(.destructive)`。不要再对 `dsButton` 叠加 `.tint(...)`。
- segmented tab 一律使用 `DSSegmentedControl`；menu picker 一律使用 `DSMenuPicker`。两者自绘 32pt chrome，禁止使用 AppKit `.segmented` / `.menu` Picker（原生 bezel 会出现 24/28/33pt 漂移）。
- 所有标准按钮、tab、menu/input 控件的外形一律为 **高度 32pt、圆角 6pt**；文字/图标用 `.frame(..., alignment: .center)` 在控件视觉中心对齐。
- `TextField` 使用 `inputStyle()`，搜索字段使用 `dsSearchFieldChrome()`；二者均为固定 32pt。
- 仅图标的表格行内操作、列表 add/remove、小型状态开关、`Menu`/`contextMenu` 项、系统 `confirmationDialog` 项可保持系统紧凑尺寸，不套 `dsButton`。
- 高度节奏：vertical padding `s`/`m`
- 背景 `DS.Palette.chromeBg`（轻材质感实色）
- 搜索框：leading magnifyingglass + plain field + `controlBg` 底
- 水平 inset：`DS.Layout.pageContentInset`，Table 用同 token `contentMargins`

### 6.6 Empty

`ContentUnavailable(text, icon)`：居中、弱图标、单行/两行说明，无插画。

### 6.7 Status

- 状态点：6–8pt circle，`ok` / `error` / `warn` / `secondary`
- 延迟：圆点/线条用 `delayColor()`，正文用 `delayTextColor()`（映射到 `*Text` 变体）

#### 开关（Switch）

唯一实现：`DSCompactSwitch`（`DesignTokens.swift`）。**禁止**再用系统
`Toggle(...).toggleStyle(.switch)`。

```
┌──────────┐            32 × 18 pt，圆角 = 高/2（胶囊）
│ ●        │  关态：轨道 = secondary.opacity(0.22)，滑块白
└──────────┘  开态：轨道 = onColor（accent / ok），滑块白
```

- **尺寸固定 32×18**，滑块 14pt 圆形、内缩 2pt；不与 32pt 按钮/tab 对齐（状态控件）。
- **为什么不用系统开关**：当前 macOS 的 `NSSwitch` 固有尺寸是 **54×24pt**
  （`intrinsicContentSize` 实测），且 `controlSize` 对它无效。放进 236pt 侧栏、
  与 12pt 正文并排时，它比整行文字高出一大截，视觉上压过内容。这是系统控件的
  默认形态，不是参数写错，也无法通过配置缩小。
- 语义保持系统开关：点击切换、开态填充、禁用时 `opacity 0.55`、带无障碍标签与
  数值（「已开启/已关闭」）。
- **行为约定**：状态由调用方持有，**不做乐观 UI**（点完等真实状态回来才动）；
  菜单栏面板里允许乐观写 `configs` 再 patch（防 3s 轮询回弹），见 §10.1。
- 颜色：系统代理 `ok`、TUN `accent`、其余默认 `accent`；不要给开关叠 `.tint(...)`。
- 例外：多选场景（如端口转发的 TCP/UDP 协议）用 `.checkbox`，不套用本控件。

#### 设置项状态标记

唯一实现：`SettingsModifiedIndicator`（`DesignTokens.swift`）。

- 设置值偏离默认时显示「已修改」胶囊与逐项「恢复默认」按钮；恢复动作仍走既有 `patch` / `patchPersistent` 事务。
- 设置搜索同时支持卡片级与行级匹配：卡片标题命中时显示整卡，行标签/配置键命中时只显示对应行。
- 默认值来源：布尔/枚举优先 `KernelDefaults`，数字与文本补充登记在 `SettingsDefaults`。

### 6.8 Segmented Tab（胶囊滑块）

唯一实现：`DSSegmentedControl`。禁止 AppKit `.segmented` / 页面自绘第二套。

```
┌─ track (controlBg + border, r=6, h=32) ─────────────┐
│ 2pt inset                                           │
│  ┌────────┐ ┌────────┐ ┌────────┐                   │
│  │ 选中   │ │ 未选   │ │ 未选   │  ← 等分 maxWidth  │
│  │ accent │ │ clear  │ │ clear  │                   │
│  │ white  │ │primary │ │primary │                   │
│  └────────┘ └────────┘ └────────┘                   │
└─────────────────────────────────────────────────────┘
```

| 项 | 规范 |
|---|---|
| 高度 | `DS.Layout.controlHeight` = 32 |
| 圆角 | track 与选中胶囊均为 `Radius.control` = 6（continuous） |
| Track | fill `controlBg`；stroke `border` 1pt；clip continuous |
| 选中胶囊 | fill `accent`；文字/图标 **white**；与 track **内缩 2pt**（上下左右），禁止贴边直角块 |
| 未选中 | 透明底；文字/图标 `.primary` |
| 图标 | 可选；`md` + `medium` + `.monochrome`；与文案间距 `xs`；禁止 `.fill` 与 outline 混用 |
| 字体 | `.dsBodyMedium`，`lineLimit(1)` |
| 宽度 | **等分**：每段 `maxWidth: .infinity`。页面级控件拉满 chrome 内容宽；工具栏内由外层 `.frame(width:)` 钉宽 |
| 动效 | 系统默认；禁止自定义弹簧/位移动画 |

**角色与放置**

| 角色 | 示例 | 放置 |
|---|---|---|
| 页面级 | 设置 4 段、网络 5 段 | 顶栏独占；高 `chromeHeight`；背景 **`chromeBg`**；底通栏 `Divider.separator`；水平 `pageContentInset`；控件本身全宽等分 |
| 工具栏滤镜 | 连接中/已关闭、日志级别、代理 list/grid | 与搜索/按钮同高 32，外层钉固定宽 |
| 表单/卡片内 | 规则动作、内核通道、代理模式、今日/本月 | 随容器宽等分，或 `fieldTrailing` 右对齐 |

**与侧栏**

选中语言同源（`accent` 胶囊 + 白字/白 outline 图标）。侧栏是导航行，不是 `DSSegmentedControl`；禁止把侧栏改成 segmented。

### 6.9 分组折叠行（Aggregate Row）

一份数据里同一个键下挂着几十条同质条目时（同一 host 的连接会话、同一 utun 出口承载的多条前缀），逐条平铺会把卡片刷屏。统一按「分组头 + 内联展开体」呈现，而不是新开一层弹窗或第二张卡。

| 项 | 规范 |
|---|---|
| 容器 | 头与展开体裹在**同一层嵌套控件表面**内（`cardBg` 底 + 描边，圆角 `Radius.control` = 6），不加 ambient 阴影——它在 `Card` 之内，不是第二层顶层卡 |
| 命中区 | 头部整行可点，`contentShape` 用与表面同形状的 `RoundedRectangle`；禁止只让 chevron 可点 |
| 计数胶囊 | `Capsule` + 着色底 `tint.opacity(0.14)` + 着色文字；**不用**实心高饱和底，它不是状态徽章 |
| 角色表达 | 由**卡片描边着色**（`tint.opacity(0.7)`，1.2pt）承载，不再额外占一个文字 chip |
| 叶子节点 | 无下挂条目时不画 chevron，描边改为**虚线**（`dash: [4, 3]`）表示「终端节点，无可展开内容」 |
| 排列 | 展开体条目行间距 `Spacing.s - 2` ~ `Spacing.xs`；镜像卡片（如接口拓扑 / 路由表）必须共用同一排序键，否则左右对不上 |
| 动效 | `DS.Motion.micro`；禁止自定义弹簧与位移 |

现有实现：`SdwanPage.swift` 的 `SdwanAggregateRow` / `NestedControlSurface`（按 utun 出口分组），`ConnectionsPage.swift` 的 `ConnAggregateView`（按 host 分组）。

---

## 7. Light / Dark 验收清单

每个改动的页面至少心中过一遍：

**Light**

- [ ] 卡片与窗口底有清晰分离，不是一片白
- [ ] 边框可见但不脏
- [ ] secondary 文字仍可读
- [ ] accent 按钮对比足够
- [ ] 表格/日志无“发灰看不清”

**Dark**

- [ ] 卡片比窗口底明显抬升一层
- [ ] 无大块纯黑死区与纯白刺眼边
- [ ] 状态色不荧光过曝
- [ ] 选中态 `accentSoft` 可辨
- [ ] 分割线/描边不消失

**交互**

- [ ] 系统切换 Appearance 时即时更新（dynamic color，不缓存 NSColor 静态快照）
- [ ] 无页面强制 dark/light
- [ ] Zashboard 外链 theme 参数跟随 `effectiveAppearance`

---

## 8. 工程落地规则

### 允许

```swift
.foregroundStyle(DS.Palette.accent)
.background(DS.Palette.cardBg)
.font(.dsBody)
.padding(DS.Spacing.l)
.clipShape(RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
```

### 禁止（pre-commit / review 拦）

```swift
.font(.system(size: 11))                 // 非 DS.Icon 场景
.foregroundColor(.red)                   // 用 DS.Palette.error
Color(red:g:b:)                          // 除 DesignTokens 内
.preferredColorScheme(.dark)
cornerRadius(6)                          // 用 DS.Radius.*
padding(.vertical, 5)                    // 用 DS.Spacing.*
```

### 文件职责

| 文件 | 职责 |
|---|---|
| `Sources/UI/DesignTokens.swift` | 令牌 + 输入样式 + 共享小部件 + Preview |
| `Sources/App/ContentView.swift` | Shell、`PageToolbar`、`Card` |
| `Sources/UI/**` | 页面只组合令牌与共享组件 |
| `Docs/design.md` | 本规范 |

### 改 UI 的 PR 自检

1. Light + Dark 各看主路径一页
2. `rg "\\.font\\(\\.system\\(size:" Sources/UI Sources/App`
3. `rg "foregroundColor\\(\\.(red|green|orange|cyan|blue|purple)" Sources/UI`
4. Debug build 通过

---

## 9. 布局密度参考

| 区域 | 建议 |
|---|---|
| 主窗口默认 | 1180×780，最小 940×620 |
| 侧栏 | min 212 / ideal 236 / max 280 |
| 仪表盘栅格间距 | `DS.Spacing.l` |
| 统计条高度 | `DS.Layout.statHeight` (64) |
| 仪表盘卡片行高 | `DS.Layout.cardRow` (208) |
| 表单右列 | `DS.Layout.fieldTrailing` (160) |
| 菜单栏面板 | 紧凑 card 堆叠，宽度约 280–320 |

---

## 10. 动效

实现真相源：`DS.Motion`（`Sources/UI/DesignTokens.swift`）。

| Token | 语义 | 默认 |
|---|---|---|
| `DS.Motion.press` | 按钮按压缩放 settle | `easeOut 0.12s` |
| `DS.Motion.toast` | Toast 进出 | `spring 0.3s` |
| `DS.Motion.micro` | 小组件展开/折叠等微交互 | `easeInOut 0.18s` |
| `DS.Motion.hover` | 列表行悬停/焦点 settle | `easeOut 0.12s` |
| `DS.Motion.numeric` | 数值变化过渡 | `easeOut 0.16s` |
| `DS.Motion.chart` | 图表数据刷新插值 | `easeInOut 0.24s` |
| `DS.Motion.flow` | 有真实流量时的拓扑流向 | `linear 0.8s` |
| `DS.Motion.toastHold` | Toast 停留时长 | `2.4s` |

### 允许

- Toast 短 spring 进出（`DS.Motion.toast`）
- 标准按钮 press scale `0.98`（`DS.Motion.press`）
- 代理组折叠等微交互（`DS.Motion.micro`）
- 数据驱动的图表/流量刷新（无装饰动画）

### 禁止

- 路由 / 侧栏切换自定义大动画、`matchedGeometryEffect` 跨页
- `DSSegmentedControl` 自定义弹簧 / 位移动画（保持系统默认瞬间切换，见 §6.8）
- 装饰性 `repeatForever` / looping 抢注意力（拓扑连线用静态虚线）
- 页面内魔法数 duration（一律走 `DS.Motion`）

### Accessibility

尊重 `accessibilityReduceMotion`：所有 `withAnimation` 与 `.animation` 走 `DS.Motion.resolve`，Reduce Motion 下取消位移动画、press scale 与图表插值；日志自动滚动改为瞬间定位；拓扑流向仅在真实流量存在且未开启 Reduce Motion 时显示。

### Progress

- 表单/工具栏：`ProgressView().controlSize(.small)`
- 密集 chrome（侧栏/菜单栏 busy）：`ProgressView().controlSize(.mini).scaleEffect(DS.Progress.miniScale)`
- 禁止各页自造 `0.5 / 0.55 / 0.7` 缩放魔法数

### 菜单栏反馈

主窗口不可见时，`MenuBarPanel` 顶栏副标题行显示当前 toast（带 kind 色点），与主窗口 capsule toast 共用 `AppModel.toast` 状态。

---

## 10.1 反馈

| 通道 | 用途 | 约定 |
|---|---|---|
| `showToast(_:kind:)` | 全局瞬时结果 | 唯一 toast 通道；`ToastKind` = info/ok/warn/error；单条替换 + generation 防连弹被旧 timer 清掉 |
| `engine.isBusy` | 内核长操作互斥 | **必须可感知**：主开关 Toggle 在 busy 时 disabled；可选 footer 文案；禁止只靠 toast 解释 |
| 局部 `ProgressView` | Helper 安装 / 下载 / 测速 / DNS 解析 | 按钮内 Progress + disabled，沿用设置页范式 |
| `ContentUnavailable` | 列表空态 | loading ≠ empty：加载用 Progress，空列表用 empty |

- 主开关（系统代理 / TUN / 网关）：以引擎真实状态为准，非乐观 UI
- 配置热路径 `NToggle`：允许乐观写 `configs` 再 patch（防 3s 轮询回弹）
- 主窗口不可见时 toast 可能看不到；关键错误可考虑菜单栏 status（后续）

---

## 11. 版本记录

| Date | Note |
|---|---|
| 2026-07-14 | 初版：macOS 27 系统风格、完整 Light/Dark 令牌、工程约束与组件契约 |
| 2026-07-15 | 自绘控件迁移：`DSSegmentedControl`/`DSMenuPicker`/`DSButtonStyle`+`dsButton(...)`；`Radius.control` 8→6；替换原生 Picker/Menu/标准按钮为自绘 32pt/圆角6pt |
| 2026-07-16 | 全页面 design.md 收尾：raw `Color.secondary.opacity`→令牌、`.headline`→`dsSection`、浮层 `regularMaterial`→`overlayBg`+弱阴影、`cornerRadius:3`→新增 `Radius.bar`、非 grid 间距→`DS.Spacing`；补 `chromeBg`/`cardBgAlt`/`bar`/`cardRow` 契约 |
| 2026-07-16 | v1.1.0 Shell 对齐：`chromeHeight` 跨栏统一、侧栏分组与 footer 抬升卡、配置卡 `profileCardMinHeight`、`ContentUnavailable` 居中契约、关于页工具型 Card 堆叠 |
| 2026-07-17 | v1.1.1：品牌 accent → PANTONE Medium Purple U `#65428A`；`download`/`upload` 与 brand 解耦；侧栏弃用 `List(.sidebar)` 改为自绘导航；图标一律 outline + monochrome + `lg` 槽；footer 平铺并对齐导航图标列 |
| 2026-07-17 | 胶囊滑块 Tab：`DSSegmentedControl` track 内缩 2pt + accent 选中胶囊；页面级顶栏统一 `chromeBg`；侧栏选中与分段选中语言同源（§6.1 / §6.8） |
| 2026-07-17 | 圆角嵌套递减：顶层卡 `card` 10、卡内子表面 `control` 6、浮层 `panel` 12；仪表盘 `BarStat`/`MiniStat` 改 `dsCardChrome` 与兄弟 `Card` 同半径 |
| 2026-07-17 | Light 精致化：`windowBg`/`controlBg` 重标定；`border` 软化 0.10→0.06；`dsCardChrome` 双层阴影（contact+ambient）；卡片边界靠抬升+弱边，而非硬线框 |
| 2026-07-18 | `DS.Motion` + §10/§10.1 反馈契约：press/toast/micro/toastHold；Toast generation + kind；主开关 busy 可感知；禁止装饰性 looping |
| 2026-07-18 | 菜单栏 toast 副标题行；`DS.Progress.miniScale`；主路径 toast kind 补齐 |
| 2026-10-20 | 开关统一为 `DSCompactSwitch`（32×18）：系统 `NSSwitch` 在本机 macOS 上固有 54×24pt 且 `controlSize` 无效，侧栏/设置页/规则页/网络页全部切换；§6.7 补「开关」契约与禁用理由 |
| 2026-10-22 | §6.4 补「表单校验与失效提示」契约：失效值走控件下方 `warn` 内联说明、已失效原值在下拉里标「（已失效）」而不是显示 `—`、保存错误行固定占位、输入中只清错不报错、文案要指「哪个值怎么办」；规则编辑弹窗按此落地 |
| 2026-11-17 | §6.4 补「多选清单」契约：订阅 → 策略组勾选（全选/反选/清空、include-all 置灰、至少一个、零组空态、空组预告）；错误行固定占位沿用到清单下方 |
| 2026-07-28 | v1.1.13：新增 §6.9 分组折叠行契约（嵌套控件表面、整行命中、14% 着色计数胶囊、角色走描边、叶子虚线）；连接页「聚合」tab 与网络拓扑双卡按出口折叠为 mini-card，两卡共用 role/name 排序键 |
| 2026-12-26 | 补 `*Text` 文本语义色、`SettingsModifiedIndicator` 设置修改标记与逐项恢复默认、`DSSearchField` 共享搜索框、`DS.Motion.hover/numeric/chart/flow`；`PageToolbar` 统一布局；`DSMenuPicker`/`DSCompactSwitch` 无障碍语义补齐；移除已不存在的 `cardBgAlt` 文档条目 |

实现以代码为准；规范与代码冲突时，先修代码再回写本文。
