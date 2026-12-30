#!/usr/bin/env bash
# 回归测试入口。
#
# 原则没变：直接编译生产源码，不在测试里重新实现一遍规则——复刻一遍逻辑，
# 只会让产品坏掉时测试照样通过。
#
# 为什么重写：旧版是 `set -e` + 12 条 `run_one` 顺序执行，两个后果都很实在。
# 其一是**一红全断**——任何一套失败，后面所有套件根本不执行，"跑过回归"实际
# 只覆盖了排在最前面的那一套。其二是**引用会烂**：`Tests/` 自 291a239 起不再
# 入库，新克隆的仓库里 12 条路径有 11 条指向不存在的文件，而 swiftc 的报错是
# "error opening input file"，看起来像编译坏了，不像测试没装。
# 现在：全部跑完、按套件归类结果、缺文件单独算一类并给出恢复命令。
#
#   bash Scripts/run-tests.sh              全跑
#   bash Scripts/run-tests.sh --only yaml  只跑名字含 yaml 的
#   bash Scripts/run-tests.sh --list       列清单
# 退出码：0 = 全绿；1 = 有失败/编译错/缺文件。
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

SUITES=()   # name:::sources(空格分隔)
add_suite() {
  local name="$1"; shift
  SUITES+=("$name:::$*")
}

# ── 套件清单 ───────────────────────────────────────────────────────────
# 每套为什么存在，一句话——这套清单本身就是缺陷档案。

# 对端路由守卫：真实故障机器路由表回归。把对端的接口作用域路由（I 标志）
# 当成可撤回条目重装，等于凭空制造一次劫持。
add_suite routeguard-tests \
  "$ROOT/Sources/XPC/HelperProtocol.swift" \
  "$ROOT/Tests/RouteGuard/main.swift"

# Helper 信任边界：客户端 Team ID requirement、路由输入校验、内核哈希/属主校验。
# 防止 ad-hoc 伪客户端与未登记内核再次进入 root 执行路径。
add_suite helpersecurity-tests \
  "$ROOT/Sources/XPC/HelperProtocol.swift" \
  "$ROOT/Tests/HelperSecurity/main.swift"

# 流量总账与分类：REJECT-DROP 归拦截、短连接未归属补偿、旧 traffic-history 兼容。
add_suite trafficledger-tests \
  "$ROOT/Sources/Model/TrafficHistory.swift" \
  "$ROOT/Tests/TrafficLedger/main.swift"

# 延迟测速状态机：成功/超时/异常/自动重测一次/过期/刷新归零。
add_suite nodedelay-tests \
  "$ROOT/Sources/Model/NodeDelay.swift" \
  "$ROOT/Tests/NodeDelay/main.swift"

# 订阅流式上限：Content-Length 预检、无长度分块超限、正常 1MB、HTTP 错误、空响应。
add_suite subscriptionfetch-tests \
  "$ROOT/Sources/Core/Subscription/SubscriptionFetch.swift" \
  "$ROOT/Tests/SubscriptionFetch/main.swift"

# MihomoClient：特殊字符 path segment 编码、统一 2xx 状态检查、DNS 结果分类。
add_suite mihomoclient-tests \
  "$ROOT/Sources/XPC/MihomoClient.swift" \
  "$ROOT/Sources/XPC/MihomoModels.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Tests/MihomoClient/main.swift"

# YAML 边界：数组元素转义、Double 保真、父块缩进精确匹配、旧 block 序列替换、锚点/flow 保留。
add_suite yamlboundaries-tests \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Tests/YamlBoundaries/main.swift"

# 备份/恢复：schema 往返、预览、0600 权限、WebDAV 仅 HTTPS + Basic 认证。
add_suite backupservice-tests \
  "$ROOT/Sources/Model/BackupService.swift" \
  "$ROOT/Tests/BackupService/main.swift"

# 配置覆盖层：顶层/嵌套解析 + 与保真 YAML 写入器组合。
add_suite configoverlay-tests \
  "$ROOT/Sources/Model/ConfigOverlay.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Tests/ConfigOverlay/main.swift"

# 链式代理：块状 proxies 解析、dialer-proxy 增删改、循环拒绝、flow 拒绝。
add_suite proxychain-tests \
  "$ROOT/Sources/Model/ProxyChainConfig.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Tests/ProxyChain/main.swift"

# 设置搜索与默认值：行/卡片/键匹配，布尔/字符串/数字默认值登记。
add_suite settingssearch-tests \
  "$ROOT/Sources/Model/KernelDefaults.swift" \
  "$ROOT/Sources/UI/Settings/SettingsSearch.swift" \
  "$ROOT/Tests/SettingsSearch/main.swift"

# TUN 数据面探针：DNS 报文校验 + 滑动窗口失败状态机。半死 fd 是「多数失败、
# 偶尔成功」，连续计数在这种形态下永远不触发。
add_suite tundataplane-tests \
  "$ROOT/Sources/Model/TUNDataPlaneProbe.swift" \
  "$ROOT/Tests/TUNDataPlaneProbe/main.swift"

# TUN IPv6 接管闸门：保守缺省 + 滞回。物理 v6 断供时 TUN 不得吸走公网 v6
# （mini-pro 事件：微信自带 HTTPDNS 拿真实 v6，3h 1400 次 no route to host）。
add_suite tunipv6health-tests \
  "$ROOT/Sources/Model/TUNIPv6Health.swift" \
  "$ROOT/Tests/TUNIPv6Health/main.swift"

# TUN 自循环哨兵：僵尸态内核的 DIRECT 出网回注同一隧道，单连接下行以链路
# 速率膨胀而物理网卡零流量。以 2026-09-16 幽灵流量事故数据回放钉住。
# 注意：这套曾长期只存在于本地、从未登记进本清单，因此从未被跑过。
add_suite loop-sentinel-tests \
  "$ROOT/Sources/Model/TUNLoopSentinel.swift" \
  "$ROOT/Tests/TUNLoopSentinel/main.swift"

