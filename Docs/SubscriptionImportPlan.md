# 订阅 / 远程配置导入健壮性方案（草案 v1）

> 状态：**待 review（未实现）** · 编写：2026-12-04 · 目标版本：v1.7.0
> 关键词：机场订阅 / `.txt` / base64 / YAML 解析错误 / 首次使用阻断 / 诊断
> 相关：`Docs/SubscriptionGroups.md`（provider → 策略组归属）、`Sources/Core/Subscription/NodeSubscription.swift`

## 0. 一句话

把「下载 → 解码 → 识别格式 → 校验 → 应用 → 失败解释」做成**一条有类型、会说话的管线**，让用户第一次粘贴机场订阅链接时，要么成功，要么看到一句能照着做的中文原因，而不是「下载失败或内容不是 YAML」。

## 1. 现状与证据（已在代码与本机内核上核实）

### 1.1 两个入口，两套接受标准

| 入口 | 代码 | 接受条件 | 失败时用户看到 |
|---|---|---|---|
| 配置页「导入远程配置/订阅」 | `Sources/UI/Config/ConfigPage.swift:380-410` | `normalized.converted \|\| yaml.contains(":")`（`:391`） | 「下载失败或内容不是 YAML」/「下载失败：…」 |
| 订阅页「添加订阅」 | `Sources/UI/Subscriptions/SubscriptionsPage.swift:120` → `AppModel.saveProxyProviders`（`Sources/Model/AppModel+Config.swift:4654`） | 只校验 URL 以 http 开头 | 一律「订阅已保存并应用」，节点数 0 时也不说原因 |
| 配置页「更新配置文件」 | `ConfigStore.updateRemote`（`Sources/Model/ConfigStore.swift:307`） | `looksLikeMihomoConfig`（`:348-360`，六个顶层键、零缩进） | 「更新失败，已保留原文件」 |
| 本地文件导入 | `ConfigPage.swift:488-518` | `String(contentsOf: url, encoding: .utf8)` | 「读取文件失败：…」 |

四个入口各写一份判定，口径互不一致，任何一个漏掉都会把坏内容存成 profile 或写入注定失败的 provider——这正是「无法导入订阅」的现场。

### 1.2 下载层的问题（全部会表现为「无法识别」）

1. 配置页预览用 `URLSession.shared`（`ConfigPage.swift:384`），**继承系统代理**；`ConfigStore` 的订阅 session 特意 `connectionProxyDictionary = [:]` 直连（`ConfigStore.swift:53-60`），理由写在注释里：内核重启窗口内系统代理指向一个没人监听的端口，订阅请求会黑洞。预览这条路恰恰踩了这个坑。
2. **不发 User-Agent**。相当一部分机场面板按 UA 分流：没有 `clash`/`clash.meta` 类 UA 时返回 base64 列表、纯文本、甚至 403 或 HTML 登录页。App 的 UA 只出现在内核下载（`Sources/XPC/KernelManager.swift:41`）。
3. **只认 UTF-8**：`String(data:encoding:.utf8)`。GB18030（部分面板的中文节点名）、UTF-16、带 BOM 的内容全部变成空字符串 → 一律报「不是 YAML」。
4. 失败原因全部塌缩成 `nil`/`""`：HTTP 状态、TLS 错误、超时、空 body 无法区分。
5. 无大小上限、无 `Content-Type` 参考、无重定向/相对 URL 校验。

### 1.3 识别层的问题

- `looksLikeMihomoConfig` 要求零缩进的六个键之一（`ConfigStore.swift:348-360`，另一份在 `NodeSubscription.swift:42`）。以下**合法**配置会被判成「不是 YAML」：
  - 带 UTF-8 BOM（本机实测内核 `mihomo -t` 对 BOM 完全正常）；
  - 只有 `proxy-providers:` 的纯订阅配置；
  - flow 风格（`{proxies: [...]}`）、`proxies :`（冒号前空格）、零缩进列表；
  - 首行注释 + 缩进键名等。
