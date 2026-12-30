# AGENTS.md

本文件给后续 AI 编码代理使用。进入本仓库后，先读本文件，再按需读 `README.md`、`CHANGELOG.md` 和相关源码。

当前主干：`main`，产品版本 **v1.8.2**（`MARKETING_VERSION`，与 `Sources/Info.plist` 的 `CFBundleShortVersionString` 同源），构建号 **176**（`CURRENT_PROJECT_VERSION`），Helper **1.0.37**（`kSharedHelperVersion`，`Helper-Info.plist` 的 `CFBundleVersion` 同值）。Release tag `v1.8.2` 指向 `chore(release): prepare v1.8.2` 发布构建提交；`main` 上的后续 CI/扫描脚本提交不 bump 产品版本，`make.sh` 打包时才自增 `CURRENT_PROJECT_VERSION`。

## 项目概览

这是一个 macOS 14+ 原生 SwiftUI 代理客户端。项目名、Bundle ID、数据目录、Helper 服务和用户可见品牌统一为 **ClashHalo**。旧版 `ClashPow` 只应出现在迁移或清理兼容代码中。

应用直接编排官方 `mihomo` 内核，没有 Swift Package manifest，主要通过 `ClashHalo.xcodeproj` 构建。

分层：

- GUI：SwiftUI / AppKit / Combine，入口 `Sources/App/ClashHaloApp.swift`
- 状态：`AppModel`（`@MainActor`）是中心状态与生命周期编排器，按领域拆扩展文件
- 内核/API：`EngineControl` 管进程、配置、TUN/root；`MihomoClient` 调 mihomo REST/WebSocket
- 特权：`XPCManager` 与 `Sources/Helper/main.swift` 通信，处理系统代理、root 启动 mihomo、网关转发、静态路由与 zombie TUN 物理清理

## 关键路径

- `Sources/App/`：App 入口、窗口、菜单栏、主路由
- `Sources/Model/`：核心状态、配置/订阅、连接和代理业务
  - `AppModel.swift`：共享状态、生命周期（**启动时优先** `checkAndUpgradeHelperIfNeeded`）、网络/睡眠监听、bypass 自愈、TUN/网关健康巡检、自动更新
  - `AppModel+Config.swift`：配置切换、`refreshConfigs`、系统代理/TUN/网关切换、`withEngineBusy`；**网关开关不从 config 推断**
  - `AppModel+Proxies.swift` / `AppModel+Connections.swift`：代理与连接；`updateGatewayDevices` 聚合 LAN 客户端
  - `Models.swift`：`NetScanner`（含 `mihomoTunInterface` / `hasDownedMihomoTun`）
  - `Coexistence.swift`：utun 共存。分层取证检测 VPN 对端（守护进程 + IP 段，未知厂商退化为通用 peer）、`route-exclude-address` 归属追踪（自动条目可撤回，用户手写条目不动）、指纹门控。**`PATCH /configs` 对嵌套对象是整块替换不是深合并**，改 `tun` 任何字段都必须走 `tunPatchBody()` 重述完整块，否则 `enable` 会被打回 false；DNS 层无法安全 PATCH，只经 `dnsAdvice` 写日志。
    **路由采集必须过滤**（`routesByInterface`）：对端的接口作用域路由（`I` 标志）全局不承载流量，把它重装成非作用域静态路由等于凭空制造劫持；链路专用前缀与本机直连网段一律不得指向隧道。判据在 `PeerRouteGuard`（`HelperProtocol.swift`，GUI 与 Helper 共用），Helper 侧二次拦截并回收孤儿路由
  - `ConfigStore.swift`：订阅 manifest；URL 存 Keychain
  - `TunnelDNSLedger.swift`：系统 DNS 重定向的唯一记账属主（纯逻辑、无 MainActor、零 impure 依赖；**跨 await 的 redirect/restore/restoreAll 事务由内部 `txnLock`（AsyncLock）严格串行，`store`/`driver` 与四键快照读写由 `stateLock`（NSLock）原子保护**，禁止绕过互斥直接并发调用底层 apply 逻辑）。`.tun` / `.proxy` 双属主各持独立 service pin + 快照，pending→committed 两段式，恢复失败保留账本；生产适配器 `EngineControlDNSDriver` 在 `EngineControl.swift` 末尾，回归套件 `Tests/DNSLedger`（dnsledger-tests）钉住 5 条不变量；排查用 `grep '\[DNSLedger\]' ~/Library/Logs/ClashHalo/app.log`
- `Sources/XPC/`：
  - `HelperProtocol.swift`：XPC 协议 + 共享常量 `kSharedHelperVersion` / `kProxyBypassDomains`
  - `EngineControl.swift`：内核与配置热补丁、Helper 升级（`runAdmin(prompt:)` 预授权说明）、系统代理/DNS
  - `ProxyManager.swift`：系统代理、exclude routes、`cleanupTUNResidual`
  - `XPCManager.swift`：连接、超时包装、`installDaemon`/`upgradeDaemon` 预检与 stage 安装、`callCleanupTUNResidual`
  - `MihomoClient.swift` / `KernelManager.swift`
- `Sources/Helper/main.swift`：特权 Helper 入口、客户端鉴权、`routesLock` 保护的路由状态
- `Sources/UI/`：SwiftUI 页面；`DesignTokens.swift` 是设计系统真相源；侧栏「网络拓扑」对应 `UI/SDWAN/SdwanPage.swift`
- `Sources/MCP/`：内置 MCP ServerP0 只读 + P1 `operate` 写工具 + P2 `privileged` 工具（TUN/网关/内核重启/僵尸自愈/直连排除/自愈巡检），统一审批（远程 privileged 强制确认，TTL 由 `mcp.approval.ttl` 控制）、回执验收与撤销（操作记录持久化到 `mcp-operations.json`，0600，跨重启可撤销）。纯逻辑在 `MCPProtocol/MCPPolicy/MCPTools/MCPServer.swift`（`mcp-tests`），传输在 `MCPTransports.swift`（UDS + 可选 HTTP，`mcptransport-tests`）；App 集成 `Sources/Model/AppModel+MCP.swift`（私有自愈方法的薄包装在 `AppModel.swift` / `AppModel+Config.swift` 末尾），设置页「设置 → AI 接入」与审批浮层/横幅在 `Sources/UI/Settings/MCPSettingsSection.swift`。入口 `ClashHaloMain` 在 `--mcp-stdio` 时走 stdio 桥。MCP 不直连 mihomo REST/Helper；所有写/特权工具必须经 AppModel 命令层与作用域校验，不得绕过 `TunnelDNSLedger` / `RouteExclusionMerge` / `TUNEnableGate`。停止服务必须先 `core.shutdown()` 再断开连接；限流在创建审批之前、按令牌计；`await` 之后要按 id 重新查找操作记录，不得沿用旧下标；规则撤销只写 `rules:` 块并校验 `profile_id`
- `.github/workflows/ci.yml`：CI 在 push 到 `main` 或 PR 时于 `macos-15` 执行 Debug/Release 构建（`CODE_SIGNING_ALLOWED=NO`）、`run-tests.sh`、`audit.sh --no-tests` 与 `design-audit.sh`
- `Sources/Core/RuleValidator/`、`Sources/Core/YamlEditor/`：规则编辑与行扫描 YAML；`Sources/Core/LogTail.swift` 是读日志末尾的唯一入口（内核日志没有大小上限，禁止整份读入）
- `Resources/Panels/zashboard/dist/`：内置 Zashboard
- `Resources/Kernel/mihomo`：**内置 mihomo 内核的真相源**（arm64，版本由 `make.sh` 的 `MIHOMO_VERSION` pin）。`make.sh` 与 `Scripts/build-debug.sh` 都从此处复制到 `Contents/MacOS/mihomo`，离线构建可复现；升内核时替换本文件并同步 `MIHOMO_VERSION` / `MIHOMO_SHA256`
- `Docs/GatewayGuide.md`：局域网网关文档
- `Scripts/build-debug.sh`：Debug 构建并**嵌入 Helper 与内置内核**（纯 `xcodebuild` Debug 不会带它们）
- `make.sh`：本地 Release 打包主脚本（会自增 build、构建 Helper/App、内置内核与资源、ad-hoc 签名、生成 DMG）
- `.githooks/pre-commit`：secret 扫描 + UI 设计系统漂移警告