# YAML 标量：行尾注释剥离，且不得破坏 nameserver 的 #接口/#策略组 绑定。
# 内核启动/热重载端口与密钥规划 + 打包哈希门禁：钉死热重载不改活 REST 端口/secret、
# 外部进程占用首选端口时挑选空闲端口；另静态校验 make.sh / package.sh 先签内核再写 manifest。
add_suite kernelstartupplan-tests \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Sources/Model/KernelStartupPlan.swift" \
  "$ROOT/Tests/KernelStartupPlan/main.swift"

# YAML 导入预览计数（flow/0 缩进序列）、保守格式化与导出自动命名：纯逻辑直编生产源码。
# Geo 资产格式魔数校验：假 geoip.metadb（实为 GeoIP.dat）不得冒充 MMDB 铺进数据目录。
add_suite geoassetvalidator-tests \
  "$ROOT/Sources/Core/RuleValidator/GeoAssetValidator.swift" \
  "$ROOT/Tests/GeoAssetValidator/main.swift"

add_suite yamltexttools-tests \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlTextTools.swift" \
  "$ROOT/Sources/Core/Subscription/NodeSubscription.swift" \
  "$ROOT/Sources/Core/Subscription/SubscriptionSniff.swift" \
  "$ROOT/Tests/YamlTextTools/main.swift"

add_suite yamlscalar-tests \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Tests/YamlScalar/main.swift"

# TUN device pin：setConfig 覆盖 config.yaml 前先抓 `tun.device`，写盘后靠它
# 保住正在跑的 utun。旧的手写扫描见 tunDevicePin：见 `#` 就截（不管前面
# 有没有空白）、只剥双引号，与 YamlScalar 的全项目口径不一致。钉住嵌套块
# 定位、引号/行尾注释、块外同名键不串味，以及无空白 `#` 是数据。
add_suite tundevicepin-tests \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Tests/TunDevicePin/main.swift"

# TUN 丢失判定窗：一次快照不够。现场事故（1.6.0）：整份重载让 utun 消失 1–3 秒，
# 30 秒巡检恰好采样就判「接口丢失」并永久关闭 TUN。钉住 pending/confirmed 语义：
# 抖动回来一次必须撤销怀疑，pending 必须仍算「在」。
add_suite tunlosswindow-tests \
  "$ROOT/Sources/Model/TunLossWindow.swift" \
  "$ROOT/Tests/TunLossWindow/main.swift"

# 配置校验三态：离线时 `mihomo -t` 会为 GEOIP 规则下载 MMDB，下载失败曾导致整份
# 写入被回滚、提示却是「配置无效」，且消息截断在转义引号处（`… Get \`）。
# 钉住「环境失败不阻断写入」与 logfmt 反转义。
add_suite configvalidation-tests \
  "$ROOT/Sources/Model/ConfigValidationReport.swift" \
  "$ROOT/Tests/ConfigValidationReport/main.swift"

# 路由巡检策略：地址变化只有「新增」才值得重推排除项；被本机 TUN 抢占才动手，
# 无人承载只报告（对端隧道自己会重建）。现场事故：换 IP 后静态路由全 EADDRNOTAVAIL
# 而巡检一路报「归属正常」。
add_suite routeaudit-tests \
  "$ROOT/Sources/XPC/HelperProtocol.swift" \
  "$ROOT/Sources/Model/RouteAuditPolicy.swift" \
  "$ROOT/Tests/RouteAuditPolicy/main.swift"

# TUN 系统 DNS 网关：2026-10-09 断网事故。配置里的 inet4-address 是**前缀**
# （198.18.0.0/30），裸切掉 /30 写进系统 DNS 的是网络地址 .0 —— 内核永不应答，
# TUN 一抖/一关就全网解析黑洞（实测 dig @198.18.0.0 → connection timed out，
# ping → 100% 丢包，而 utun100 还在）。钉住「必须取前缀里的主机地址」以及
# fake-ip 残留识别，后者是修复「overridden 标志失同步后残留永不清理」的依据。
add_suite tundnsaddress-tests \
  "$ROOT/Sources/Model/TUNDNSAddress.swift" \
  "$ROOT/Tests/TUNDNSAddress/main.swift"

# 系统 DNS 重定向台账：2026-10-14 多次断网事故的根因簇——双写者（TUN fake-ip
# 网关 / 代理 redir-host 的 127.0.0.1）共用单快照与单 flag、退出路径无条件清账、
# sweep 有两个盲区。钉住 TunnelDNSLedger 的 5 条不变量：属主隔离（接管时继承
# 真值快照）、快照只在读取成功时落盘（三态 nil ≠ Empty）、pending→committed
# 两段式、恢复失败保留账本、服务漂移自愈；另钉 shouldSweepResidueOn 的共存
# 豁免逐地址取证（39 条断言）。生产适配器 `EngineControlDNSDriver` 在
# EngineControl.swift 末尾，套件以同名 stub（StubDriver.swift）替身，
# TunnelDNSLedger.swift 保持零 impure 依赖、可单独编译。
add_suite dnsledger-tests \
  "$ROOT/Sources/Model/TunnelDNSLedger.swift" \
  "$ROOT/Sources/Model/TUNDNSAddress.swift" \
  "$ROOT/Tests/DNSLedger/StubDriver.swift" \
  "$ROOT/Tests/DNSLedger/main.swift"

# config.yaml 写入审计：11 个调用点就地改写运行配置，其中设置页的 persistent 键
# 会压过已激活的 profile。此前无任何记录——排查只能比对 config.yaml.bak-* 快照，
# 且答不出「哪个键、何时、被谁」。钉住顶层标量解析口径、差异计算，以及 secret
# 之类凭据必须脱敏但仍留痕。
add_suite configwriteaudit-tests \
  "$ROOT/Sources/Model/ConfigWriteAudit.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Tests/ConfigWriteAudit/main.swift"