- `detect()`（`NodeSubscription.swift:33`）只分三类：mihomo / 分享链接 / unknown。sing-box JSON、Surge/QX/Loon、HTML 错误页全部落进 unknown，而 unknown 在配置页被显示成「不是 YAML」，在订阅页根本不检测。
- 判定错误不携带**任何**上下文（状态码、content-type、前几行），用户与支持都无法区分「链接错了」「需要 UA」「是 sing-box」。

### 1.4 应用层的问题

- 配置页导入**不做任何预校验**：`importRemoteDraft(name:url:content:)`（`ConfigStore.swift:262`）直接写盘。失败被推迟到 `selectForApply` 的热重载，用户看到 `配置错误：yaml: line 2: did not find expected '-' indicator，已回滚`（`AppModel+Config.swift:296`）——英文、无行内容、两行截断的 toast。
- **订阅 provider 失败完全静默**：`refreshProviderNodes` 的 HTTP 分支 `catch { failed += 1 }`（`AppModel+Config.swift:4998-5002`）丢弃原因；`MihomoClient.updateProvider` 只抛 `MihomoError.http(statusCode)`（`Sources/XPC/MihomoClient.swift:117-130`），把内核返回的 `{"message": …}` 扔了。用户只看到「刷新完成：成功 0，失败 1」。
- 订阅卡片显示 `p.proxies?.count ?? 0`（`SubscriptionsPage.swift:145`），失败与「尚未拉取」都显示 0。

### 1.5 本机内核实测（bundled mihomo v1.19.34，`-t` + REST，2026-12-04）

| 场景 | 内核行为 | 对方案的含义 |
|---|---|---|
| HTTP provider 指向 **base64 分享链接列表** | **正常解析出 3 个节点**（`vehicleType=HTTP`） | 「mihomo 不认 base64」是错的（`SubscriptionsPage.swift:180` 的文案也错），不必强制转本地 |
| 明文链接列表 / 缺 padding 的 base64 | 均正常 | 解码层要容忍，不要自己先拒绝 |
| UTF-8 BOM + 正常 YAML | `mihomo -t` 成功 | 识别层必须剥 BOM，而不是判无效 |
| 坏缩进 YAML | `-t` 报 `yaml: line 2: did not find expected '-' indicator`；`PUT /configs` → 400 `{"message": …}` | 预校验能拿到**精确行号**，可翻译成中文 |
| sing-box JSON 作 provider | 日志 `file must have a \`proxies\` field`；`PUT /providers/proxies/<n>` → 503 同文案 | 订阅校验可以拿到明确原因 |
| HTML 错误页作 provider | `yaml: unmarshal errors: line 1: cannot unmarshal !!str … convert v2ray subscribe error: format invalid` | 同上；可识别为「网页/需要 UA」 |
| `GET /providers/proxies` | 失败项：`proxies: []`、`updatedAt: 0001-01-01`，**无 error 字段** | 失败原因只能来自 PUT 的 503 message（或日志流） |
| `mihomo -t` 耗时 | 29 KB 真实配置 **≈1.05 s**（三次 1.06/1.05/1.06） | 可用于导入预览（一次性），不能用于每次刷新 |

## 2. 目标 / 非目标

**目标**

1. 首次使用：任何主流机场订阅（Clash YAML、base64 `.txt`、纯文本链接列表）都能导入；不支持的类型（sing-box/Surge/QX/HTML）给出**具体**原因与下一步。
2. 应用前预校验，坏 YAML 在「点击应用」之前就以中文 + 行号拦下，不写 `config.yaml`、不重启内核。
3. 失败原因**不丢**：下载失败区分 DNS/TLS/超时/403/404/5xx/空 body；provider 失败展示内核原文 + 中文解释。
4. 一个统一入口，按内容自动建议「作为配置」还是「作为订阅（自动更新）」，避免用户把订阅当静态配置导入后节点过期。
5. 纯逻辑可回归；不引入第三个 YAML 解析器；不新增依赖。

**非目标**

- 不做通用 YAML 解析器，不重写用户 YAML，不改 `ProviderDocument` 的保真写入范围（除 P2 的 `header:`）。
- 不把 sing-box / Surge / QX 转换成 mihomo（只识别 + 引导）。
- 不动 TUN / DNS / Helper / 系统代理链路。
- 不自动重试、不自动改写订阅 URL。

