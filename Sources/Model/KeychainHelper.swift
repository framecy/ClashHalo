import Foundation
import Security

// MARK: - Keychain Security Helper

/// Secrets store for subscription URLs, Tailscale auth-key / API token, etc.
///
/// ClashHalo is **ad-hoc signed**, and a keychain item's default ACL is bound to
/// the current signing identity. Every rebuild or reinstall changes it, so the
/// item becomes unreadable. Two layers make secrets survive that: an open ACL,
/// and a `0600` file mirror under Application Support.
struct KeychainHelper {
    static let service = "com.clashhalo.secrets"

    /// Serializes every keychain mutation and the mirror write that precedes it.
    /// Callers arrive from MainActor and background stores alike; otherwise a
    /// re-seed and a user save could interleave their delete/add pairs.
    private static let storeLock = NSLock()

    /// Caller holds `storeLock`. Never shows an authorization dialog.
    @discardableResult
    private static func writeKeychainItem(account: String, data: Data) -> Bool {
        deleteKeychainItem(account: account)
        var status = errSecParam
        if let access = openAccess(descriptor: "ClashHalo secret \(account)") {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecValueData as String: data,
                kSecAttrAccess as String: access
            ]
            status = SecItemAdd(query as CFDictionary, nil)
        }
        if status != errSecSuccess {
            // The open-ACL add failed. Retry with the classic protection class so a
            // secret is still written; the mirror covers reinstall either way.
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            status = SecItemAdd(query as CFDictionary, nil)
        }
        return status == errSecSuccess
    }

    @discardableResult
    static func save(key: String, value: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        storeLock.lock()
        defer { storeLock.unlock() }
        // Refresh the mirror first so a Keychain ACL failure still leaves a
        // recoverable copy.
        writeMirror(account: key, value: value)
        // `kSecAttrAccess` and `kSecAttrAccessible` are mutually exclusive;
        // never set both on the same add.
        let status = writeKeychainItem(account: key, data: data)
        // The mirror alone is enough to survive reinstall, so it counts as success.
        return status || mirrorExists(account: key)
    }

    static func read(key: String) -> String? {
        // Mirror first: it never blocks, while a Keychain item ACL-locked to a
        // *previous* ad-hoc signing identity can stall on an authorization dialog.
        if let mirrored = readMirror(account: key), !mirrored.isEmpty {
            // Re-seed the Keychain synchronously. A detached write could land
            // after a later `save` and bring the old value back.
            if let data = mirrored.data(using: .utf8) {
                storeLock.lock()
                writeKeychainItem(account: key, data: data)
                storeLock.unlock()
            }
            return mirrored
        }
        // No mirror, so the Keychain is the only source. This can block if the
        // item is ACL-locked.
        if let value = readKeychainItem(account: key) {
            _ = save(key: key, value: value)
            return value
        }
        return nil
    }

    @discardableResult
    static func delete(key: String) -> Bool {
        storeLock.lock()
        defer { storeLock.unlock() }
        let kc = deleteKeychainItem(account: key)
        guard kc else {
            // Keychain 条目可能仍在：保留镜像并报告失败。否则下次 read() 会从
            // 存活的条目读出旧值并重建镜像，「删除」成了空操作。
            return false
        }
        let mir = deleteMirror(account: key)
        // 残留镜像同样会让值复活，所以镜像删不掉也算失败。镜像本就不存在时
        // deleteMirror 返回 false，要用 mirrorExists 区分。
        return mir || !mirrorExists(account: key)
    }

    /// Re-persist well-known accounts so the open ACL + mirror land *before* the
    /// next rebuild, even if nothing in this session reads them. Safe to call every
    /// launch.
    static func migrateKnownAccounts(_ accounts: [String]) {
        for account in accounts where !account.isEmpty {
            _ = read(key: account)
        }
    }

    // MARK: Keychain primitives

    private static func readKeychainItem(account: String) -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        // Suppress the authorization dialog: for an item ACL-locked to a previous
        // ad-hoc signing identity it would block forever in a headless launch.
        // The query then fails cleanly and we treat the item as not available.
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var dataTypeRef: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &dataTypeRef)
        guard status == errSecSuccess, let data = dataTypeRef as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    private static func deleteKeychainItem(account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// Build an ACL that does **not** pin the item to the current signing identity.
    /// `SecAccessCreate`'s second argument must be nil (any application may use the
    /// item). An empty array means **no** application may use it.
    /// The API is deprecated, but its replacement (`SecAccessControl`) cannot express
    /// "any app on this Mac" without a Team ID, which an ad-hoc build does not have.
    private static func openAccess(descriptor: String) -> SecAccess? {
        var access: SecAccess?
        let status = SecAccessCreate(descriptor as CFString, nil, &access)
        guard status == errSecSuccess else { return nil }
        return access
    }

    // MARK: Application Support mirror
    //
    // Layout: ~/Library/Application Support/ClashHalo/secrets/<sha1(account)>.token
    // Hashing keeps account names out of directory listings and odd characters out
    // of the path.

    static func mirrorFileName(forAccount account: String) -> String {
        Sha1.hex("\(service)|\(account)") + ".token"
    }

    /// Lets the regression suite avoid the real Application Support tree.
    static var mirrorDirectoryOverride: URL?

    static var mirrorDirectory: URL {
        if let override = mirrorDirectoryOverride { return override }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ClashHalo/secrets",
                                    isDirectory: true)
    }

    private static func mirrorURL(account: String) -> URL {
        mirrorDirectory.appendingPathComponent(mirrorFileName(forAccount: account),
                                               isDirectory: false)
    }

    private static func mirrorExists(account: String) -> Bool {
        FileManager.default.fileExists(atPath: mirrorURL(account: account).path)
    }

    private static func writeMirror(account: String, value: String) {
        let fm = FileManager.default
        let dir = mirrorDirectory
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [
                .posixPermissions: 0o700
            ])
            // base64 is deliberate obscurity, not encryption: a local attacker with
            // filesystem access already owns the machine.
            let payload = Data(value.utf8).base64EncodedData()
            let url = mirrorURL(account: account)
            // 先以 0600 建文件再落内容，不给其他本机用户留可读窗口。非原子覆写
            // 崩溃时最坏留下半截镜像，readMirror 解码失败会回落 Keychain 并重新播种。
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil,
                              attributes: [.posixPermissions: 0o600])
            }
            try payload.write(to: url, options: [])
            // 修复存量 0644 镜像；createFile 失败时 write 也会新建文件。
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            // Best-effort: Keychain may still hold the secret.
        }
    }

    private static func readMirror(account: String) -> String? {
        let url = mirrorURL(account: account)
        guard let data = try? Data(contentsOf: url),
              let decoded = Data(base64Encoded: data),
              let value = String(data: decoded, encoding: .utf8),
              !value.isEmpty else { return nil }
        return value
    }

    @discardableResult
    private static func deleteMirror(account: String) -> Bool {
        let url = mirrorURL(account: account)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }
}