## 构建与验证

```bash
xcodebuild -project ClashHalo.xcodeproj -scheme ClashHalo -configuration Debug build
xcodebuild -project ClashHalo.xcodeproj -scheme ClashHalo -configuration Release -derivedDataPath .build clean build
bash make.sh
```

注意：

- 不要用 `make.sh` 做普通验证；它会改 `CURRENT_PROJECT_VERSION`，并把 DMG 拷到 `~/Desktop`。内核优先取仓库内 `Resources/Kernel/mihomo`，只有该文件缺失/版本不符时才从 GitHub 下载兜底
- 没有 XCTest target，但有纯逻辑回归套件（见下）；核心逻辑至少 Debug build，涉及 Helper/TUN/打包再跑 Release
- 除非任务明确要求，不要安装/卸载 Helper，不要打开 TUN，不要改本机系统代理/DNS/LaunchDaemon

### 回归测试

```bash
bash Scripts/run-tests.sh                # 全部 Swift 套件 + kernel-defaults / kernel-manifest / design-audit 三项预检
bash Scripts/run-tests.sh --only tun     # 只跑名字含 tun 的
bash Scripts/design-audit.sh             # 9 项设计/并发门禁扫描
bash Tests/DesignAudit/main.py           # 115 个固定边界用例 + swift-frontend AST 随机 fuzz 对拍（默认 4000 条）
bash Scripts/tun-exclusion-test.sh       # L1：排除表多源合并 + 归属记录（--apply 会真实 PATCH 一轮并还原）
bash Scripts/audit.sh                    # 独立审查：基线后身份/敏感值 + 全历史凭据 + 全量回归；--no-tests 只查隐私
```

原则：Swift 套件**直接编译生产源码**，绝不在测试里重新实现规则。每个 `Tests/<名>/main.swift` 用 `swiftc -O` 连同对应 `Sources/` 文件编译运行；`design-audit` 预检是 `Tests/DesignAudit/main.py` 脚本自测（测试对象就是扫描器本身，含对真实 `swift-frontend` AST 的随机对拍）。

- **`Scripts/audit.sh` 是独立审查入口**：扫描基线 `PRIVACY_BASELINE`（当前 `6863baf`）之后的提交/tag 身份与新增 diff 敏感值（shallow checkout 回退检查 HEAD），并全量扫描历史凭据形态、工作区 tracked 文件敏感值与 `git fsck` 对象健康，再接全量回归。`--no-tests` 只跑隐私段。发现新敏感值形态时追加到脚本头部 `PRIVACY`/`SECRET`（可移植 ERE，禁用 `\b` 与前瞻；被审查字面量碎片拼接防自匹配）。
- 退出码：全绿 0，任何 FAIL / COMPILE-ERROR / 缺文件都是 1；单套失败不中止其余套件。
- `Tests/` 纳入版本管理；不得把 `Tests/` 加回 `.gitignore`（仅忽略误留的编译产物）。
- 新增纯逻辑模块（无 UI、无进程管理、无 MainActor）必须在 `Scripts/run-tests.sh` 里用 `add_suite` 登记，未登记的套件不会被执行。
- 断言不得依赖开发机的实时状态（网卡、网段、路由、已装应用）。`RouteGuard` 里那条「识别出 en0 的 10.123.0.0/24」曾让整套测试在换网络后必红——测的是笔记本，不是产品。
- 规则编辑相关的两套：`rulevalidator-tests` 钉住目标存在性校验的三种状态（存在则放行 / 不存在则中文拦住并带上原目标名 / 拿不到数据必须放行）；`providerusage-tests` 同时钉住 `ProviderUsage.groupNames` 的扫描口径（只认 `proxy-groups:` 块里 2 空格缩进的 `- name:`，不把 provider/rules 里的同名文本算进来）。

## 运行时数据与系统影响

运行时写入：

- `~/Library/Application Support/ClashHalo/config.yaml`
- `~/Library/Application Support/ClashHalo/profiles/`
- `~/Library/Application Support/ClashHalo/bin/mihomo`
- `~/Library/Application Support/ClashHalo/kernels/`

特权安装：

- `/Library/LaunchDaemons/com.clashhalo.helper.plist`
- `/Library/PrivilegedHelperTools/com.clashhalo.helper`
- `/Library/Logs/ClashHalo/`

退出清理在 `AppDelegate.performCleanup()`：`killall -9 mihomo`、必要时恢复 DNS、清系统代理。这里改动必须非常克制，避免退出后断网。

## 架构约定

