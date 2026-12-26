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
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        return cardTitle.lowercased().contains(q)
            || label.lowercased().contains(q)
            || key.lowercased().contains(q)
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