## 3. 方案总览

```
URL/文件
  │  SubscriptionFetch      ← 直连 session、UA、charset 解码、大小上限、错误分类
  ▼
RawPayload { text, status, contentType, bytes, finalURL }
  │  SubscriptionSniff      ← 纯逻辑：BOM/CRLF 归一 + 结构判定 + 带理由的 Kind
  ▼
ContentKind { mihomoYAML, shareLinks, singboxJSON, surgeLike, htmlPage, empty, binary }
  │  分支
  ├─ 作为配置  → ConfigPreflight: mihomo -t 预校验 → 中文诊断（行号 + 行内容 + 建议）
  ├─ 作为订阅  → ProviderPreflight: 分类 → 保存 → verifyProvider(PUT) → 卡片错误态
  └─ 不支持    → 明确文案 + 「查看详情」原始响应头部（脱敏）
  ▼
Apply（commit → setConfig），失败弹诊断而不是 toast
```

新增两个纯逻辑模块 + 一个 UI 诊断组件：

| 新文件 | 职责 | 依赖 |
|---|---|---|
| `Sources/Core/Subscription/SubscriptionSniff.swift` | 归一 + 判定 + 理由（`ContentKind`、`SniffResult`） | Foundation only |
| `Sources/Core/Subscription/ImportDiagnostics.swift` | 内核消息 → 中文诊断（行号提取、分类、建议）、错误分类表 | Foundation only |
| `Sources/UI/Config/ImportDiagnosticsSheet.swift` | 诊断弹窗（摘要 / 出错行 / 原文 / 复制 / 建议按钮） | SwiftUI |

改造：

| 文件 | 改动 |
|---|---|
| `Sources/Model/ConfigStore.swift` | `download` 换成 `SubscriptionFetch`；`looksLikeMihomoConfig` 退役，统一走 `SubscriptionSniff`；`updateRemote` 用新判定并记录失败原因 |
| `Sources/UI/Config/ConfigPage.swift` | 预览改用直连 fetch + 预校验 + 诊断；本地文件按编码阶梯读取；预览页展示识别结果与警告 |
| `Sources/Model/AppModel+Config.swift` | `selectForApply` 失败时弹诊断；`refreshProviderNodes` 保留每个 provider 的失败原因；新增 `verifyProvider` |
| `Sources/XPC/MihomoClient.swift` | `updateProvider` 解析 `{"message":…}`，抛带原因的 `providerError` |
| `Sources/UI/Subscriptions/SubscriptionsPage.swift` | 卡片错误态 / 原因 badge；修正 base64 文案；保存后验收 |

## 4. 设计细节

### 4.1 下载与解码：`SubscriptionFetch`

```swift
struct RawPayload {
    var text: String          // 已归一（去 BOM、CRLF→LF）
    var status: Int
    var contentType: String?
    var byteCount: Int
    var finalURL: URL?
    var encoding: String.Encoding   // 实际采用的编码，诊断显示
}

enum FetchFailure: Error, Equatable {
    case badURL
    case transport(String)      // 已分类：DNS / TLS / 超时 / 连接被拒
    case http(Int)              // 403 / 404 / 451 / 5xx
    case emptyBody
    case tooLarge(Int)
    case undecodable            // 所有编码都失败
}
```

- **session**：复用 `ConfigStore.session`（ephemeral、`connectionProxyDictionary = [:]`），`ConfigPage` 的 `URLSession.shared` 全部替换。
- **请求头**：`User-Agent: clash.meta`（实现取最短的、机场白名单普遍认得的形态，见 `SubscriptionFetch.userAgent`；若真实语料显示需要带版本号再在 P2 调整），`Accept: */*`，`Accept-Encoding` 交给 URLSession。
- **上限**：4 MB（机场配置典型 30–300 KB；超过即 `tooLarge`，避免把 200 MB 的 ISO 拉进内存）。
- **编码阶梯**：UTF-8（strict）→ 去 BOM 再试 → GB18030 → UTF-16（BOM 判定）→ 失败 `undecodable`。成功时记录实际编码。
- **重定向**：URLSession 默认跟随；`finalURL` 记入诊断（域名脱敏，仅 scheme+host）。
- **失败分类**：把 `URLError.code` 映射成中文（`.notConnectedToInternet` → 「这台电脑当前没有网络」；`.cannotFindHost`/`.dnsLookupFailed` → 「域名解析失败，链接可能写错或需要代理」；`.secureConnectionFailed` → 「TLS 握手失败」；`.timedOut` → 「30 秒内没有响应」）。
- 本模块保留 `raw: Data` 前 8 KB 供诊断预览（**不落盘、不进日志、不写入 manifest**）。