- `AppModel` 是 `@MainActor`；UI 状态更新留在主 actor
- `AppModel.swift` 只放共享状态与生命周期；新业务优先进现有扩展文件
- 用户触发的长耗时内核操作走 `withEngineBusy` / `engine.isBusy` 串行化；调用方必须等待结果的路径（互斥回退、启动重载）用 `awaitEngineIdle`——`withEngineBusy` 是 fire-and-forget，busy 时直接丢 body
- **自动 teardown 例外**：`verifyTUNConfig` 与 `refreshConfigs` 的 TUN 自愈路径必须**手工**持有 `engine.isBusy` + `tunAutoTeardownInFlight`，并用 `defer` 单点复位；不要用 `withEngineBusy`（fire-and-forget 会在 teardown 完成前过早放行用户 toggle）
- 任何 `engine.isBusy = true` 后的 `await` 路径都必须 `defer { engine.isBusy = false }`，防止 `CancellationError` 把锁永久卡死（见 `handleNetworkChange`）
- `MihomoClient.applyController(fromConfigAt:)` 从当前 `config.yaml` 发现 controller；不要硬编码 `127.0.0.1:9092`
- **改写 `dns:` / `tun:` 块的唯一入口是 `YamlConfigBlocks`**（`yamlconfigblocks-tests`，会用内置内核 `-t` 验证产物）。它支持任意缩进、单行 `{…}`、带引号的键；禁止再写假定 2 空格缩进的行替换，那会把合法配置改坏。遇到别名、标签等不能安全改写的形态时原样保留
- **关系统代理前先过 `SystemProxyOwnership`**（`systemproxyownership-tests`）：判断精确到「服务 + 协议」，只关本实例端口或被明确拒绝连接的端口（探测超时不算），且要覆盖离线网卡；网卡上混有别人的代理时不得调用 Helper 整张关闭；是否关成只认最终读回
- **关闭网关一律走 `closeGatewayConfig`**，按 `GatewaySnapshot`（`gatewaysnapshot-tests`，存在 UserDefaults，跨重启有效）还原开启前的原文；没有快照时也必须收回 `allow-lan` 与 `0.0.0.0` 的 DNS 监听；整份重载成功且读回一致才算收回，否则置 `closePending` 由后续刷新重试（内核接口读不到也改不了 `dns.listen`）
- **`refreshConfigs` 的并发合并由 `RefreshCoalescer` 负责**（`tunsessionstate-tests`）：刷新过程中再次刷新会就地执行，不得改成等待当前这一轮，否则会等自己而卡死。用户自己填的 `interface-name` 由 `TunEgressRecord` 保存，TUN 关闭后还原
- **查找本应用内核进程的唯一入口是 `KernelProcessTable`**（`kernelprocess-tests`，GUI 与 Helper 共用）：返回 `nil` 是「查询失败」，不是「没有内核」，调用方必须分开处理；`KernelProcessProbe.lookup()` 的 `.unavailable` 同理。识别规则只写在 `isManagedKernel`：root 内核是从 `KernelTrust.rootRepoDirectory` 执行的副本，只匹配用户目录的 `bin/mihomo` 会让内存看门狗和退出检测对 root 内核完全失效（v1.7.0~v1.8.1 的实际回归）
- **主动停止内核必须成对触发 `engine.onDeliberateStop`**：切换内核不持有 `isBusy`，不标记就会被 1 s 存亡探针当成意外退出，触发 DNS 回滚与断线处理。检测到意外退出后只还原 DNS、关闭失效代理并等待内核恢复，不自动重启内核
- **以 root 修复数据目录属主只能走 `DataDirectoryOwnership`**（`helpersecurity-tests`）：该目录由普通用户控制，禁止改回 `chown -R`，那会被硬链接或软链骗去改系统文件。停止 root 内核后、启动前各做一次
- 睡前开着的功能记在 `SleepIntent`（`sleepintent-tests`）；新增用户开关时，手动关闭要调用 `userTurnedOff`，否则唤醒恢复会把它再打开
- 备份文件按不可信输入处理：配置标识先过 `BackupService.hasSafeProfileIDs`，偏好只恢复 `restorablePreferences`
- 配置编辑大量使用轻量行扫描，不是完整 YAML parser。改动时保持 `EngineControl.readConfigFile`、`proxyProviders`、`ConfigStore.preview`、`YamlRuleASTEngine` 行为一致
- **策略组名的唯一解析是 `ProviderUsage.groupNames(in:)`**（`proxy-groups:` 块行扫描，剥引号与行尾注释）。`parseProxyGroupsOrder`（代理组排序）与规则表单的目标校验都复用它；不要再写第三套「组名从哪来」的正则——旧实现会把行尾 `# 备注` 一起吃进组名
- **订阅 → 策略组归属的唯一写盘入口是 `ProviderGroupBinding.rewrite`**（纯逻辑，`providergroupbind-tests`）。`EngineControl.writeProxyProviders` 只负责重建 `proxy-providers:` 块 + 规则引用清理，然后按 `memberships` / `renamed` 调它；禁止再在写盘函数里手写第二套 `use:` 逻辑。改名必须传 `renamed`（旧名→新名）——旧实现把改名当删除，新名没人补回，订阅会静默退出所有组。`include-all-providers: true` 的组不写 `use:`；取消到组空仍由 `injectDirectFallback` 补 DIRECT。订阅刷新（内核 `PUT /providers` / 刷新本地订阅）只拉节点，禁止走 `saveProxyProviders`。
- **规则目标存在性校验的唯一入口是 `ValidationService.validate(node:knownTargets:)`**，目标名集合唯一来源 `AppModel.ruleTargetNames`（内核 `/proxies` 的策略组与节点 + `config.yaml` 里的组 + 内置 `DIRECT`/`REJECT`/`REJECT-DROP`/`PASS`）。判定权威是**写盘的目标文件**而不只是运行态：手改 `config.yaml` 新增组、还没 reload 时也要能保存。三条不可丢的边界：①集合为空 = 拿不到数据 → **跳过**校验（不是「全都失效」）；②目标可以是节点名（mihomo 允许规则直接指向节点）；③只有 `PROXY` 动作需要目标，`DIRECT`/`REJECT` 上的残留组名不参与判定
- `AppModel.ruleTargetNames` 会**读一次 `config.yaml`**（约 34 KB 行扫描）。只在**打开规则弹窗那一刻**求值并存成快照（`RulesPage.RuleEditTarget` / `ConnectionsPage.RuleEditContext` 的 `knownTargets`），禁止放进 `body` / sheet 闭包——连接页 1.5 s 一轮刷新会把它变成反复读盘
- `ConfigStore` 把订阅 URL 存 Keychain，manifest 会清空 URL。禁止把真实订阅/节点/token 写进仓库

## 性能 / 动效 / 反馈约定

