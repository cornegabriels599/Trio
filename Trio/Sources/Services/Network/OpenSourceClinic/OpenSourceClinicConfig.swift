import CryptoKit
import Foundation

enum OpenSourceClinicConfig {
    static let archiveKey = "OpenSourceClinic.archiveScope.v1"
    static let archiveStatus = "OpenSourceClinic.archiveStatus"

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func archiveScope(_ url: URL?, _ token: String) -> String {
        guard let url, url.scheme == "https", url.host != nil, url.user == nil, url.password == nil,
              token.hasPrefix("osc_device_") else { return "" }
        return digest(url.absoluteString + "|" + token)
    }

    enum Keys {
        static let url = "OpenSourceClinic.url"
        static let token = "OpenSourceClinic.token"
        static let isEnabled = "OpenSourceClinic.isEnabled"
        static let syncInterval = "OpenSourceClinic.syncInterval"
        static let lastSyncDate = "OpenSourceClinic.lastSyncDate"
    }

    enum Defaults {
        static let url = "https://www.diabeside.eu"
        static let syncInterval: TimeInterval = 300
    }

    static var syncInterval: TimeInterval {
        let stored = UserDefaults.standard.double(forKey: Keys.syncInterval)
        return stored > 0 ? stored : Defaults.syncInterval
    }

    /// Reads the token from the keychain, then from UserDefaults used by earlier builds.
    /// A UserDefaults token is moved into the keychain once.
    static func storedToken(in keychain: Keychain) -> String {
        if let value = keychain.getValue(String.self, forKey: Keys.token), !value.isEmpty {
            return value
        }
        if let legacy = UserDefaults.standard.string(forKey: Keys.token), !legacy.isEmpty {
            keychain.setValue(legacy, forKey: Keys.token)
            UserDefaults.standard.removeObject(forKey: Keys.token)
            return legacy
        }
        return ""
    }

    /// Persists a non-empty token. An empty value does not wipe a token that is already on the device.
    static func persistToken(_ token: String, in keychain: Keychain) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        keychain.setValue(trimmed, forKey: Keys.token)
        UserDefaults.standard.removeObject(forKey: Keys.token)
    }
}
