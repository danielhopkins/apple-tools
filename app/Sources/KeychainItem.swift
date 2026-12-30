// One password in the Keychain, which is all the vault needs from it.
//
// 🛑 THERE IS NO UPDATE HERE, ON PURPOSE. The only secret stored this way opens
// the encrypted index, and replacing it makes the index unreadable for good.
// `add` therefore fails when an item exists, and `delete` is a separate act.
//
// 🛑 macOS HAS TWO KEYCHAINS, and `kSecUseDataProtectionKeychain` picks which
// one a call means. Every read and delete covers both. Adding that flag to the
// READ while an existing key sat in the FILE keychain made the key unreadable,
// the vault unmountable, and the index gone — `vec` then restarted in a loop
// against a database that no longer existed.

import Foundation
import Security

struct KeychainItem {
    let service: String
    let account: String
    /// A keychain file other than the login keychain. Only a test sets it.
    var file: SecKeychain? = nil

    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    private func query(dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: dataProtection,
        ]
        if !dataProtection, let file {
            query[kSecMatchSearchList as String] = [file]
        }
        return query
    }

    /// The password, or nil when it is CERTAIN that there is none.
    ///
    /// 🛑 A KEY THAT CANNOT BE READ IS NOT A KEY THAT IS GONE. A locked
    /// keychain and a deleted item both used to answer nil, and a caller that
    /// takes nil for "make a new one" then locks the user out of the old image.
    func read() throws -> String? {
        var refusal: OSStatus?
        for dataProtection in [true, false] {
            var query = query(dataProtection: dataProtection)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            switch status {
            case errSecSuccess:
                guard let data = item as? Data,
                      let password = String(data: data, encoding: .utf8) else {
                    throw Failure(description: "the vault key in the Keychain is damaged")
                }
                return password
            // ⚠️ No entitlement for the data protection keychain means this app
            // never stored anything there either. See `add`.
            case errSecItemNotFound, errSecMissingEntitlement: continue
            default: refusal = status
            }
        }
        if let refusal {
            throw Failure(description: "cannot read the vault key from the Keychain: "
                          + Self.explain(refusal))
        }
        return nil
    }

    /// Store a new password. Fails when there is one already.
    ///
    /// 🛑 THE DATA PROTECTION KEYCHAIN REFUSES THIS APP. It needs a
    /// `keychain-access-groups` entitlement, which needs a provisioning
    /// profile, and a Developer ID build has neither. Measured 2026-12-30 with
    /// this app's own entitlements: `SecItemAdd` answers -34018, so a new Mac
    /// could never make a vault. The file keychain takes it, and that is where
    /// the key of every existing vault is.
    func add(_ password: String) throws {
        var item = query(dataProtection: true)
        item[kSecValueData as String] = Data(password.utf8)
        // ⚠️ `AfterFirstUnlock`, not `WhenUnlocked`. The app refreshes the
        // index on a schedule while the screen is locked, and a key that
        // disappears at lock would break every one of those runs.
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecMissingEntitlement {
            item = query(dataProtection: false)
            item[kSecMatchSearchList as String] = nil
            if let file { item[kSecUseKeychain as String] = file }
            item[kSecValueData as String] = Data(password.utf8)
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw Failure(description: "cannot store the vault key: "
                          + Self.explain(status))
        }
    }

    /// ⚠️ BOTH KEYCHAINS. A delete that misses one leaves a working key behind
    /// after the user asked for the index to be destroyed.
    func delete() {
        for dataProtection in [true, false] {
            SecItemDelete(query(dataProtection: dataProtection) as CFDictionary)
        }
    }

    private static func explain(_ status: OSStatus) -> String {
        let text = SecCopyErrorMessageString(status, nil) as String?
        return "\(text ?? "unknown error") (OSStatus \(status))"
    }
}