- 动效常量走 `DS.Motion`（`press` / `toast` / `micro` / `hover` / `numeric` / `chart` / `flow` / `toastHold`）并经 `DS.Motion.resolve(..., reduce:)`；禁止页面内魔法数 duration 与装饰性 `repeatForever`
- 路由与 `DSSegmentedControl` 不加自定义大动画 / 弹簧滑块（见 `Docs/design.md` §7）
- Toast 唯一通道：`showToast(_:kind:)`；单条替换 + dismiss Task 取消，防止连弹被旧 timer 清掉
- 主窗口 toast 在 detail overlay；菜单栏顶栏副标题行复用 `AppModel.toast`（主窗口不可见时仍可见）
- `engine.isBusy` 必须可感知：主开关 Toggle busy 时 disabled；不要只靠 toast 解释
- Progress：表单用 `.small`；密集 chrome 用 `.mini` + `DS.Progress.miniScale`
- 前台轮询分层：`refreshConfigs` 事件驱动 + 60s 慢兜底；网关设备 `/connections` 3s（网关设备列表在屏时 1s）；连接页 WebSocket + 5s 兜底 Timer；后台 30s；**禁止** DnsPage 等再起独立连接轮询
- 高频 `@Published` 写入前做等值短路（`mode` / `tunOn` / totals / `gatewayDevices` / `dash` / `activeConnectionsCount` / `closedConns` / `rules` / `version`）
- **App 内存警卫唯一入口是 `enforceAppMemoryGuard()`**（`AppModel+Connections.swift`）：软档 260MB / 硬档 380MB（RSS 口径，按实测 146MB 空载稳态 + 235MB 系统代理峰值校准），内部 15s 限频，徒劳退避（连续 3 次无效即暂停），启动 30s 宽限窗（突发期只观察不裁剪，启动完成时打 RSS 采样日志）。**新增任何连接快照消费方都必须调它**。禁止再写第二份内联阈值判断
- **内核内存看板口径统一用真实 RSS**（`KernelRSS.swift`：`ps` 按可执行路径匹配，规则见 `KernelProcessTable.isManagedKernel`，因为 `proc_pid_rusage` 跨 uid 读 root 内核是 EPERM）。mihomo 的 `/memory` 与 `/connections` 的 `memory` 字段是**同一个值 = Go 堆 inuse**（2026-09-28 同刻三方对拍：`/memory` == `/connections.memory` == `ps` RSS == 273.2 MiB，零差）。它不是假数字，但**在 macOS 内存压缩时会高于常驻**（9-16 实测 Go 堆 363MB 而常驻仅 148MB）。选 RSS 的理由是：看门狗的动作只能影响常驻量，且与活动监视器同口径。内核不可测（重启窗口 `ps` 查不到）时只更新显示、**不进看门狗**，否则 0 会被判成一次有效下降并吞掉待结算判定、打出假日志
- **静默连接判死阈值只写在 `StaleConnectionWatch`**（armed 2h / 绝对 12h，TCP only），**分级只写在 `KernelMemoryGuardPolicy`**（380MB 回收 / 500MB 加清缓存 / 徒劳 3 次暂停）。阈值必须定在**实测地板之上**：TUN 开启的全新内核实测 316~330MB 平稳，首版 320MB 定在地板之下（那是拿 9-16 的 TUN 关闭态 145MB 标定的），结果每次开机空转三轮后暂停、要到 394MB 才重新武装——早期累积阶段恰好最不可用。看门狗**不做自动重启内核**：那是唯一用户会感觉到的动作，兜不住时提示人工处理。2026-09-28 事故：六天待机攒出 1039 条 TCP 尸体（合计只走 1.2MB）撑到 RSS 426MB，根因是设置页「禁用 Keep-Alive」被开（`disable-keep-alive: true`，用户开关不是订阅默认）+ mihomo 对代理 TCP 无空闲超时 + App 从不按年龄回收
- 连接热路径（`onConnections` / `recordHistoryOnly` / `fetchConnectionsSnapshot` 解码）必须包 `autoreleasepool`；`cachedConns` 走 `clampConnectionCaches()` 上限，截断前先按速率排序且 `activeConnectionsCount` 先赋值（计数不受截断影响）
- 流量 sparkline series 仅在 `route == dashboard` 或菜单栏可见时追加；默认 `trafficRefreshInterval = 2s`
- **内核下载/检查必须直连**：`KernelManager` 使用 `connectionProxyDictionary = [:]` 的 ephemeral session，禁止经系统代理访问 GitHub
- **订阅下载是「直连优先 + 系统代理回退」，不是强制直连**：`SubscriptionFetch.fetchWithProxyFallback` 先直连，遇传输层失败或 HTTP 403 自动用跟随系统代理的 session 重试一次（见 `SubscriptionFetchTests`）；HTML 网页 / 空内容 / sing-box / Surge 不进入系统代理回退。
- **热重载必须钉住活内核控制面**（`KernelStartupPlan.pinningLiveController` + `EngineControl.setConfig`）：mihomo 的 `PUT /configs?force=true` 不重绑 `external-controller`、不换 `secret`（v1.19.34、v1.19.36 实测）。写 `config.yaml` 后 reload 前必须把当前内核已确认的端口与 secret 写回文件，否则 App 会按磁盘新端口/新密钥连一个仍听旧端口的活进程，永久报 `-1004` 且 `userProcess.isRunning` 挡住重拉。`EngineControl.ensureKernelHashRegisteredWithHelper` 只给「字节等同签名内 App 内置 `mihomo`」的内核走 `custom: false` 官方补登记；`custom` 信任库仍只服务用户显式确认的自定义内核。`installDaemon` 合并而非覆盖 `kernel-manifest.json`。
- **打包顺序铁律（`run-tests.sh` 有 `preflight_kernel_manifest_order` 预检）**：`make.sh` / `Scripts/package.sh` / `Scripts/build-debug.sh` 必须**先 `codesign` 内置 `mihomo` → 再 `shasum` 生成 `kernel-manifest.json` → 最后签外层 App**；`make.sh` 预 DMG 门禁校验 manifest 与签名后二进制哈希一致（签名会改写 Mach-O，先算后签导致 v1.8.0 首装 root 启动 100% 被拒）。
- **与其他代理客户端（如 Clash Verge Rev）共存的边界**：启动避让被外部进程占用的 `external-controller` / `mixed-port`（`avoidForeignPortConflicts`）；内核没有 REST 关停接口（`POST /shutdown` 返回 404），停止内核只对本 App 的 managed kernel 发信号或走 Helper；关系统代理（`setSystemProxy(enabled:false)` 与 `performCleanup`）先核对 SCDynamicStore 当前指向的回环端口是否为本实例端口，绝不把 Verge 的系统代理关掉。开系统代理**不自动开 `allow-lan`**，局域网共享只由「允许局域网连接」或网关模式触发。Helper 在客户端退出后清理代理走 `LoopbackProxyCleanup`（`systemproxy-tests`），按「服务 + 协议」判断，只关本应用端口或明确拒绝连接的端口，禁止再对全部网卡一刀切。
- **导入页 YAML 编辑器与导入兜底**：统一入口 `Sources/UI/Config/YamlImportSheet.swift`（`ImportRemoteSheet` / `AddLocalSheet` 转发到 `YamlImportSheet`），编辑器组件 `YamlEditorView.swift`（行号自绘 gutter，不用 `NSRulerView`）；预览计数与格式化/自动命名导出纯逻辑在 `Sources/Core/YamlEditor/YamlTextTools.swift`（组名仍走 `ProviderUsage.groupNames`）。行扫描未命中白名单键但 `SubscriptionSniff.looksLikeStructuredYAML` 为真的内容，交 `mihomo -t` 预检（并发读管道 + 12s 硬超时，超时归 `.unavailable` 不阻塞）；所有导入/预检/导出成败必须 `logKernel` 写入启动日志，禁止静默 `return`。
- **Geo 资产（MMDB/GeoSite）格式校验唯一入口是 `GeoAssetValidator`**（`Sources/Core/RuleValidator/`，回归 `geoassetvalidator-tests`）：MMDB 必须含 MaxMind 二进制元数据魔数（`\xAB\xCD\xEF"MaxMind.com"`，扫文件尾 512KB），`.dat` 走 GeoSite protobuf 启发式；**按字节大小判断一律无效**——v1.8.1 之前打包把 1.28MB 的 GeoIP.dat 误名成 `geoip.metadb` 内置，内核每次 `MMDB invalid` 删掉重下，离线首装必挂。`installGeoAssets` 只用格式验证通过的内置库修复，本地已有有效 `Country.mmdb`/`country.mmdb` 时优先复用（mihomo 三文件名互为回退）；`make.sh` 打包下载真 MMDB（带缓存）并在预 DMG 门禁校验魔数，同时内置 `Country.mmdb` 别名。
- **控制器端口归属判定不得依赖非 root `lsof` 的可见性**：macOS 非 root 进程的 `lsof -iTCP:` **看不到 root 进程的 socket**（返回空、exit 1），据此判断「端口不属于本 App」会把自家 root 内核误拒（v1.8.1 build 173 前的实盘事故：每 3s 刷「拒绝接入端口」、界面永久「未连接」）。归属判定唯一实现是 `KernelStartupPlan.isOwnedController`（`kernelstartupplan-tests`）：优先密码学证明（正确 secret 200 + 错误 secret 401/403），lsof 列出明确 PID 时按 managed 集合判断，lsof 为空且进程表有本 App 内核时保守信任。`selectForApply` 失败回滚**必须原样写回备份字节**（不得再走 `engine.setConfig`/`hardenControllerConfig` 重新生成 secret——热重载不换内核 secret，重生成即磁盘与内核密钥永久分叉）；`MihomoClient.reloadConfig` 遇 401/403 用 `confirmedSecret` 重试并把磁盘 secret 对齐。跨机器导入配置带 `interface-name` 时，导入预览用 `ImportDiagnostics.interfaceNameMismatchWarning` 给黄色预警，不阻断导入。
- **内核切换顺序**：下载解压暂存 → 临时关系统代理 → `stopKernel`（`callStopMihomo` 硬超时）→ 换 bin → 启动 → `waitForKernelReady` → 成功才恢复代理；禁止先停核再下载
- **单一身份内核（v1.1.7）**：Helper 可用时内核**一律以 root 启动**（启动、系统代理、TUN 同一身份）。混用 root/用户态会把数据目录属主撕裂——root 会话留下 `cache.db` / `providers/` / `ruleset/` / `ui/` 归 root（0755），之后用户态内核只能读不能写，导致 `store-selected`、`geo-auto-update`、订阅与规则集刷新**静默失效**
- **启动身份 ≠ 升级重启**：`ensureRunningAsync(preferRoot:allowRootUpgradeRestart:)` 把两者拆开。**冷启动**可以直接以 root 起（廉价）；**把运行中的用户态内核重启成 root** 很贵（全量重载），只有 TUN/网关传 `true`，系统代理传 `false`（它只需 mixed-port，这正是 v1.1.4 修过的「开关卡死」）

