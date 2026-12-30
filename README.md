<div align="center">

<img src="Sources/Resources/Assets.xcassets/AppIcon.appiconset/icon_512x512.png" alt="ClashHalo" width="120">

# ClashHalo

**macOS 14+ 原生代理客户端 · 直接编排官方 `mihomo`（Clash.Meta）内核**

![macOS](https://img.shields.io/badge/macOS-14%2B-007AFF?style=flat-square&logo=apple&logoColor=white)
![Swift](https://img.shields.io/badge/Swift-6.0%2B-F05138?style=flat-square&logo=swift&logoColor=white)
![Version](https://img.shields.io/badge/version-v1.8.2-65428A?style=flat-square)
![License](https://img.shields.io/badge/license-GPL--3.0-4078C0?style=flat-square&logo=gnu&logoColor=white)

</div>

少一层中间件，少一层不稳定。ClashHalo 用纯 Swift 原生编排：应用层负责界面与状态，独立签名的 Helper 处理特权操作，内核层直接驱动 `mihomo`。

> 当前版本 **v1.8.2**（build 176，Helper 1.0.37），仅支持 Apple Silicon（arm64）。历史变更见 [CHANGELOG.md](CHANGELOG.md)。

## 目录

- [核心特性](#核心特性)
- [架构](#架构)
- [快速开始](#快速开始)
- [内核管理](#内核管理)
- [自动更新](#自动更新)
- [特权服务 Helper](#特权服务-helper)
- [从源码构建](#从源码构建)
- [项目结构](#项目结构)
- [技术栈](#技术栈)
- [文档](#文档)
- [贡献](#贡献)
- [免责声明](#免责声明)
- [许可证](#许可证)

## 核心特性

| 分类 | 能力 |
| :--- | :--- |
| 🌐 网络 | 系统代理 / 特权 TUN / 局域网网关 / DNS 接管 |
| 📋 配置 | 本地 YAML / 远程订阅刷新与热重载 / 导入页内置 YAML 编辑器（粘贴、格式化、重新校验、自动命名导出）/ 一键清空（同时停代理与内核） |
| 🚀 内核 | 仓库内置官方 mihomo / 一键下载与切换 / 失败自动回滚 / 自定义源与本地导入 |
| 📊 可观测 | 连接列表 / 规则 / 流量 / 日志 / 菜单栏快捷入口 |
| 🔄 更新 | GitHub Releases 检查 / 一键下载安装 / Helper 自动升级 |

几点说明：

- **局域网网关**：把 Mac 变成局域网网关和 DNS 接管点，适合旁路由、家庭设备统一接管。
- **Tailnet**：使用系统 Tailscale 客户端；内置 Tailnet 节点已于 v1.6.0 移除。
- **网络面板**：内建 Zashboard，可查看内核面板与运行状态。

## 架构

应用分为三层，各自通过受控接口通信：

```mermaid
flowchart TB
    subgraph GUI["GUI 层 · SwiftUI"]
        AppModel["AppModel<br/>中心状态编排"]
        Pages["功能页面<br/>Dashboard / Proxies / Rules / Settings"]
        Design["DesignTokens<br/>设计系统真相源"]
    end

    subgraph Helper["Helper 层 · XPC 特权服务"]
        XPC["XPC 安全验证"]
        NetOps["系统代理 / TUN / 网关"]
        Upgrade["版本检测与升级"]
    end

    subgraph Kernel["内核层 · mihomo"]
        BuiltIn["仓库内置官方内核<br/>开箱即用 · 离线可复现"]
        HotReload["配置热重载"]
        REST["REST / WebSocket"]
    end

    AppModel --> Pages
    AppModel --> Design
    Pages -->|"XPC 调用"| XPC
    XPC --> NetOps
    XPC --> Upgrade
    AppModel -->|"REST 交互"| REST
    REST --> HotReload
    HotReload --> BuiltIn
```

- **GUI 层**：SwiftUI 界面与状态驱动，`AppModel` 为中心编排器。
- **Helper 层**：处理需要特权的网络操作与系统级清理，XPC 通信带安全验证。
- **内核层**：内置官方内核（[`Resources/Kernel/mihomo`](Resources/Kernel/mihomo)），配置热重载，经 REST API 交互。

## 快速开始

1. 从 [Releases](https://github.com/framecy/ClashHalo/releases) 下载最新 DMG。
2. 把 `ClashHalo.app` 拖入「应用程序」并首次打开。
3. 本版为 ad-hoc 签名，若被系统拦截：右键 →「打开」，或在系统设置 →「隐私与安全性」点「仍要打开」；也可执行：

```bash
xattr -dr com.apple.quarantine /Applications/ClashHalo.app
```

> DMG 内附 `0-重要！请先双击我.command`，双击可自动安装并解除隔离标记。

## 内核管理

在内核管理界面可以检查、下载并切换官方 `mihomo` 内核：

- 检查并下载新版本，一键启用已下载版本；切换失败自动回滚到旧内核，代理不会卡在半途。
- 下载方式支持**自定义镜像源**，也可**从本地导入** `.gz` 压缩包或二进制文件。
- 下载与检查直连 GitHub，不经系统代理；二进制会做架构、版本与大小校验。

## 自动更新

1. 打开「设置 → 关于 ClashHalo」，点击「检查更新」。
2. 发现新版本后点击「下载更新」，下载完成后自动打开 DMG。

> 需要能访问 GitHub API（`api.github.com`）。

## 特权服务 Helper

ClashHalo 用特权服务管理系统代理和 TUN 模式：

- **自动升级**：启动时自动检测并在需要时升级 Helper。
- **手动管理**：在「设置 → 权限与 Helper」可安装、升级或卸载，也可点击「检查」验证连接与版本。
- **故障恢复**：卸载 Helper 需二次确认；异常时可卸载后重新安装。

## 从源码构建

```bash
# 打包生成 DMG（会自增 build 号；内核优先取仓库内置，缺失/版本不符才从 GitHub 下载兜底）
bash make.sh

# 本地调试构建（嵌入 Helper 与内置内核，不 bump build）
bash Scripts/build-debug.sh

# 或直接 xcodebuild（纯 Debug 不会嵌入 Helper 与内置内核）
xcodebuild -project ClashHalo.xcodeproj -scheme ClashHalo -configuration Debug build

# 纯逻辑回归与设计门禁（CI 在 push 到 main 或 PR 时自动执行）
bash Scripts/run-tests.sh
bash Scripts/design-audit.sh
bash Scripts/audit.sh --no-tests
```

## 项目结构

```text
ClashHalo/
├── Sources/
│   ├── App/          # App 入口、窗口、菜单栏、主路由
│   ├── Model/        # 状态、配置/订阅、连接与代理业务
│   ├── UI/           # SwiftUI 页面
│   ├── XPC/          # Helper 通信与特权操作、内核管理
│   ├── Helper/       # 特权服务代码
│   └── Core/         # 规则校验与行扫描 YAML 编辑
├── Resources/
│   ├── Kernel/mihomo         # 内置 mihomo 内核（版本由 make.sh 的 MIHOMO_VERSION pin）
│   └── Panels/zashboard/dist/ # 内置 Zashboard 面板
├── Docs/             # 设计系统与网关配置指南
├── Scripts/          # 打包、签名与回归测试脚本
├── Tests/            # 纯逻辑回归套件
├── make.sh           # 本地 Release 打包主脚本
├── AGENTS.md         # 给 AI 编码代理的工程约定
└── CHANGELOG.md      # 版本变更记录
```

## 技术栈

| 项目 | 说明 |
| :--- | :--- |
| 语言 | Swift 6.0+ |
| 框架 | SwiftUI、Combine、AppKit |
| 系统要求 | macOS 14.0+ |
| 开发工具 | Xcode 16.0+ |
| 显示器 | 支持所有分辨率（1080p / 1440p / 4K / 5K） |
| 依赖 | 无第三方依赖 |

## 文档

- [设计系统](Docs/design.md)
- [局域网网关中枢配置指南](Docs/GatewayGuide.md)
- [更新记录](CHANGELOG.md)
- [工程约定（AGENTS.md）](AGENTS.md)

## 贡献

欢迎提交 Issue 和 Pull Request。

## 免责声明

本项目仅用于网络技术学习与管理，不内置、不提供、不分发任何形式的代理节点服务。请遵守所在地法律法规。

## 许可证

本项目采用 **GNU General Public License v3.0 (GPL-3.0)**，详见 [LICENSE](LICENSE)。

---

**项目主页**：https://github.com/framecy/ClashHalo  
**问题反馈**：https://github.com/framecy/ClashHalo/issues