# 重新激活 profile 的短路判定：appliedHash 哈希的是 profile 自身，而设置页把
# persistent 键就地写进 config.yaml —— profile 没变、运行配置已漂移，短路却仍
# 成立，于是「已切换配置」是绿色空操作，实测 7 个键永不恢复。钉住漂移必须能
# 阻断短路，同时刻意加固键（secret/external-controller）不得算作漂移。
add_suite applydrift-tests \
  "$ROOT/Sources/Model/ConfigWriteAudit.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Tests/ApplyDrift/main.swift"

# 共存 DNS 预设写入器：`dns.fake-ip-filter`（序列）与 `dns.nameserver-policy`
# （映射）只能按行改写。旧版没有写入器，预设永远停在日志建议里，`.ts.net` 被
# 分配 198.18 假地址。钉住三件事：只在缺项时动、重复应用不产生第二份、新条目
# 必须落在映射自己的嵌套列表之后（第一版插在中间，mihomo 报 `line 145:
# did not find expected key`）。
add_suite yamldnsblock-tests \
  "$ROOT/Sources/Core/YamlEditor/YamlDNSBlock.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Tests/YamlDNSBlock/main.swift"

# 规则编辑器引擎：值内 `#` 是数据而非注释（旧版截断导致保存即删规则）。
add_suite yamlruleengine-tests \
  "$ROOT/Sources/Model/RuleNode.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Sources/Core/Hash.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlRuleASTEngine.swift" \
  "$ROOT/Tests/YamlRuleEngine/main.swift"

# 规则保真：AND/OR/NOT、REJECT-DROP/PASS、参数与备注分离、未知规则固定在原锚点。
add_suite rulefidelity-tests \
  "$ROOT/Sources/Model/RuleNode.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Sources/Core/Hash.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlRuleASTEngine.swift" \
  "$ROOT/Tests/RuleFidelity/main.swift"

# App 内存警卫：阈值分档与限频。钉住 350MB 必须触发——旧版阈值在实测占用
# 平台期上方，等于从不运行，而构建无从发现。
add_suite appmemoryguard-tests \
  "$ROOT/Sources/Model/AppMemoryGuard.swift" \
  "$ROOT/Tests/AppMemoryGuard/main.swift"

# 内核内存：静默连接判死 + 基于真实 RSS 的分级看门狗。钉住 2026-09-28 六天
# 待机事故（1039 条 TCP 尸体合计只走 1.2MB、RSS 426MB vs 健康 145MB），并钉住
# 误杀边界：5 分钟与 29 分钟心跳的活连接、arm 后新建、grace 未满都不得回收。
add_suite kernelmemoryguard-tests \
  "$ROOT/Sources/Model/KernelMemoryGuard.swift" \
  "$ROOT/Tests/KernelMemoryGuard/main.swift"

# 直连网段排除：顺序语义 + 硬闸门 + 多源归属。route-exclude-address 强于所有
# 规则，一次错误的排除是静默直连；两个源共用一个归属记录，各写各的会互相删条目。
add_suite directexclude-tests \
  "$ROOT/Sources/XPC/HelperProtocol.swift" \
  "$ROOT/Sources/Model/RuleNode.swift" \
  "$ROOT/Sources/Model/CoexistenceProvenance.swift" \
  "$ROOT/Sources/Model/RouteExclusions.swift" \
  "$ROOT/Sources/Model/DirectExclusionPlanner.swift" \
  "$ROOT/Tests/DirectExclusionPlanner/main.swift"

# 共存条目归属：只认领真正新增的排除项，不得撤回用户手写条目。
add_suite coexprovenance-tests \
  "$ROOT/Sources/XPC/HelperProtocol.swift" \
  "$ROOT/Sources/Model/CoexistenceProvenance.swift" \
  "$ROOT/Tests/CoexistenceProvenance/main.swift"

# v1.6.0 移除内置 Tailnet 的存量清理器：fence（闭合/未闭合）、按名剥节点、
# 规则与 ts:// 引用完整性、不误伤订阅自带节点、幂等。
add_suite tailnetremnant-tests \
  "$ROOT/Sources/Model/TailnetRemnantCleaner.swift" \
  "$ROOT/Sources/Core/Hash.swift" \
  "$ROOT/Sources/Model/KeychainHelper.swift" \
  "$ROOT/Tests/TailnetRemnantCleaner/main.swift"

# 对等节点测速门控（迁自 tailscale-api-tests）。
add_suite tailnetlatency-tests \
  "$ROOT/Sources/Model/TailscaleLatency.swift" \
  "$ROOT/Tests/TailscaleLatency/main.swift"

# Keychain 持久化：ad-hoc 重签 / 重装后订阅 URL 不得丢失。
# 镜像目录 + 开放 ACL 是修复的两半；本套钉住镜像恢复路径（单元测试无法伪造
# 第二个 code-signing identity，所以 Keychain ACL 半边靠代码审阅保证）。
add_suite keychain-tests \
  "$ROOT/Sources/Core/Hash.swift" \
  "$ROOT/Sources/Model/KeychainHelper.swift" \
  "$ROOT/Tests/KeychainHelper/main.swift"

# 系统代理子系统：服务/设备配对解析（分支顺序回归）、目标服务选择（活性过滤
# + 虚拟服务排除 + 无 2 服务上限 + 回退）、三态结果分类、-get*proxy 读回解析、
# bypass 单一来源网段。生产源码即 Helper 与 GUI fallback 共用的
# ProxyServicePlan（HelperProtocol.swift）。
add_suite systemproxy-tests \
  "$ROOT/Sources/XPC/HelperProtocol.swift" \
  "$ROOT/Tests/SystemProxy/main.swift"

