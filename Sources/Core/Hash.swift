import Foundation
import CryptoKit

/// SHA1 hex digest, used only to skip engine reloads when a profile's YAML is unchanged.
enum Sha1 {
    static func hex(_ s: String) -> String {
        Insecure.SHA1.hash(data: Data(s.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}
