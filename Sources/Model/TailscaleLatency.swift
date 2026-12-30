enum TailscaleLatency {

    /// Without an exit node, mihomo fails a public dial outright and does not fall back to direct,
    /// so the regular delay test would always mark the node as failed.
    static func usesPublicURLTest(nodeType: String, exitNode: String) -> Bool {
        guard nodeType.caseInsensitiveCompare("Tailscale") == .orderedSame
                || nodeType.caseInsensitiveCompare("tailscale") == .orderedSame else {
            return true
        }
        return !exitNode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Marks a peer-only tailscale node in `Node.delay`. Distinct from 0 (untested) and any real RTT.
    static let peerOnlySentinel = -2
}