### 4.2 识别：`SubscriptionSniff`（纯逻辑）

```swift
enum ContentKind: Equatable {
    case mihomoYAML          // 含 Clash 顶层键（含 proxy-providers / rule-providers / dns / tun / listeners）
    case shareLinks          // base64 或明文分享链接列表
    case singboxJSON         // 以 { 开头且含 outbounds / inbounds
    case surgeLike           // [Proxy] / hostname= / = ss, 等行
    case htmlPage            // <!DOCTYPE / <html / <head
    case unknownText
    case empty
}

struct SniffResult {
    var kind: ContentKind
    var reason: String        // 人话：「返回的是网页」/「是 sing-box 配置」
    var hint: String?         // 可执行下一步：「改用订阅页添加」/「确认链接是否需要 UA」
    var detail: String?       // 结构化摘要：前 3 个非空行（截断 80 字/行，脱敏）
    var isBase64: Bool
}
```

判定顺序（全部先做归一：去 BOM、CRLF→LF、去空行）：

1. 空 → `.empty`
2. `<` 开头（且非 XML 声明之外）→ `.htmlPage`
3. `{`/`[` 开头且能解析 JSON 且有 `outbounds`/`inbounds` → `.singboxJSON`
4. 顶层键扫描：允许缩进无关的 `key:`，**key 集合扩大**到 `proxies, proxy-groups, proxy-providers, rule-providers, rules, dns, tun, listeners, mixed-port, port, socks-port, redir-port, tproxy-port, external-controller, secret, mode, allow-lan, geox-url, sniffer, profile`；同时接受 flow 顶层（`^\s*\{.*\}$` 且含 `proxies`）→ `.mihomoYAML`
5. base64 解码成功且解出的文本含分享链接 → `.shareLinks`（`isBase64 = true`）
6. 原文含分享链接 → `.shareLinks`
7. 含 `[Proxy]` / `hostname =` / `= vmess,` 等 → `.surgeLike`
8. 其余 → `.unknownText`

关键变化：**判定结果永远带理由**；`mihomoYAML` 不再依赖「零缩进且恰好六个键」，BOM、`proxy-providers:`-only、flow 都不再误判。

### 4.3 应用前校验：`ConfigPreflight`

- 把候选内容写到 `Application Support/ClashHalo/preflight/<uuid>.yaml`（0600，`defer` 删除）。
- 执行内核自带校验（等价于 Settings 事务里那条 `mihomo -t`）：
  `/…/bin/mihomo -d <runtime dir> -f <candidate> -t`
- 捕获 stdout/stderr，按 `yaml: line N: …` 提取行号，取候选文件第 N 行（截断 120 字，`maskSecrets`）作为上下文。
- 判定：
  - exit 0 → 通过（`-t` 成功并不保证端口不冲突，那类问题仍由 reload 报）；
  - exit ≠ 0 且含 `yaml:` → 语法错误，映射中文（见 4.4）；
  - exit ≠ 0 且含 `unsupported proxy type` / `field … not found` → 语义错误，原文 + 建议「该订阅可能使用新版协议，请升级/换源」；
  - 超时（8 s）或二进制缺失 → 跳过校验，标注「未预校验」，不阻断（避免把可用的配置挡在门外）。
- 触发点：配置页预览成功后**自动**跑一次（1 s 级，显示「正在校验…」），失败的配置**禁用**「导入并应用」，但保留「添加到配置列表」（供高级用户编辑修复）。
- 本地文件导入、PDF/文本文件导入同样走这一条。