# 连接来源判定：TUN 下 sourceIP 恒为 fake-ip 网关 198.18.0.0（实测 98 条中 96 条），
# 只看源地址会把本机与局域网设备混为一谈；inboundName 为空的老连接必须落到
# 「未知来源」而不是空白。纯逻辑半边，供连接详情四段式卡片使用。
add_suite connorigin-tests \
  "$ROOT/Sources/Model/ConnOrigin.swift" \
  "$ROOT/Tests/ConnOrigin/main.swift"

# 订阅协议分布：订阅卡「VLESS 61 · HYSTERIA2 25 · SS 2」的口径。分项之和必须等于
# 节点数（不能与卡上「N 节点」自相矛盾），折叠打的是协议种类数不是节点数，
# proxies 为 nil/空时不得产出「0」这种看起来像订阅坏了的文案。
add_suite providerprotocols-tests \
  "$ROOT/Sources/Model/ProviderProtocols.swift" \
  "$ROOT/Tests/ProviderProtocols/main.swift"

# 连接页「一键独立制裁」的规则决策：这一键直接改用户 config.yaml。钉住
# 「裸 IP 必须写 IP-CIDR 而不是 IP-CIDR6、fake-ip 用 remoteDestination 兜底、
# 目标不明时置灰、指向不存在策略组时拒绝、已有等价规则不重复写盘」。
add_suite quickrule-tests \
  "$ROOT/Sources/Model/RuleNode.swift" \
  "$ROOT/Sources/Model/QuickRule.swift" \
  "$ROOT/Tests/QuickRule/main.swift"

# 设备身份：arp 行解析（去前导零 / incomplete 跳过）、OUI 厂商表完整性
# （每键 6 位 hex、无重复键——重复键在字典字面量里会运行时崩溃）、
# 类型只来自厂商白名单或端口指纹且必须标注「推测」。
add_suite deviceidentity-tests \
  "$ROOT/Sources/Model/DeviceIdentity.swift" \
  "$ROOT/Tests/DeviceIdentity/main.swift"

# 入站端口转发：这一块是**直接暴露到网络的监听端口**。钉住 2026-10-20 实测的三条
# 内核行为——不写 `listen:` 会绑 `*`（全网卡）、`bind-address` 对 listener 无效、
# `network` 必须是数组；以及替换块只动 listeners、内联写法交调用方报错。
add_suite inboundlistener-tests \
  "$ROOT/Sources/Model/InboundListener.swift" \
  "$ROOT/Tests/InboundListener/main.swift"

# 订阅引用统计：`use:` 的块状/内联两种写法（真实 config.yaml 两种都在用）、
# 只统计 proxy-groups 块、重复项去重。订阅卡据此显示「被 N 个策略组引用」，
# N=0 时警示「节点不会出现在代理节点页」。
add_suite providerusage-tests \
  "$ROOT/Sources/Model/ProviderUsage.swift" \
  "$ROOT/Sources/Core/Subscription/ProviderConfiguration.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Tests/ProviderUsage/main.swift"

# 订阅 → 策略组归属：旧实现把第一个组的 use: 整块重写成「全部 provider」，
# 改名还会静默退出所有组。这里钉住 ProviderGroupBinding 的改写口径：块状/内联
# 两种 use: 的增删、无 use: 组按缩进插入、改名原位替换、include-all-providers
# 跳过、无关区域逐字节不变、幂等，以及与 ProviderUsage.groupReferences 一致。
add_suite providergroupbind-tests \
  "$ROOT/Sources/Model/ProviderGroupBinding.swift" \
  "$ROOT/Sources/Model/ProviderUsage.swift" \
  "$ROOT/Sources/Core/Subscription/ProviderConfiguration.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Tests/ProviderGroupBinding/main.swift"

# 空组预检：删除订阅后只靠它供血的策略组会变成空 select，mihomo -t 的英文
# 语法错掩盖真正原因。钉住 groupsMissingMembers 的口径：proxies/use 任一有
# 非空条目即有来源；内联与块状两种写法都认；组外与注释不算。
add_suite emptygroup-tests \
  "$ROOT/Sources/Model/ProviderUsage.swift" \
  "$ROOT/Sources/Core/Subscription/ProviderConfiguration.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Tests/ProviderEmptyGroup/main.swift"

# 规则表单保存前的存在性校验：规则指向已被删除的策略组/节点时，内核 reload 会拒绝
# 整份配置、事务回滚，用户只看到一条英文报错。这里钉住三件事：存在则放行、不存在则
# 中文拦住并带上原目标名、**拿不到配置（内核未运行 → 空集合）时必须放行**——把
# 「没有数据」当成「所有目标都失效」会让用户连改都改不了。
add_suite rulevalidator-tests \
  "$ROOT/Sources/Model/RuleNode.swift" \
  "$ROOT/Sources/Core/RuleValidator/RuleValidator.swift" \
  "$ROOT/Tests/RuleValidator/main.swift"

# 网关 DNS 体检：判定「局域网客户端能不能解析」，以及**谁有权重载内核**。
# 2026-11-08 事故：App 里 fork 出来的 netstat 对 `-an -f inet -p udp` 一个字节都
# 不输出（shell 里有 74 行），于是「53 在监听」被永久判成「没监听」——12 次启动
# 12 次全量重载，每次丢掉全部在途连接。这里钉住两件事：探测不到只报告、不重载；
# 只有「配置声明丢了」允许重载。
add_suite gatewaydns-tests \
  "$ROOT/Sources/Model/TUNDataPlaneProbe.swift" \
  "$ROOT/Sources/Model/GatewayDNSHealth.swift" \
  "$ROOT/Tests/GatewayDNSHealth/main.swift"

# base64 分享链接订阅（.txt + text/plain）→ mihomo 配置。旧实现在导入处用
# `contains(":")` 判有效、在刷新处用 looksLikeMihomoConfig 拒收，而 base64 字母表
# 不含冒号——这类订阅因此「始终无法使用」。钉住各协议的字段映射与组装结果。
add_suite nodesubscription-tests \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Sources/Core/Subscription/NodeSubscription.swift" \
  "$ROOT/Sources/Core/Subscription/SubscriptionSniff.swift" \
  "$ROOT/Tests/NodeSubscription/main.swift"

