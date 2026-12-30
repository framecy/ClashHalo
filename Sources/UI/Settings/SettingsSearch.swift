import SwiftUI

private struct SettingsSearchQueryKey: EnvironmentKey {
    static let defaultValue = ""
}

private struct SettingsSearchCardTitleKey: EnvironmentKey {
    static let defaultValue = ""
}

extension EnvironmentValues {
    var settingsSearchQuery: String {
        get { self[SettingsSearchQueryKey.self] }
        set { self[SettingsSearchQueryKey.self] = newValue }
    }
    var settingsSearchCardTitle: String {
        get { self[SettingsSearchCardTitleKey.self] }
        set { self[SettingsSearchCardTitleKey.self] = newValue }
    }
}

enum SettingsSearch {
    static func matches(query: String, cardTitle: String, label: String, key: String) -> Bool {
        isCardVisible(query: query, cardTitle: cardTitle, rows: [(label, key)])
    }

    /// Does not match the card title; `isRowVisible` handles that.
    static func isRowMatch(query: String, label: String, key: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        return label.lowercased().contains(q) || key.lowercased().contains(q)
    }

    static func isCardVisible(query: String, cardTitle: String, rows: [(label: String, key: String)]) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        if cardTitle.lowercased().contains(q) { return true }
        return rows.contains { isRowMatch(query: q, label: $0.label, key: $0.key) }
    }

    /// When the card header itself matches the query, every row in that card is shown.
    static func isRowVisible(query: String, cardTitle: String, label: String, key: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        if cardTitle.lowercased().contains(q) { return true }
        return isRowMatch(query: q, label: label, key: key)
    }
}

/// Defaults for settings rows that `KernelDefaults` does not cover.
enum SettingsDefaults {
    static let ints: [String: Int] = [
        "geo-update-interval": 24,
        "keep-alive-interval": 15,
        "keep-alive-idle": 600
    ]

    static let strings: [String: String] = [
        "interface-name": "",
        "bind-address": "*"
    ]

    static func bool(for key: String) -> Bool? {
        guard KernelDefaults.isKnownBool(parent: "", key: key) else { return nil }
        return KernelDefaults.bool(parent: "", key: key)
    }

    static func string(for key: String) -> String? {
        if let v = KernelDefaults.string(parent: "", key: key) { return v }
        return strings[key]
    }

    static func int(for key: String) -> Int? { ints[key] }
}