### 4.4 内核消息 → 中文诊断：`ImportDiagnostics`

```swift
struct ImportDiagnosis {
    var title: String        // 「配置第 2 行的 YAML 缩进不合法」
    var summary: String      // 一句人话
    var lineNumber: Int?
    var lineExcerpt: String?
    var rawMessage: String   // 内核原文（只读、可复制）
    var suggestion: String
    var actions: [DiagnosisAction]   // 查看详情 / 打开 YAML 编辑 / 改用订阅页 / 换个链接
}
```

映射表（首版覆盖真实会撞到的）

| 内核/系统原文 | 中文标题 | 建议 |
|---|---|---|
| `yaml: line N: did not find expected '-' indicator` | 第 N 行的列表写法不合法（`-` 没对齐） | 打开 YAML 编辑，检查第 N 行缩进 |
| `yaml: line N: mapping values are not allowed in this context` | 第 N 行有未加引号的冒号 | 节点名/值里带 `: ` 时必须加引号 |
| `yaml: line N: found character that cannot start any token`（tab） | 第 N 行用了 Tab 缩进 | YAML 只能用空格 |
| `yaml: line N: did not find expected key` | 第 N 行缺少键名 | 检查上一行的冒号与缩进 |
| `cannot unmarshal !!str … into …` | 内容不是 YAML（看起来是网页或文本） | 该链接可能返回登录页/错误页，确认链接或 UA |
| `file must have a 'proxies' field` | 返回的是 sing-box / v2ray 原始 JSON，不是 mihomo 配置 | 在订阅源里选择「Clash / mihomo」格式 |
| `unsupported proxy type: xxx` | 订阅里含有本内核不支持的协议 `xxx` | 升级内核或换源 |
| 我们的 `htmlPage` | 链接返回的是网页，不是配置 | 打开浏览器确认链接是否需登录/带 token |
| 我们的 `.surgeLike` | 这是 Surge / QX / Loon 格式 | 在机场后台切换为 Clash 订阅 |
| 我们的 `shareLinks` 但作为配置导入 | 这是节点链接列表 | 改用「作为订阅添加」，可自动更新 |

### 4.5 订阅（provider）路径

**保存前**：仍以「内核是权威」为原则，但做两件低成本的事：
1. `SubscriptionSniff` 预检 URL（可用开关「添加前检查」，默认开；15 s 超时，失败不阻断，只提示）；
2. 预检为 `.shareLinks` 时展示「识别到 N 个可解析节点（vless 61 · ss 2 …）」，用 `NodeSubscription.renderProviderFile` 的计数作为**预览**，不落盘。

**保存后**：新增 `verifyProvider(name)`：
- 对每个新增/刷新过的 provider 调 `PUT /providers/proxies/<name>`（20 s），成功即确认；
- 失败读 503 `{"message": …}` → `ImportDiagnostics.translate` → 写入 `@Published var providerIssues: [String: ProviderIssue]`；
- 卡片展示原因 badge（「格式不支持」「需要 UA」「链接失效」），刷新 toast 改为「失败 1（格式不支持：此链接是 sing-box 配置）」；
- **不回滚订阅**：坏 URL 保留，用户可以改，不丢列表顺序/分组归属。

**刷新路径**：`refreshProviderNodes` 的 `catch { failed += 1 }` 改为收集 `(name, reason)`；`MihomoClient.updateProvider` 解析 body message 并抛 `MihomoError.provider(name:message:)`。

### 4.6 修正「base64 不能用于订阅」的错误认知

实测内核原生支持 base64 链接列表（§1.5）。因此：
- `SubscriptionsPage.swift:180` 的 help 改为「转为本地订阅（离线保存节点，不依赖订阅源）」；
- 「转为本地订阅」保留为**可选能力**（离线/源不稳时使用），不再作为 base64 订阅的唯一出路；
- `NodeSubscription.swift` 头部「mihomo 拿它当配置会直接解析失败」的注释改为准确表述：「作为 **profile** 导入必须转换；作为 **provider** 内核原生支持」。