# 内容识别唯一口径：同一条订阅在导入页（`contains(":")`）、刷新（6 个顶层键）、
# NodeSubscription（第三份列表）三处判据不同，base64/带 BOM/只有 providers 的
# 合法订阅会在某一条入口被判死。现在全部收敛到 SubscriptionSniff.detect。
add_suite subscriptionsniff-tests \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Sources/Core/Subscription/NodeSubscription.swift" \
  "$ROOT/Sources/Core/Subscription/SubscriptionSniff.swift" \
  "$ROOT/Tests/SubscriptionSniff/main.swift"

# 内核报错 → 中文诊断：行号、病因、建议、原文、脱敏必须都在。旧实现把内核原文
# 塞进 lineLimit(2) 的 toast，用户只看到半句英文 + 「已回滚」。
add_suite importdiagnostics-tests \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Sources/Core/Subscription/NodeSubscription.swift" \
  "$ROOT/Sources/Core/Subscription/SubscriptionSniff.swift" \
  "$ROOT/Sources/Core/Subscription/SubscriptionFetch.swift" \
  "$ROOT/Sources/Core/Subscription/ImportDiagnostics.swift" \
  "$ROOT/Tests/ImportDiagnostics/main.swift"

# http provider 指向 base64 节点订阅 → 改写成本地 file provider。最危险的相邻
# 字段是 health-check 里的 url：不分缩进地删「url:」会把健康检查一起删掉。
add_suite providerrewrite-tests \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Sources/Core/Subscription/ProviderConfiguration.swift" \
  "$ROOT/Sources/Core/Subscription/ProviderRewrite.swift" \
  "$ROOT/Tests/ProviderRewrite/main.swift"

# 导入 provider：任意缩进、flow、模板继承与 URL 转义，不能读成 health-check.url。
add_suite providerconfiguration-tests \
  "$ROOT/Sources/Core/Subscription/ProviderConfiguration.swift" \
  "$ROOT/Tests/ProviderConfiguration/main.swift"

# 刷新请求：真实 URLSession + URLProtocol 隔离控制器，校验名称编码、超时和错误码。
add_suite providerrefresh-tests \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Sources/XPC/MihomoModels.swift" \
  "$ROOT/Sources/XPC/MihomoClient.swift" \
  "$ROOT/Tests/ProviderRefresh/main.swift"

# 保真订阅写入：字段保留、名称空间、profile同步及空组兜底。
add_suite providerdocument-tests \
  "$ROOT/Sources/Core/Subscription/ProviderConfiguration.swift" \
  "$ROOT/Sources/Core/Subscription/ProviderDocument.swift" \
  "$ROOT/Sources/Model/ProviderUsage.swift" \
  "$ROOT/Sources/Model/ProviderGroupBinding.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Tests/ProviderDocument/main.swift"

# 本地源隔离及真实文件失败回滚（只用临时目录）。
add_suite providersourcestore-tests \
  "$ROOT/Sources/Core/Hash.swift" \
  "$ROOT/Sources/Core/Subscription/ProviderSourceStore.swift" \
  "$ROOT/Tests/ProviderSourceStore/main.swift"

# 订阅提交/队列：失败必须回滚，设置与订阅不能交错。
add_suite provideroperation-tests \
  "$ROOT/Sources/Core/Subscription/ProviderOperation.swift" \
  "$ROOT/Tests/ProviderOperation/main.swift"

# Tailscale 子网路由修复判定：① 「问不到 prefs」不得被当成「关着」，否则按钮会
# 引导用户去开一个可能已经开着的开关；② 已接受但仍缺路由只能等重连，改设置无用。
# 2026-11-27：--accept-routes=false 让对端广播的 10.20.0.0/24、192.168.30.0/24
# 从未进入路由表，流量走物理网卡。
add_suite tailscalesubnet-tests \
  "$ROOT/Sources/Model/TailscaleSubnetRouting.swift" \
  "$ROOT/Tests/TailscaleSubnetRouting/main.swift"

# TUN 重复开启闸门（2026-11-27）：09:06:03 开启成功后，09:06:24 一条路径变化
# 事件在 settle 窗外又整条重建了隧道，丢掉全部在途连接。闸门的三条边界都必须
# 钉住：关闭请求永不拦、tunOn 为假（内核重启/自愈）永不拦、没有验收时间戳不拦
# ——任何一条写错都会让「该重建时不重建」，比风暴更严重。
add_suite tundupgate-tests \
  "$ROOT/Sources/Model/TUNEnableGate.swift" \
  "$ROOT/Tests/TUNEnableGate/main.swift"

# 内核布尔缺省表（2026-11-27）：mihomo 的缺省值来自 `DefaultRawConfig()` 预置结构体
# + YAML 逐键覆盖，所以「没写」不等于 false——`sniffer` 的 force-dns-mapping /
# parse-pure-ip / override-destination、`tun` 的 auto-route / auto-detect-interface、
# 顶层 `ipv6` 都缺省是开，而 `dns.ipv6` 缺省是关（这一条推翻了「dns 缺省为开」的
# 猜测）。旧 UI 用 `== true` 判定，最小配置 `sniffer: { enable: true }` 显示「三项
# 全关」，用户点一次开关写入 true 却没有行为变化，看起来像失灵。
add_suite kerneldefaults-tests \
  "$ROOT/Sources/Model/KernelDefaults.swift" \
  "$ROOT/Tests/KernelDefaults/main.swift"

