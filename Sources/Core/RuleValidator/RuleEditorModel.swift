import Foundation
import Combine

@MainActor
public final class RuleEditorModel: ObservableObject {
    @Published public var nodes: [RuleNode] = []
    @Published public var errorMessage: String? = nil
    @Published public var lastDiffSummary: String = ""
    @Published public var lastAffectedRange: String = ""
    
    private var targetFilePath: String
    private var originalYaml: String = ""
    /// `load()` 时的节点快照。保存时据此只改动对应的行，按节点重建整个 rules 块会丢掉块内注释。
    private var loadedNodes: [RuleNode] = []

    public var pendingDiffItems: [RuleDiffItem] { RuleDiff.diff(before: loadedNodes, after: nodes) }
    public var pendingDiffSummary: String { RuleDiff.summary(pendingDiffItems) }
    public var pendingAffectedRange: String { RuleDiff.affectedRange(before: loadedNodes, after: nodes) ?? "" }
    public var hasPendingChanges: Bool { !pendingDiffItems.isEmpty }
    
    public init(targetFilePath: String) {
        self.targetFilePath = targetFilePath
    }
    
    public func setTargetPath(_ path: String) {
        self.targetFilePath = path
    }
    
    public func load() {
        do {
            let yaml = try String(contentsOfFile: targetFilePath, encoding: .utf8)
            self.originalYaml = yaml
            self.loadedNodes = YamlRuleASTEngine.extractRules(from: yaml).sorted { $0.sort < $1.sort }
            self.nodes = loadedNodes
        } catch {
            self.errorMessage = "加载配置失败：\(error.localizedDescription)"
        }
    }
    
    public func save() -> Bool {
        do {
            for i in 0..<nodes.count {
                nodes[i].sort = i
            }
            let diffItems = RuleDiff.diff(before: loadedNodes, after: nodes)
            self.lastDiffSummary = RuleDiff.summary(diffItems)
            self.lastAffectedRange = RuleDiff.affectedRange(before: loadedNodes, after: nodes) ?? ""
            // 必须保留 rules 块内的注释与空行，不能按节点重建整块。
            let newYaml = try YamlRuleASTEngine.injectRulesPreservingComments(
                nodes, into: originalYaml, loadedNodes: loadedNodes)
            // 审计基线取写盘前的磁盘内容，不能用 originalYaml：load 之后别的写点可能已改过文件。
            let before = (try? String(contentsOfFile: targetFilePath, encoding: .utf8))
                .map(ConfigWriteAudit.flattenedScalars(in:))
            try newYaml.write(toFile: targetFilePath, atomically: true, encoding: .utf8)
            if let before {
                ConfigWriteAudit.record(
                    writer: "RuleEditorModel.save",
                    path: targetFilePath,
                    changes: ConfigWriteAudit.changes(
                        from: before,
                        to: ConfigWriteAudit.flattenedScalars(in: newYaml)
                    )
                )
            }
            // 两个基线都要推进到刚落盘的内容：旧的 `originalYaml` 会在下次保存时回滚别的写点的改动；
            // 旧的 `loadedNodes` 会让注释失去锚点，全部被搬到块尾。
            self.originalYaml = newYaml
            self.loadedNodes = nodes
            // The live config.yaml carries the tailnet auth-key in plain text, so every writer must keep it 0600.
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetFilePath)
            return true
        } catch {
            self.errorMessage = "保存失败：\(error.localizedDescription)"
            return false
        }
    }
    
    public func addNode(_ node: RuleNode) {
        var n = node
        n.sort = 0
        nodes.insert(n, at: 0)
    }
    
    public func updateNode(id: UUID, with node: RuleNode) {
        if let index = nodes.firstIndex(where: { $0.id == id }) {
            nodes[index] = node
        }
    }
    
    public func deleteNodes(ids: Set<UUID>) {
        nodes.removeAll { ids.contains($0.id) }
    }
    
    public func toggleNodes(ids: Set<UUID>, isEnabled: Bool) {
        for i in 0..<nodes.count {
            if ids.contains(nodes[i].id) {
                nodes[i].isEnabled = isEnabled
            }
        }
    }
    
    public func toggleNode(id: UUID) {
        if let index = nodes.firstIndex(where: { $0.id == id }) {
            nodes[index].isEnabled.toggle()
        }
    }
    
    public func moveNode(from source: IndexSet, to destination: Int) {
        nodes.move(fromOffsets: source, toOffset: destination)
    }
}