### 4.7 本地文件与本地订阅

- 文件读取改成 `SubscriptionFetch` 的同一套编码阶梯（`Data(contentsOf:)` + `decode`），`allowedContentTypes` 增加 `.json`、`.data`（可编辑文本）；
- 补充：非 UTF-8 时在预览里标注实际编码（「按 GB18030 读取」）。
- app 内 YAML 编辑器（`ProfileEditSheet`）保存前也跑 `ConfigPreflight`，失败时保留弹窗并展示诊断（与 `saveAndApply` 的写盘校验互补）。

### 4.8 统一导入入口（消除「两个门」）

`ImportRemoteSheet` 在嗅探后分叉：

| 识别结果 | 默认行为 | 备选 |
|---|---|---|
| `mihomoYAML` 且含 `rules:`/`proxy-groups:` | 作为配置（profile） | 作为订阅（只取节点） |
| `mihomoYAML` 只有 `proxies:` / `proxy-providers:` | 作为订阅（自动更新） | 作为配置 |
| `shareLinks` | 作为订阅（内核原生支持、自动更新）；订阅页另有「离线保存」 | 作为配置（转换后静态） |
| `singboxJSON` / `surgeLike` / `htmlPage` | 阻止，显示原因 + 建议 | 「仍然作为配置导入」（高级） |

标题从「导入远程配置或订阅」改为「导入订阅 / 配置」，并在预览页用一行大字显示识别结论（「这是 Clash 配置 · 62 节点 / 8 分组 / 31 条规则」或「这是节点链接列表 · 62 个节点」）。

## 5. 代码落点清单

| 优先级 | 位置 | 改动 |
|---|---|---|
| P0 | `Sources/UI/Config/ConfigPage.swift:380-410` | 直连 fetch、UA、编码阶梯、嗅探、预校验、诊断弹窗 |
| P0 | `Sources/UI/Config/ConfigPage.swift:488-518` | 本地文件编码阶梯 + 预校验 |
| P0 | `Sources/Model/ConfigStore.swift:66-72` | `download` 改返回 `Result<RawPayload, FetchFailure>`（新 API，旧调用点同步） |
| P0 | `Sources/Model/ConfigStore.swift:307-343` | `updateRemote` 用 `SubscriptionSniff`，失败写 `profile.lastRefreshError` |
| P0 | `Sources/Model/ConfigStore.swift:348-360` | 删除本地判定，统一委托 `SubscriptionSniff`（保留薄包装以减小 diff） |
| P0 | `Sources/Model/AppModel+Config.swift:296` | toast → 诊断弹窗（含行号/原文/建议） |
| P0 | `Sources/XPC/MihomoClient.swift:117-130` + `Sources/Model/AppModel+Config.swift:4998-5002` | provider 失败原因贯通到 UI |
| P1 | `Sources/Model/AppModel+Config.swift:4955-5013` | `verifyProvider`、失败集合、toast 文案 |
| P1 | `Sources/UI/Subscriptions/SubscriptionsPage.swift:139-206` | 错误 badge、文案修正、保存后验收 |
| P1 | `Sources/UI/Config/ConfigPage.swift:301-435` | 统一入口分叉 + 识别结论行 |
| P2 | `Sources/Core/Subscription/ProviderConfiguration.swift` + `ProviderDocument` | 支持 provider `header:`（UA 覆盖），供个别机场使用 |
| P2 | `Sources/Model/ConfigStore.swift` `Profile` | 可选字段 `lastRefreshError`（manifest 向后兼容） |

## 6. 测试方案

**新增纯逻辑套件**（`Scripts/run-tests.sh` 登记，直接编译生产源码）

1. `subscriptionsniff-tests`（`Tests/SubscriptionSniff/main.swift`）
   - 语料目录 `Tests/SubscriptionSniff/corpus/`（全部脱敏、去域名的合成样本，进版本库）：
     - BOM + 正常 YAML、`proxy-providers:`-only、flow 顶层、零缩进列表、首行注释；
     - base64（标准/URL-safe/无 padding/带换行）、明文链接列表、双 base64（应判 unknown 而不是乱解析）；
     - sing-box JSON、Surge 片段、QX 片段、HTML 502 页、空 body、二进制（PNG 头）；
     - 每份语料断言 `kind` + `reason` 非空 + 不崩溃。