# MCP 核心（P0）：JSON-RPC 帧、令牌哈希/校验、作用域与自锁保护策略、限流、
# HTTP Host/Origin 守卫、脱敏、规则匹配模拟、服务核心（initialize / tools /
# resources / prompts / 审计）。纯逻辑，不触碰 AppModel、Keychain 或网络。
add_suite mcp-tests \
  "$ROOT/Sources/MCP/MCPProtocol.swift" \
  "$ROOT/Sources/MCP/MCPPolicy.swift" \
  "$ROOT/Sources/MCP/MCPTools.swift" \
  "$ROOT/Sources/MCP/MCPServer.swift" \
  "$ROOT/Tests/MCPCore/main.swift"

# MCP 传输层：真实 UDS 监听（0600）+ HTTP 回环监听（临时端口）往返、
# Bearer 认证、Host/Origin 守卫、Mcp-Session-Id 会话头。不触碰 AppModel/系统状态。
add_suite mcptransport-tests \
  "$ROOT/Sources/MCP/MCPProtocol.swift" \
  "$ROOT/Sources/MCP/MCPPolicy.swift" \
  "$ROOT/Sources/MCP/MCPTools.swift" \
  "$ROOT/Sources/MCP/MCPServer.swift" \
  "$ROOT/Sources/MCP/MCPTransports.swift" \
  "$ROOT/Tests/MCPTransport/main.swift"

# 配置块读写：4 空格 / {…} / 同缩进列表 / `---` 开头改写后仍须被内置内核接受。
add_suite yamlconfigblocks-tests \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Tests/YamlConfigBlocks/main.swift"

# 系统代理归属：不碰别家代理、离线网卡也要清、死端口残留、自动恢复意图、退出应答。
add_suite proxyownership-tests \
  "$ROOT/Sources/XPC/HelperProtocol.swift" \
  "$ROOT/Sources/Model/SystemProxyOwnership.swift" \
  "$ROOT/Tests/SystemProxyOwnership/main.swift"

# 网关收尾：开启前的配置逐键还原、重复开关不固化网关值、无快照时保守关闭。
add_suite gatewaysnapshot-tests \
  "$ROOT/Sources/Core/YamlEditor/YamlScalar.swift" \
  "$ROOT/Sources/Core/YamlEditor/YamlConfigBlocks.swift" \
  "$ROOT/Sources/Model/GatewaySnapshot.swift" \
  "$ROOT/Tests/GatewaySnapshot/main.swift"

# TUN 会话状态：刷新自等死锁、稳定窗内探测被丢弃、用户「绑定网卡」被清空。
add_suite tunsessionstate-tests \
  "$ROOT/Sources/Model/RefreshCoalescer.swift" \
  "$ROOT/Sources/Model/TunEgressRecord.swift" \
  "$ROOT/Sources/Model/TUNDataPlaneProbe.swift" \
  "$ROOT/Tests/TunSessionState/main.swift"

# 进程表查询失败不等于内核已退出：否则会跳过强制停止、误改端口、误触发重连。
add_suite kernelprocess-tests \
  "$ROOT/Sources/XPC/HelperProtocol.swift" \
  "$ROOT/Sources/Model/KernelRSS.swift" \
  "$ROOT/Tests/KernelProcess/main.swift"

add_suite logtail-tests \
  "$ROOT/Sources/Core/LogTail.swift" \
  "$ROOT/Tests/LogTail/main.swift"

# 唤醒恢复没做完又入睡时，睡前的开关状态不能被中间状态覆盖。
add_suite sleepintent-tests \
  "$ROOT/Sources/Model/SleepIntent.swift" \
  "$ROOT/Tests/SleepIntent/main.swift"