## Helper / TUN 高风险边界

涉及这些文件时做小步、可解释改动：

- `Sources/XPC/XPCManager.swift`
- `Sources/XPC/EngineControl.swift`
- `Sources/XPC/ProxyManager.swift`
- `Sources/XPC/HelperProtocol.swift`
- `Sources/Helper/main.swift`
- `Sources/Model/Models.swift`（`NetScanner`）
- `Sources/Model/AppModel.swift` / `AppModel+Config.swift`（自愈与并发）

必须保留的安全与路由规则：

- Helper 只接受 ClashHalo `.app` 客户端；旧 ClashPow 路径仅迁移兼容
- root 启动 mihomo 只允许 canonical kernel path
- `installDaemon()` 生成 LaunchDaemon plist；不要再维护第二份打包时 plist 真相源
- **安装/升级前必须校验 App 内 Helper 源二进制**；`set -e` + stage→bootout→mv，禁止 `cp` 失败后仍 `bootout` 旧服务
- `checkStatus()` 同时要求 plist **与** `/Library/PrivilegedHelperTools/com.clashhalo.helper` 存在；仅 plist 不算已安装
- 升级走原地替换（单次管理员授权），不要再「先卸载再安装」两次密码
- `runAdmin(_:prompt:)` 在系统密码框前展示中文说明；取消说明框不得提权
- `mihomo` 签名不要随意 hardened runtime；会影响 TUN/utun
- TUN 是运行时能力：启动时强制 `tun.enable: false`，只应通过 UI/Helper 流程开启
- **网关开关是用户意图**（`UserDefaults` 镜像 `net.gatewayModeOn`），禁止从 config 残留签名推断开启；开关关时清理残留 `dns.listen: 0.0.0.0:53`
- **网关 DNS 健康的唯一判据是真实解析，不是 netstat**：`netstat -an -f inet -p udp` 的文本匹配（找 `*.53`）在 macOS 27 上从 App 里 fork 出来**一个字节都不输出**（同参数从 shell 跑有 74 行），于是「53 在监听」被永久判成「没监听」——12 次启动 12 次全量重载，每次丢掉全部在途连接。现在探针是 `GatewayDNSProbe`（真实 UDP A 查询，只认 NOERROR，SERVFAIL/NXDOMAIN 不算健康）+ `GatewayDNSCheck.evaluate`（`Sources/Model/GatewayDNSHealth.swift`，回归 `gatewaydns-tests` 钉住）。**只有 `declarationDrift`（config 里 `allow-lan` / `dns.listen` 丢了）允许重载内核**；「探测不到」只报告——重载修不了端口占用、内核正在起、上游解析失败这三件事。隐藏态自愈挂在 60 s `backgroundSafetyWatch` 上，30 s 隐藏轮询不再被连接页 flag 免签（`connectionsPageLive` 要求窗口可见），网关/TUN 开启期间按住 App Nap 断言（`updateKeepAwakeAssertion`，用 `.userInitiatedAllowingIdleSystemSleep`，不禁系统睡眠）。**判断「隐藏时巡检有没有跑」看日志心跳，不要看 `traffic-history.json` 的 mtime**——`recordHistoryOnly` 为省内存只在 UI 在屏时落盘，文件不动只说明没人在看。
- **系统 DNS 重定向的记账唯一属主是 `TunnelDNSLedger`**：合法写点有两个属主——TUN（fake-ip 网关 198.18.x，pin 服务）与代理 redir-host 模式（127.0.0.1，独立账本）；**fake-ip 下代理模式禁止写系统 DNS**（fake-ip 应答会把不走代理的应用解析到不可路由的 198.18.x 假地址直接断网；`ensureProxyDNS` 的跳过守卫必须保留），此时域名防污染由 sniffer（parse-pure-ip）承担。写入/清账一律走 Ledger API（`redirect` / `restore` / `restoreAll`），禁止直接读写 `kDNS*Key`——共享账本正是 2026-10-14 断网事故的高-1/高-2 根因；快照只在读取成功时落盘（`currentSystemDNS` 三态，nil ≠ Empty），恢复写确认成功才清账，退出路径超时/失败保留账本交下次启动续修
- **`tun.route-exclude-address` 只有一个写入入口**：`RouteExclusionMerge`（多源合并 → `newlyInjected` → `nextRecord` → 一次 commit）。现在有两个源——共存（对端隧道网段）与直连（`DirectExclusionPlanner` 建议、用户采纳的 IP 型 DIRECT 网段）。**任何新源都必须并进这个合并点**：各自 commit 会互相覆盖归属记录，一方撤回时删掉另一方的条目；而 `reconcileCoexistenceIfChanged` / `applyTUNState` / SDWAN「一键修复」三处都走它，漏掉一处就等于静默撤回。归属记录必须写 `nextRecord(previous:newlyAdded:desired:)` 的结果，**不能写 `newlyInjected`**——第二轮下发时后者恒为空，会把上一轮的认领抹掉，条目从此变成"用户手写"，再也撤不回来。直连排除**强于所有规则**（域名/进程/端口规则对该网段全部失效），所以只做「建议 + 显式采纳」，禁止自动注入；建议器只收显式 `IP-CIDR`/`IP-CIDR6` 且 DIRECT 的规则，硬拒 fake-ip 段、`/0`、链路专用前缀、本机直连网段与「更早的非 DIRECT IP 规则覆盖」，其余只报爆炸半径。回归套件 `directexclude-tests`。**它只对按真实 IP 连接的流量有效**：fake-ip 下客户端连的是 198.18.x 假地址，包必然进 TUN，排除真实网段对它无效（实测：裸 IP 41.1→28.5ms，域名 40.7→35.9ms 属噪声）。浏览器按域名访问的直连站点在 TUN 模式下永远是 3 个 RTT，文案不得暗示相反
- **每连接成本随目标 RTT 增长，不是固定值**：实测（`Scripts/perf-ab.sh`）TUN 每新建连接比 native 多付「1 × 目标 RTT（代理拨号）+ 5~8 ms（用户态栈）」。会话里「TUN 固定 +7.7ms」是拿 4 ms 的 AliDNS 量的，国内站点 20~30 ms 的 RTT 意味着 25~35 ms。由此：`sniffer.override-destination: false` 省不回 RTT（拨号等待与是否嗅探无关），别再把它当优化项
- **系统级网络状态的写点必须自证安全前提**：写 DNS/系统代理/路由/转发前，在写入函数内部断言使该写入成立的事实（fake-ip 网关接口存在、目标端口在监听、状态属主归我），不要只依赖上游调用方的门——门会回归。同理，修复「被下游 bug 掩盖的机制」时必须先审它的设计意图在放行后是否本身有害（归属修复让 fake-ip DNS 重定向驻留进而断网即此类）；全局状态尽量单一属主（如系统 DNS 重定向只归 TUN、bypass 只归 `kProxyBypassDomains`）
- Helper 版本唯一来源是 `kSharedHelperVersion`（`HelperProtocol.swift`），并同步 `Helper-Info.plist` 的 `CFBundleVersion`。需要强制升级旧 Helper 时才 bump
- 系统代理 bypass 唯一来源是 `kProxyBypassDomains`（约 86 条：localhost/mDNS/RFC1918/link-local/CGNAT）。Helper、本地 fallback、`reconcileProxyBypassIfNeeded`、网络拓扑视图都只引用它
- bypass 自愈在 GUI 进程本地写 `networksetup`，不要再经可能过时的 Helper 覆盖