2. `importdiagnostics-tests`（`Tests/ImportDiagnostics/main.swift`）
   - 内核原文 → 中文标题/行号/建议（§4.4 全表）；
   - `yaml: line 2: …` 提取行号与行内容；多行消息只取第一条；
   - 脱敏：`?token=…`、超长 base64 段在摘录里被替换。
3. 扩展 `nodesubscription-tests`：`quoteIfNeeded` 边界（纯数字、`yes/no`、尾随空格、名字含 `: `）；
4. `Tests/ConfigPreflight`（可选，不跑内核）：行号提取与候选文件读取用假输出驱动；真实 `mihomo -t` 只在 `Scripts/probe-import.sh` 里跑。

**集成脚本** `Scripts/probe-import.sh`（不进 run-tests，手动/CI 可选）
- 起本地 `http.server` + 沙箱内核（与本次排查同一套），断言：base64 provider 3 节点、sing-box 502 文案、HTML 文案、坏 YAML 行号；不读用户配置。

**手工验收矩阵**（真机）

| 场景 | 期望 |
|---|---|
| 粘贴 base64 `.txt` 订阅 | 预览「节点链接列表 · N 个节点」→ 保存 → 卡片 N 节点 |
| 粘贴带 BOM 的 Clash 机场配置 | 预览「Clash 配置 · N 节点」→ 应用成功 |
| 粘贴 sing-box 链接（两种入口） | 阻止 + 「返回的是 sing-box 配置，请在机场后台选 Clash」 |
| 粘贴 HTML 登录页链接 | 「返回的是网页」+ 建议确认 token/UA |
| 粘贴缺 padding 的 base64 | 成功 |
| 粘贴坏缩进 YAML | 预览即报「第 2 行 `-` 未对齐」，禁用应用，可「添加到列表」后手动修 |
| 断网/域名错 | 「域名解析失败」而非「不是 YAML」 |
| 内核没起时应用 | 现有「以新配置启动内核」路径不变 |

## 7. 分期与验收

**P0（本版必须）**：直连 fetch + UA + 编码 + 嗅探带理由、应用前 `mihomo -t` 预校验与中文诊断、`updateRemote` 判定修复、provider 失败原因贯通、错误文案修正。

**P1**：统一入口分叉、保存后 `verifyProvider` 与卡片错误态、诊断弹窗「复制诊断」、刷新 toast 带原因、本地文件编码。

**P2**：provider `header:`/UA 覆盖、`Profile.lastRefreshError` 持久化、方言适配（Stash `proxy-providers` 变体等，视真实语料再定）。

**验收标准**
1. §6 手工矩阵全绿；
2. 新增两套纯逻辑回归 + 扩展 nodesubscription 全绿，`bash Scripts/run-tests.sh` 无新增红；
3. Debug 构建通过；`mihomo -t` 预校验单次 ≤2 s（实测 1.05 s）；
4. 失败路径不写 `config.yaml`、不改 `activeID`、不动运行中的内核；
5. 诊断与日志不含真实订阅 URL/token/密码（沿用 `ProviderOperationError` 的「不携带配置」原则）。

## 8. 风险与回退

| 风险 | 缓解 |
|---|---|
| 预校验 1 s 延迟 | 仅导入预览触发；显示「正在校验…」；超时跳过 |
| `mihomo -t` 会读 geo 库，坏网络下可能慢 | `-t` 不下载 geodata（实测 1 s）；8 s 超时即跳过，不阻断 |
| 预检 UA 与内核 UA 不一致，结论可能相反 | 预检失败只提示、不阻断；内核 POST 验证才是权威 |
| 预检拉取 = 双倍流量 | 4 MB 上限 + 仅订阅添加时一次；可关闭 |
| 误判合法配置为不支持 | 判定只用于**建议**；「仍然作为配置导入」始终保留（高级） |
| 删除 `looksLikeMihomoConfig` 影响刷新逻辑 | 保留同名薄包装委托新判定，逐步删调用点；回归套件先覆盖旧行为 |