# ── 预检：界面开关必须在内核缺省表里登记 ─────────────────────────────────
# KernelDefaults 能保证「缺省值按内核语义」的前提是：界面上的每个开关都在表里。
# 这里直接扫 Sources/UI 的调用点（NToggle / NPicker 取 `parent.sub`，ToggleRow 取
# 顶层键），布尔键查 `bools`、枚举键查 `strings`，缺一个就 FAIL——新增开关忘了
# 登记会当场红，而不是等到某天内核改了缺省、界面开始安静地说谎。也顺带挡住
# 「调用点写成分行、正则扫不到」这种预检失明：解析出来的键数少于调用点数量同样
# 判 FAIL（2026-11-27 `tun.stack` 就是这样漏的：枚举键没有对应预检）。
preflight_kernel_defaults() {
  local table="$ROOT/Sources/Model/KernelDefaults.swift"
  local ui_keys table_keys missing nested_sites top_sites nested_parsed top_parsed
  local picker_keys picker_table_keys picker_missing picker_sites picker_parsed
  local row_keys row_missing row_sites row_parsed
  if [ ! -f "$table" ]; then
    echo "PREFLIGHT FAIL：缺 $table"
    return 1
  fi
  # 先取「未去重」的行数：同一个键可能出现在两个页面（tcp-concurrent），
  # 去重后再比就会误判成「有调用点没解析到」。
  nested_parsed=$(grep -rhoE 'NToggle\("[^"]*", *"[^"]+", *"[^"]+"' "$ROOT/Sources/UI" | wc -l | tr -d ' ')
  top_parsed=$(grep -rhoE 'ToggleRow\("[^"]*", *key: *"[^"]+"' "$ROOT/Sources/UI" | wc -l | tr -d ' ')
  picker_parsed=$(grep -rhoE 'NPicker\("[^"]*", *"[^"]+", *"[^"]+"' "$ROOT/Sources/UI" | wc -l | tr -d ' ')
  row_parsed=$(grep -rhoE 'PickerRow\("[^"]*", *key: *"[^"]+"' "$ROOT/Sources/UI" | wc -l | tr -d ' ')
  ui_keys=$(
    {
      grep -rhoE 'NToggle\("[^"]*", *"[^"]+", *"[^"]+"' "$ROOT/Sources/UI" \
        | sed -E 's/.*NToggle\("[^"]*", *"([^"]+)", *"([^"]+)".*/\1.\2/'
      grep -rhoE 'ToggleRow\("[^"]*", *key: *"[^"]+"' "$ROOT/Sources/UI" \
        | sed -E 's/.*key: *"([^"]+)".*/\1/'
    } | sort -u
  )
  row_keys=$(
    grep -rhoE 'PickerRow\("[^"]*", *key: *"[^"]+"' "$ROOT/Sources/UI" \
      | sed -E 's/.*key: *"([^"]+)".*/\1/' | sort -u
  )
  picker_keys=$(
    grep -rhoE 'NPicker\("[^"]*", *"[^"]+", *"[^"]+"' "$ROOT/Sources/UI" \
      | sed -E 's/.*NPicker\("[^"]*", *"([^"]+)", *"([^"]+)".*/\1.\2/' | sort -u
  )
  table_keys=$(
    sed -n '/static let bools: \[String: Bool\] = \[/,/^    \]/p' "$table" \
      | grep -oE '"[^"]+"' | tr -d '"' | sort -u
  )
  picker_table_keys=$(
    sed -n '/static let strings: \[String: String\] = \[/,/^    \]/p' "$table" \
      | grep -oE '"[^"]+"' | tr -d '"' | sort -u
  )
  nested_sites=$(grep -rhoE 'NToggle\(' "$ROOT/Sources/UI" | wc -l | tr -d ' ')
  top_sites=$(grep -rhoE 'ToggleRow\(' "$ROOT/Sources/UI" | wc -l | tr -d ' ')
  picker_sites=$(grep -rhoE 'NPicker\(' "$ROOT/Sources/UI" | wc -l | tr -d ' ')
  row_sites=$(grep -rhoE 'PickerRow\(' "$ROOT/Sources/UI" | wc -l | tr -d ' ')
  missing=$(comm -23 <(printf '%s\n' "$ui_keys") <(printf '%s\n' "$table_keys"))
  picker_missing=$(comm -23 <(printf '%s\n' "$picker_keys") <(printf '%s\n' "$picker_table_keys"))
  row_missing=$(comm -23 <(printf '%s\n' "$row_keys") <(printf '%s\n' "$picker_table_keys"))

  if [ -n "$missing" ]; then
    echo "PREFLIGHT FAIL：这些界面布尔开关没在 KernelDefaults.bools 登记："
    printf '%s\n' "$missing" | sed 's/^/    /'
    echo "  先去上游 config/config.go 的 DefaultRawConfig() 核实缺省值，再登记。"
    return 1
  fi
  if [ -n "$row_missing" ]; then
    echo "PREFLIGHT FAIL：这些界面顶层枚举选择器没在 KernelDefaults.strings 登记："
    printf '%s\n' "$row_missing" | sed 's/^/    /'
    echo "  先去上游 config/config.go 的 DefaultRawConfig() 核实缺省值，再登记。"
    return 1
  fi
  if [ -n "$picker_missing" ]; then
    echo "PREFLIGHT FAIL：这些界面枚举选择器没在 KernelDefaults.strings 登记："
    printf '%s\n' "$picker_missing" | sed 's/^/    /'
    echo "  先去上游 config/config.go 的 DefaultRawConfig() + constant/ 的映射表核实缺省值，再登记。"
    return 1
  fi
  if [ "$nested_parsed" -lt "$nested_sites" ]; then
    echo "PREFLIGHT FAIL：NToggle 调用点 $nested_sites 处，只解析出 $nested_parsed 处——"
    echo "  有调用被写成分行，预检会看不见它。请把 NToggle 调用保持单行。"
    return 1
  fi
  if [ "$top_parsed" -lt "$top_sites" ]; then
    echo "PREFLIGHT FAIL：ToggleRow 调用点 $top_sites 处，只解析出 $top_parsed 处——"
    echo "  有调用被写成分行，预检会看不见它。请把 ToggleRow 调用保持单行。"
    return 1
  fi
  if [ "$row_parsed" -lt "$row_sites" ]; then
    echo "PREFLIGHT FAIL：PickerRow 调用点 $row_sites 处，只解析出 $row_parsed 处——"
    echo "  有调用被写成分行，预检会看不见它。请把 PickerRow 调用保持单行。"
    return 1
  fi
  if [ "$picker_parsed" -lt "$picker_sites" ]; then
    echo "PREFLIGHT FAIL：NPicker 调用点 $picker_sites 处，只解析出 $picker_parsed 处——"
    echo "  有调用被写成分行，预检会看不见它。请把 NPicker 调用保持单行。"
    return 1
  fi
  echo "preflight kernel-defaults    OK    $nested_sites 个嵌套开关 + $top_sites 个顶层开关 + $picker_sites 个嵌套选择器 + $row_sites 个顶层选择器均已登记"
  return 0
}

# design-audit 自测：Swift 词法过滤（注释/字符串/原生正则字面量）与各门禁边界。
preflight_design_audit() {
  local py out
  if command -v python3 >/dev/null 2>&1; then
    py="$(command -v python3)"
  elif [ -x /usr/bin/python3 ]; then
    py="/usr/bin/python3"
  else
    echo "PREFLIGHT FAIL：design-audit 需要 python3"
    return 1
  fi
  if [ ! -f "$ROOT/Tests/DesignAudit/main.py" ]; then
    echo "PREFLIGHT FAIL：缺少 Tests/DesignAudit/main.py"
    return 1
  fi
  if out="$("$py" "$ROOT/Tests/DesignAudit/main.py" 2>&1)"; then
    echo "preflight design-audit       OK    $(printf '%s\n' "$out" | grep -c '✓') 个用例"
    return 0
  fi
  printf '%s\n' "$out" | sed 's/^/    /'
  echo "PREFLIGHT FAIL：design-audit 回归用例失败"
  return 1
}