### TUN 自愈链路（v1.0.7 → v1.0.15 → v1.3.4）

判定与清理是分层的，改一处必须想整条链：

1. **识别 mihomo TUN**：`NetScanner.mihomoTunInterface()` 用 `198.18.x.x` 找 `proxyTun` 候选
2. **多候选**：路由表所有权仲裁（`allRoutes()`），选被路由引用的活接口；判 zombie 则走接口丢失自愈
3. **单候选**：保守双判据才判 zombie——`isUp == false` **且** `route -n get 198.18.0.1` 目标接口不是该 utun；否则信任返回（宁可漏关一拍，不误关健康 TUN）
4. **活跃判定三重校验**：配置开启 + root 运行 + 接口真实存在
5. **逻辑关闭**：`refreshConfigs`（约 3s）与 `verifyTUNConfig`（约 30s）两条 auto-teardown 持 `isBusy` + `tunAutoTeardownInFlight`，调用 `applyTUNState(false)` 并恢复 DNS
6. **物理清理兜底**：逻辑关闭后若 `hasDownedMihomoTun()`（`proxyTun && !isUp`）为真，经 XPC 调 `cleanupTUNResidual`（`ifconfig down` + 删 IP + route flush）。门控避免误清仍 UP 的同址段 VPN（如 Shadowrocket）
7. **旧 Helper 共存**：无 `cleanupTUNResidual` 时新鲜连接超时返回 nil，只记日志、不误操作
8. **僵尸巡检（v1.3.4）**：上述防线全部门控在 `tunOn` 上，对「配置关但接口仍 UP 且持路由」失明（2026-09-16 幽灵流量事故）。`sweepZombieTUN` 挂在**前台与后台两条健康巡检**上、首行 `guard !tunOn` 反向门控，判据 `NetScanner.upDetachedMihomoTun()` 严格身份化——只认 pin 住的 `kPinnedTunDevice` 设备名，宁漏不误伤共存 VPN；两击确认 → `healDetachedTUN`（重启内核优先，复用「重启内核」安全时序；仍残留才升级特权清理；3 次熔断 + 冷却，防重启循环）
9. **自循环哨兵（v1.3.4）**：僵尸态的内核 DIRECT 出网会回注同一隧道，单连接下行以链路速率膨胀而物理网卡零流量。`TUNLoopSentinel`（纯状态机）喂自 `recordHistoryOnly` 热路径：DIRECT 链 + 上行静默 + 每拍 ≥25MB + 连续 6 拍才候选，`handleTUNLoopTrip` 再过 `route -n get` 目的地取证（回指隧道才定罪，排除 LAN 直连大流）；按 `tunOn` 意图分派数据面重建或僵尸自愈。新增消费连接快照的热路径必须同步喂哨兵并在快照末尾 `reap`

### TUN 数据面探针（v1.1.12 → v1.1.13）

「接口存在」不等于「数据面活着」：`configd` 在 mihomo 底下重挂 `utun100` 后，接口表与路由表都正常，mihomo 却握着失效 fd。纯逻辑部分在 `Sources/Model/TUNDataPlaneProbe.swift`（无 UI、无进程管理、无 MainActor）：

1. **`DNSProbe`**：向 fake-ip 网关（默认 `198.18.0.1:53`）发最小 UDP DNS 查询，校验 transaction ID / 长度 / QR 位 / RCODE，**只认 NOERROR 算活着**——旧规则「NXDOMAIN/SERVFAIL 格式有效即活」已被真实事故推翻：SERVFAIL 意味着查询到达 mihomo 但解析失败，是断网签名不是健康签名（旧规则让探针在 DNS 全黑洞期间连报 1400 轮假绿灯）。探测主机名选在 fake-ip filter 覆盖内（非 `.local`），健康路径必回 NOERROR；NXDOMAIN 也不接受，防止被规则黑洞的探测主机重新打开同一漏洞
2. **`TUNDataPlaneHealthState` 是滑动窗口，不是连续失败计数**：保留最近 `window`（默认 6）次结果，窗口内失败数达到 `failThreshold`（默认 4）触发自愈。**一次成功不清空窗口**——半死 fd 恰恰是「大部分失败、偶尔成功」，连续计数在这种形态下永远不触发（v1.1.12 的实际漏洞）。**交替形态补触发（2026-10-14）**：严格 F/S 交替会让失败数永远停在 threshold-1，补条件「满窗 + 失败数==threshold-1 + 本条失败 + 闩锁未置位」同一窗口只触发一次，闩锁随 `reset()` 解除
3. **一轮内每次尝试都要记入窗口**：`runTUNDataPlaneProbe` 不得一遇成功就 break；`runTUNDataPlaneProbeCycle` 默认 5 次，只在**首次尝试即刻应答**时短路
4. **调度是合并制、禁止 cancel+重建（2026-10-14）**：`scheduleTUNDataPlaneProbe` 对已在排任务取触发时刻 min(既有, now+delay)——高频事件只能拉早探针、永远推不晚（cancel+重建在事件风暴下会把探针饿死且完全静默）；距上次实际执行超过 2×delay 强制立即排程兜底
5. **`reset()` 只在 `allHealthy`（满窗口全成功）后调用**，别让一次侥幸成功抹掉判定
6. **自愈是整进程重建**，不是 `PATCH tun off/on`——PATCH 不保证重开失效 fd；二次验收仍失败则关 TUN 回退直连，不动用户原本开启的系统代理
7. **重复开启闸门与来源标注（2026-11-27）**：`applyTUNState` 的每个调用点都必须传
   `reason:`（只进日志与闸门，不参与任何时序判断）——2026-11-27 排查「开启后
   21 秒又整条重建一次」时全部开启路径都不留来源，只能逐个排除调用点。TUN 已开
   且 `kTunRebuildSuppressionWindow`（60s）内通过过真实公网验收时，重复开启请求
   由 `TUNEnableGate` 忽略（`tundupgate-tests` 钉住四条边界）；真需要重建的路径
   （内核重启 / 自愈 / 用户开关）此刻 `tunOn` 已为 false，不受影响。常规 bring-up
   的 settle 档是 **30s**——原 10s 实测漏过 +21s 的风暴尾巴。
   同理 `setConfig` 重载必须补回 `interface-name`：profile 不带出网口绑定，
   丢了就退回 auto-detect，多网卡机器上等于「代理从错误的网卡出去」。