**回退**：全部改动集中在新模块 + 五个调用点；不改数据格式（P2 的 `lastRefreshError` 为可选字段）。回退只需恢复调用点。

## 9. 待确认（review 时决定）

1. P0 是否包含「订阅保存后 PUT 验证」？它会让保存后最多多等 20 s（可后台异步 + 卡片进度），但这是「机场节点失败可见」的唯一可靠来源。
2. 统一入口的默认行为是否按 §4.8 的表？尤其「只有 proxies 的 YAML → 默认建订阅」会改变现有用户预期。
3. `User-Agent` 默认值取 `clash.meta ClashHalo/<ver>` 还是仿照某个客户端（部分机场按 UA 白名单返回不同格式），是否需要 P2 才暴露自定义。
4. 预校验为 P0 还是 P1：它把「YAML 解析错误」从应用期提前到预览期，但会加 1 s 等待与一次临时文件写盘。

## 10. 实施记录（P0，2026-12-04）

§9 的四个问题按「P0 全部修复」处置：预校验归入 P0（复用既有 `-t` 通道，实测 1.05 s）；
「保存后 PUT 验证」、统一入口分叉、自定义 UA 仍留 P1/P2。落地如下。

**新增（`Sources/Core/Subscription/`，均纯逻辑、无 UI、无进程）**

| 文件 | 职责 | 回归 |
|---|---|---|
| `SubscriptionSniff.swift` | `normalize`（BOM / CRLF）、`detect` 返回 `Kind + reason + hint + detail`、`isClashConfig` 顶层键唯一口径、`SecretMask` | `subscriptionsniff-tests`（35） |
| `SubscriptionFetch.swift` | 直连 ephemeral session（`connectionProxyDictionary = [:]`）、UA `clash.meta`、4 MB 上限、编码梯子 UTF-8 → UTF-16 → GB18030/GBK、`SubscriptionFetchFailure` 分类与中文文案 | 随 `importdiagnostics-tests` 编译 |
| `ImportDiagnostics.swift` | 内核/抓取/识别错误 → 中文 `Diagnosis`（行号、出错行、原文、建议）、`lineNumber`、`excerpt` | `importdiagnostics-tests`（44） |

**改造**

- `ConfigStore`：`fetchPayload(_:)` 成为唯一抓取入口（`download` 删除）；`updateRemote` 返回
  `ProfileRefreshOutcome{ok, failed(String)}`，按识别结果分支（YAML / base64 转换 / 空 / 网页 / sing-box / Surge），
  `looksLikeMihomoConfig` 委托 `SubscriptionSniff.isClashConfig`；`normalizedForProfile` 先归一 BOM/CRLF。
- `NodeSubscription`：`detect` 委托识别器；文件头注释纠正「内核不认 base64」的旧结论。
- `MihomoClient.updateProvider`：把 503 正文的 `message` 解析成 `MihomoError.provider`（原来是裸状态码）。
- `AppModel+Config`：`refreshProviderNodes` 把原因写进 `providerIssues`，toast 带第一条原因；
  `convertProviderToLocalFile` 改用 `fetchPayload` 并给出「为什么不能转换」；reload 失败 toast 换成中文诊断。
- `ConfigPage`：两个导入弹窗改为「抓取 → 识别 → 预览 → 内核预检」；预检 `.invalid` 时禁用「导入并应用」
  但保留「添加到配置列表」；新增 `ImportDiagnosisSheet`（可复制诊断）。
- `SubscriptionsPage`：订阅卡片显示失败原因（`providerIssues`），节点数在失败时显示「未加载」，
  修正「mihomo 不认 base64」的错误文案。

**验证**：`bash Scripts/run-tests.sh` 45 套全绿（新增 2 套、`nodesubscription-tests` 扩到 81 断言）；
Debug 构建通过。未做真机手工矩阵（§6），需在下次发版前按表手工走一遍，尤其「GBK 编码的本地配置」
与「内核未起时导入」两条。
