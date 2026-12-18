// Where the phone keeps the Twitch/Kick stream key. Owner: Aryan.
//
// In plain words: the key is like a password for your channel (anyone with it can stream
// as you), so it goes in the iPhone's Keychain, Apple's encrypted password store. It is
// never written to a normal file, never printed or logged, and only ever sent to the
// streaming server itself. The server address (not secret) is kept in normal settings.
//
// Note for the team: on the laptop the key lives only in .env (see Working agreements in README.md). With no
// laptop, the phone has to hold it, and the Keychain is the safe place for that.

import Foundation
import Security

enum StreamKey {
    private static let service = "edu.umd.appdev.glassguard.streamkey"

    static func read() -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecReturnData as String: true,
                                    kSecMatchLimit as String: kSecMatchLimitOne]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String) {
        delete()
        guard !key.isEmpty else { return }
        let item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   // Only readable while the phone is unlocked, and never copied to backups.
                                   kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                   kSecValueData as String: Data(key.utf8)]
        SecItemAdd(item as CFDictionary, nil)
    }

    static func delete() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: service] as CFDictionary)
    }

    static var isSet: Bool { read()?.isEmpty == false }
}