### 网络拓扑 / 静态路由绕行

系统存在其他非 `proxyTun` 活跃 `utun`（如 Tailscale）时，`refreshConfigs()` 对齐注入状态，经 Helper 执行 `/sbin/route -n add` 静态路由指回原虚拟接口。关闭 TUN 或客户端 invalidated 时，Helper 必须通过 `addedRoutes` 清空注入路由。

**对端 subnet 路由（Tailscale `--accept-routes`）不走这条路**：前缀由对端隧道广播、由 tailscaled 自己安装，本应用 `route add` 会与它的路由管理互相覆盖。网络拓扑页只检测（`Coexistence.tailscaleSubnetGaps`），修复按钮执行 `tailscale set --accept-routes` 后等 tailscaled 下发，判定三态逻辑在 `Sources/Model/TailscaleSubnetRouting.swift`（`tailscalesubnet-tests`）——「问不到 prefs」必须与「关着」分开，否则会引导用户去开一个可能已经开着的开关。

## UI 约定

规范：`Docs/design.md`。实现真相源：`Sources/UI/DesignTokens.swift` + 共享组件（`PageToolbar` / `Card` / `ContentUnavailable`）。

- 颜色/间距/圆角/图标一律走 `DS.Palette`、`DS.Spacing`、`DS.Radius`、`DS.Icon`、`Font.ds*`；**Light/Dark 色板映射的完整对照表在 `Docs/design.md` §2.2（须与 `DesignTokens.swift`、`preview.html` CSS 变量三处逐值一致）**。文字颜色严格双轨：品牌文字用 `accentText`、状态文字用 `*Text`（CI 硬拦 `Text`/`Label` 直接用 `accent`/`ok`/`warn`/`error`/`info`/`role*` 图形色），选中行（`Table`/`List` 的 `selection` 命中）自设色文字用 `.dsSelectable(isSelected)` 切 `selectionText`
- 品牌 accent：PANTONE Medium Purple U（`#65428A`）；数据可视化用 `upload`/`download`/`info`/`error`，**不要**把图表系列绑到 brand accent
- 表面层级唯一主名（Quiet Precision，详见 `Docs/design.md` §2）：抬升面用 `surfaceBg`（**业务代码禁用旧名 `cardBg`**，仅保留兼容别名，`design-audit.sh` 对 `Sources/**` 零豁免硬拦 `Palette.cardBg`）；画布 `windowBg` 与顶栏 `chromeBg` 同色；侧栏 `sidebarBg` 恒比画布暗半档；卡内嵌套/只读分组用 `insetBg` / `dsInsetChrome()`；浮层用 `overlayBg` / `dsOverlayChrome()`；输入井 `controlBg` 只给真实输入面；主 CTA `.dsButton(.prominent)` 与通用开关默认用墨色 `ink`；表格用 `.dsTableSurface()`、滚动页用 `.dsPageScrollInsets()`
- 主题跟随系统 Appearance，完整 Light/Dark；禁止页面级 `preferredColorScheme`
- 侧栏：自绘导航（不用 `List(.sidebar)`）；图标一律 outline + `monochrome` + 固定 `lg` 槽；导航与 footer 共用 `pageContentInset` + 同结构图标列
- 网络拓扑角色色用 `rolePhysical` / `roleTailscale` / `roleZerotier` / `roleOray` / `roleOther`（`proxyTun` 用 `accent`）
- 复用 `PageToolbar`（唯一一级顶栏，固定 56+1=57pt，10 个一级页全部传非空 `title`，仪表盘为问候语；严禁顶栏下常驻第二条筛选横条：高频筛选放 `leading`，高级筛选放 `actions` 的 Popover；表格统一 `.dsTableSurface()`，滚动页统一 `.dsPageScrollInsets()`，首行顶距 `contentTopInset`=16、底部留白 `contentBottomInset`=20）；侧栏底部状态栏统一 `SidebarStatusRow`（行高 `sidebarStatusRowHeight`=36、行距 `navRowSpacing`=2）；主窗口使用 `.windowStyle(.hiddenTitleBar)`，不再显示原生名称横带
- `Scripts/design-audit.sh` 在 CI 硬拦 9 项规则（原始颜色、动效绕过、`repeatForever`、`Palette.cardBg`、单参 `onChange`、静态 `JSONDecoder`、`KernelManager` 隔离、`TunnelDNSLedger` 锁、`Text`/`Label` 使用图形色令牌），依赖 Python 3.9+ 词法扫描，不依赖 `rg`；改动消歧或匹配规则时同步补 `Tests/DesignAudit/main.py` 用例
- **带初值的表单弹窗必须用 `.sheet(item:)`**：`RuleFormView` 之类把 `@State` 初值写在 `init` 里，而 SwiftUI 只在**视图身份首次出现**时采用初值；用 `.sheet(isPresented:)` 复用同一身份时，第一次若开的是「添加」（空值），之后每次「编辑」都会沿用那次空值——这正是 2026-10-20 规则页「编辑弹窗没带入原匹配内容」的根因。结构体既是弹窗目标就顺手带上 `Identifiable`（每次展示生成新 `UUID()`）。弹窗若要传「打开那一刻的快照」（如 `knownTargets`），放这个目标结构里，别在 content 闭包里现算
- **`Table` 的单元格与表格本体都要拆出去**：列构造器是一个巨型表达式，连接表加到第 8 列时编译器直接报 `unable to type-check this expression in reasonable time`。做法是每格一个 `@ViewBuilder` 方法、整表一个 `private var connTable: some View`；改表格结构时保持这个形状，别把单元格写回 `TableColumn` 闭包里
- **可切换的 `Table` 列在这个工程里做不到**：`TableColumnBuilder` 的条件分支（`if`）要 **macOS 14.4+**（`buildIf`），部署目标是 14.0；`TableColumnCustomization` 虽可用，但会在表头右键多出一条控制路径，与自绘开关不同步。要加列就直接加（压窄列宽），不要让「可选列」变成第二份列定义
- **布尔开关的缺省值只有一个来源：`Sources/Model/KernelDefaults.swift`**。mihomo 的缺省值来自 `config/config.go` 的 `DefaultRawConfig()` 预置结构体 + YAML 逐键覆盖，所以「没写这个键」**不等于 false**：`ipv6`、`tun.auto-route`、`tun.auto-detect-interface`、`sniffer` 的 `force-dns-mapping` / `parse-pure-ip` / `override-destination` 都缺省为开（`sniffer.enable`、`dns.enable`、`dns.ipv6` 缺省为关；「dns 缺省为开」是错的，别再照着改）。旧实现一律 `(dict[key] as? Bool) == true`，于是最小配置 `sniffer: { enable: true }` 显示「三项全关」而内核三项全开，用户点一次开关写入的值与内核在用的值相同、行为毫无变化，像开关失灵（2026-11-27 实测）。`NToggle`（嵌套键）与 `ToggleRow`（顶层键）都走 `NestedBoolSetting.effectiveValue(in:key:defaultValue: KernelDefaults.bool(...))`，**不要**给它们加回 `defaultValue:` 参数或写第二份缺省判断。
  **枚举选择器同理**：`NPicker`（嵌套）与 `PickerRow`（顶层）取值必须回落 `KernelDefaults.string(...)`，不能回落 `options.first`。三个实修过的坑：`tun.stack` 缺省 `Mips`（界面原来显示第一个选项 `gVisor`，且选项里没有 mips——补了 `("mips","Mips")`，别删）、`dns.enhanced-mode` 缺省 `redir-host`（界面显示 `Fake-IP`；fake-ip 与 redir-host 对「哪些应用能上网」影响完全不同）、`find-process-mode` 缺省 `strict`（界面显示「总是」）。表里的枚举值写成内核 `String()` 形态（`Mips` / `redir-host`），比较时统一 `lowercased()`。
  新增/改动界面开关时必须先在表里登记：`Scripts/run-tests.sh` 的 `kernel-defaults` 预检会扫 `Sources/UI` 的四类调用点（`NToggle` / `ToggleRow` 查 `bools`，`NPicker` / `PickerRow` 查 `strings`），未登记直接 FAIL（调用要保持单行，分行会让预检看不见）。登记前先去上游 `DefaultRawConfig()` 与 `constant/` 的映射表核实缺省值，别猜。回归套件 `kerneldefaults-tests`（46 断言）
