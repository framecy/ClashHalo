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

    /// Row-level match used inside a card whose header is already filtered.
    /// `cardTitle` is only supplied so callers can pass `isRowMatch` alongside
    /// the card header; rows do NOT match the card title themselves, otherwise
    /// a card-header match would hide every row in the card.
    static func isRowMatch(query: String, label: String, key: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        return label.lowercased().contains(q) || key.lowercased().contains(q)
    }

    /// Card visibility: header matches, or at least one row in the card matches.
    static func isCardVisible(query: String, cardTitle: String, rows: [(label: String, key: String)]) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        if cardTitle.lowercased().contains(q) { return true }
        return rows.contains { isRowMatch(query: q, label: $0.label, key: $0.key) }
    }

    /// Whether a row should render inside a card. When the card header itself
    /// matches the query, every row in that card is shown; otherwise only the
    /// rows matching label/key are shown.
    static func isRowVisible(query: String, cardTitle: String, label: String, key: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        if cardTitle.lowercased().contains(q) { return true }
        return isRowMatch(query: q, label: label, key: key)
    }
}

/// Defaults for settings rows that are not part of `KernelDefaults` (which is
/// focused on toggles/pickers that have a kernel materialized default).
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