# 打包脚本顺序预检：codesign mihomo 必须早于 shasum 写 kernel-manifest.json。
# 2026-12-29 事故：make.sh 先算哈希后 codesign，Mach-O 被写入 LC_CODE_SIGNATURE
# 后哈希改变，Helper 在首次安装时 100% 拒绝 root 启动并回退用户态。
preflight_kernel_manifest_order() {
  local py
  py="$(command -v python3 || echo /usr/bin/python3)"
  "$py" - "$ROOT" <<'PY'
import sys, re
root = sys.argv[1]
bad = []
for rel in ("make.sh", "Scripts/package.sh", "Scripts/build-debug.sh"):
    raw = open(f"{root}/{rel}", encoding="utf-8").read()
    # Join shell line continuations (\ + newline) so multi-line codesign is one logical line.
    logical = raw.replace("\\\n", " ")
    text_lines = []
    pos = 0
    for line in logical.splitlines(True):
        if not line.lstrip().startswith("#"):
            text_lines.append((pos, line))
        pos += len(line)
    sign_hits = [pos for pos, line in text_lines
                 if "codesign" in line and "mihomo" in line and "kernel-manifest" not in line]
    # Hash-write positions: lines running shasum on mihomo (not MIHOMO_SHA256 constant) or writing manifest.
    hash_hits = [pos for pos, line in text_lines
                 if (("shasum" in line and "mihomo" in line.lower()) or ("kernel-manifest.json" in line and "rm -f" not in line))]
    manifest_pos = min(hash_hits) if hash_hits else -1
    if manifest_pos == -1 or not sign_hits or min(sign_hits) > manifest_pos:
        bad.append(f"{rel}: sign_hits={sign_hits} manifest_at={manifest_pos}")
if bad:
    print("\n".join(bad))
    sys.exit(1)
sys.exit(0)
PY
}

# ── 执行 ───────────────────────────────────────────────────────────────

FILTER=""
LIST_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --only) FILTER="${2:-}"; shift 2 ;;
    --list) LIST_ONLY=1; shift ;;
    -h|--help) sed -n '1,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) echo "未知参数：$1"; exit 2 ;;
  esac
done

if [ "$LIST_ONLY" = 1 ]; then
  for entry in "${SUITES[@]}"; do
    echo "${entry%%::*}"
  done
  exit 0
fi

pass=0; fail=0; miss=0
declare -a RESULTS=()

if [ -z "$FILTER" ] || case "$FILTER" in *kernel*) true ;; *) false ;; esac; then
  if ! preflight_kernel_defaults; then
    fail=$((fail+1))
    RESULTS+=("FAIL    kernel-defaults  预检：界面开关未登记或缺省值未核实")
  fi
fi

if [ -z "$FILTER" ] || case "$FILTER" in *kernel*) true ;; *) false ;; esac; then
  if out="$(preflight_kernel_manifest_order 2>&1)"; then
    echo "preflight kernel-manifest OK    打包脚本均在签名 mihomo 后生成哈希清单"
  else
    printf '%s\n' "$out" | sed 's/^/    /'
    fail=$((fail+1))
    RESULTS+=("FAIL    kernel-manifest  预检：打包脚本先算哈希后签名或缺自检")
  fi
fi

if [ -z "$FILTER" ] || case "$FILTER" in *design*) true ;; *) false ;; esac; then
  if ! preflight_design_audit; then
    fail=$((fail+1))
    RESULTS+=("FAIL    design-audit  预检：扫描脚本回归用例失败")
  fi
fi

for entry in "${SUITES[@]}"; do
  name="${entry%%::*}"
  files="${entry#*:::}"
  [ -n "$FILTER" ] && case "$name" in *"$FILTER"*) ;; *) continue ;; esac

  # 缺文件与测试失败必须分开报：前者是环境没装好，后者才是产品坏了。
  missing=""
  for f in $files; do
    [ -f "$f" ] || missing="$missing ${f#$ROOT/}"
  done
  if [ -n "$missing" ]; then
    miss=$((miss+1))
    RESULTS+=("MISS    $name  缺:$missing")
    printf "%-24s %-8s %s\n" "$name" "MISSING" "缺文件:${missing}"
    continue
  fi

  if ! xcrun swiftc -O $files -o "$OUT/$name" 2>"$OUT/$name.err"; then
    fail=$((fail+1))
    reason="$(grep -m1 'error:' "$OUT/$name.err" | sed 's/.*error: //' | cut -c1-70)"
    RESULTS+=("COMPILE $name  $reason")
    printf "%-24s %-8s %s\n" "$name" "COMPILE-ERROR" "$reason"
    continue
  fi

  if "$OUT/$name" >"$OUT/$name.out" 2>&1; then
    n=$(grep -c '✓' "$OUT/$name.out")
    pass=$((pass+1))
    RESULTS+=("PASS    $name  ${n} 断言")
    printf "%-24s %-8s %s\n" "$name" "PASS" "${n} 断言"
  else
    fail=$((fail+1))
    detail="$(grep -E '^失败|[0-9]+ 项失败|^✗' "$OUT/$name.out" | tail -1)"
    RESULTS+=("FAIL    $name  $detail")
    printf "%-24s %-8s %s\n" "$name" "FAIL" "$detail"
    echo "   ── 失败上下文（末 12 行）──"
    grep -E '✗' "$OUT/$name.out" | head -12 | sed 's/^/   /'
  fi
done

echo ""
echo "════════════════════════════════════════════════"
printf "回归汇总：PASS %d   FAIL %d   MISSING %d\n" "$pass" "$fail" "$miss"
if [ "$miss" -gt 0 ]; then
  echo ""
  echo "有套件的测试文件不在工作区，请检查 Tests/ 目录是否完整（历史分支若缺失可尝试）："
  echo "    bash Scripts/restore-tests.sh"
fi
if [ "$fail" -eq 0 ] && [ "$miss" -eq 0 ]; then
  echo "全部通过。"
  exit 0
fi
echo "存在未通过或缺失的套件。"
exit 1