- pre-commit 会警告 raw `.font(.system(size: N))` 与字体阶梯漂移

## 版本与发布

改版本时一起核对：

- `ClashHalo.xcodeproj`：`MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`
- `Sources/Info.plist`：`CFBundleShortVersionString` 和 `CFBundleVersion` 必须使用 `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)` 变量，**禁止硬编码版本号**——增量构建时 Xcode 不会重新处理 Info.plist，硬编码值会覆盖 build settings 导致打包产物版本号与源码不一致
- `Sources/XPC/HelperProtocol.swift`：`kSharedHelperVersion`（仅在 Helper 协议/行为需要强制升级时 bump）
- `Helper-Info.plist`：`CFBundleVersion`
- `CHANGELOG.md`、`README.md`、`AGENTS.md`（版本号必须同步）

CHANGELOG 编写约定（面向用户，不是工程报告）：

- 格式遵循 [Keep a Changelog](https://keepachangelog.com/) + 语义化版本；按 `### Added` / `### Changed` / `### Fixed` / `### Removed` 分组，版本倒序。
- **只写用户能感知的变化**：一条一句话，说清「用户得到什么 / 什么不再坏」。不要写回归套件跑了多少套、断言数、内部文件名与函数名堆砌、发版检查清单、`Tests/` 是否入库——这些属于提交信息。
- **不设「验证」小节**。构建与测试结果写进提交信息，不进 CHANGELOG。
- 功能被移除后，历史条目保留作索引，但就地标注「已于 vX 移除」；不得留下描述已不存在功能的现行说明（如已移除的内置 Tailnet、`Tests/` 不入库旧说法）。
- 过时的事实比缺失更糟：写文档前先核对当前源码与配置，不照抄历史描述。
- **Docs/ 入库白名单**：只有 `Docs/design.md` 和 `Docs/GatewayGuide.md` 允许提交/推送到 Git；其它 `Docs/` 下文件（含实现方案、审查报告、Monitor 文档）一律只留在本地（`.gitignore` 已白名单拦截），**除非用户明确要求，否则绝不 `git add` / 提交 / 推送**。

打包：

- `make.sh`：本地真实打包主路径。**打包后 `make.sh` 会自动验证 App 内部版本号**：读取打包产物的 `CFBundleShortVersionString` / `CFBundleVersion` 与 `pbxproj` 中的 `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` 比对，不一致则 `exit 1` 并提示 clean build。**不要跳过这个检查**
- `Scripts/package.sh` / `Scripts/notarize.sh`：外部证书与环境变量
- `make-dmg.sh`：DMG 外观脚本，依赖 `.dmg-temp` 与 Finder/AppleScript

### 发布检查清单

发布到 GitHub Release 前，**必须**逐项验证：

1. App 内部版本号：`/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' <App>/Contents/Info.plist` 必须与 `MARKETING_VERSION` 一致
2. DMG 内嵌的 App：`hdiutil attach <DMG> && /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' /Volumes/ClashHalo*/ClashHalo.app/Contents/Info.plist` 必须与 Release 标签一致
3. DMG 文件名中的版本号必须与 App 内部版本号一致
4. `make.sh` 输出末尾必须显示 `Version: x.y.z (N) ✓`，不得有 `❌ VERSION MISMATCH`

### Release 正文格式（用户视角，不是工程报告）

GitHub Release 的正文是给**用户**看的，不是给审阅者看的变更审计。以 v1.4.2 为范本：

```md
## ClashHalo v1.4.2 (build 135)

一句话说清这一版是什么（可含「Helper 仍为 1.0.30，本次未改协议，无需重装」）。

### 修复

- **用户能感觉到的症状**：根因一句话 → 现在怎么表现。

### 新增

- **功能名**：用户得到什么。

### 安装

下载 DMG，把 `ClashHalo.app` 拖到「应用程序」。
本版为 ad-hoc 签名，首次打开如被拦截：右键 → 打开，或在「系统设置 → 隐私与安全性」点「仍要打开」。
**DMG 里附了 `0-重要！请先双击我.command`，双击即自动安装并解除隔离标记。**

### 已知限制

- 只写用户会撞上的真实限制（如 Gatekeeper 首次打开）。
```

**不要写进 Release 正文**：回归套件跑了多少套 / 哪套源码缺失、`make.sh` 的版本自检输出、发版检查清单、未覆盖的断言、`Tests/` 是否入库、内部文件名与函数名堆砌。这些属于提交信息，不是用户要读的内容（CHANGELOG 也不写，见「版本与发布」）。标题小节用 `### 修复` / `### 新增` / `### 安装` / `### 已知限制`，不要自造「修好什么问题」「验证」「未覆盖」之类小节。

## 安全与隐私

- 不提交真实代理节点、订阅 URL、API token、账号密码、私钥
- pre-commit 命中 secret/UUID/私钥时不要绕过，先改成示例值
- 日志和用户提示可用中文，保持现有风格

## 修改建议

开始前：

1. `rg --files` / `rg` 定位相关文件
2. 先读现有实现，再按分层落改动
3. 检查是否触及系统代理、DNS、LaunchDaemon、root mihomo、用户配置、路由表

完成前：

1. 跑适当的 `xcodebuild` 验证
2. 改 UI 时确认仍用设计令牌，并检查 light/dark 两端
3. 改配置热加载 / TUN / Gateway / bypass / Helper 协议时，写清验证范围与未实际操作的系统级步骤
4. 改动聚焦；不做无关重命名、格式化或大规模重构
5. 若改 XPC 协议，评估是否需要 bump `kSharedHelperVersion`，以及新旧 Helper 共存行为
