import SwiftUI

// MARK: - 导入弹窗目标
//
// 每次展示都要生成新 id，`.sheet(item:)` 才会重建视图身份，弹窗里的 @State
// 不会沿用上一次打开的残留值。
struct ImportSheetTarget: Identifiable {
    let id = UUID()
    enum Source { case remote, local }
    let source: Source
}

// MARK: - 首次上手三步卡
//
// 完成度用真实状态推导，不要新增「已引导过」的持久化标志：用户删掉配置回来，
// 勾选必须自动消失。DIRECT/REJECT 这类内置项不算「选了节点」，否则一份纯直连
// 配置会显示已完成。

struct GettingStartedCard: View {
    @EnvironmentObject var M: AppModel
    @State private var importSheet: ImportSheetTarget? = nil

    private static let builtinProxies: Set<String> = [
        "DIRECT", "REJECT", "REJECT-DROP", "PASS", "COMPATIBLE",
    ]

    private static func hasProfile(_ M: AppModel) -> Bool { !M.store.profiles.isEmpty }

    private static func hasSelectedNode(_ M: AppModel) -> Bool {
        M.groups.contains { g in
            let now = g.now.trimmingCharacters(in: .whitespaces)
            return !now.isEmpty && !builtinProxies.contains(now.uppercased())
        }
    }

    private var step1Done: Bool { Self.hasProfile(M) }
    private var step2Done: Bool { Self.hasSelectedNode(M) }
    private var step3Done: Bool { M.systemProxyOn || M.tunOn }

    /// 仪表盘只在「完全没有配置」时展示这张卡。
    ///
    /// 不能改成「接管没开」：`systemProxyOn` / `tunOn` 冷启动时是默认 false，
    /// reconnect 后才同步（实测 +0.5s～+18s），本来就开着代理的用户每次启动都会
    /// 先看到这张卡再消失。
    static func shouldShowOnDashboard(_ M: AppModel) -> Bool {
        M.store.profiles.isEmpty
    }

    /// 必须先判断内核可达：这时 `systemProxyOn`/`tunOn` 才已同步过、不是默认值，
    /// 冷启动不会先闪一下。
    static func shouldShowAboveProfileList(_ M: AppModel) -> Bool {
        M.reachable && !(M.systemProxyOn || M.tunOn)
    }

    var body: some View {
        Card(title: "三步开始接管", icon: "sparkles", fillHeight: false) {
            VStack(alignment: .leading, spacing: DS.Spacing.m) {
                step(number: 1, title: "导入订阅",
                     detail: step1Done ? "已有 \(M.store.profiles.count) 个配置"
                                       : "粘贴订阅链接，或从本地 YAML 文件导入",
                     done: step1Done) {
                    HStack(spacing: DS.Spacing.s) {
                        Button("从本地导入") {
                            importSheet = ImportSheetTarget(source: .local)
                        }
                        .dsButton()
                        Button("导入订阅") {
                            importSheet = ImportSheetTarget(source: .remote)
                        }
                        .dsButton(.prominent)
                    }
                }
                Divider().overlay(DS.Palette.separator)
                step(number: 2, title: "选一个节点",
                     detail: step2Done ? "已在策略组中选定出口"
                                       : (step1Done ? "在「代理节点」里挑一个出口" : "导入订阅后可用"),
                     done: step2Done) {
                    Button("选择节点") { M.route = "proxies" }
                        .dsButton()
                        .disabled(!step1Done)
                }
                Divider().overlay(DS.Palette.separator)
                step(number: 3, title: "开启接管",
                     detail: step3Done
                        ? (M.tunOn ? "TUN 正在接管全部流量" : "系统代理正在接管遵守代理设置的应用")
                        : "系统代理只接管遵守代理设置的应用；TUN 接管全部流量，需要一次管理员授权",
                     done: step3Done) {
                    HStack(spacing: DS.Spacing.s) {
                        Button("系统代理") { M.toggleSystemProxy() }
                            .dsButton()
                            .disabled(!step1Done || M.engine.isBusy || M.systemProxyOn)
                        Button("TUN") { M.toggleTUN() }
                            .dsButton()
                            .disabled(!step1Done || M.engine.isBusy || M.tunOn)
                    }
                }
            }
        }
        .sheet(item: $importSheet) { target in
            switch target.source {
            case .remote: ImportRemoteSheet()
            case .local:  AddLocalSheet()
            }
        }
    }

    @ViewBuilder
    private func step<Action: View>(number: Int,
                                    title: String,
                                    detail: String,
                                    done: Bool,
                                    @ViewBuilder action: () -> Action) -> some View {
        HStack(alignment: .top, spacing: DS.Spacing.m) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(number).circle")
                .font(DS.Icon.font(DS.Icon.lg))
                .foregroundColor(done ? DS.Palette.ok : .secondary)
                .frame(width: DS.Icon.lg, alignment: .center)
                .accessibilityLabel(done ? "第 \(number) 步已完成" : "第 \(number) 步未完成")

            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                Text(title)
                    .font(.dsBodySemibold)
                    .foregroundColor(done ? .secondary : .primary)
                Text(detail)
                    .font(.dsCaption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: DS.Spacing.s)

            if !done { action() }
        }
    }
}

#Preview("Getting started") {
    GettingStartedCard()
        .environmentObject(AppModel.shared)
        .padding(DS.Spacing.xl)
        .frame(width: 640)
}
