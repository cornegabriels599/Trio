import Foundation

enum OpenSourceClinicConfig {
    enum Keys {
        static let url = "OpenSourceClinic.url"
        static let token = "OpenSourceClinic.token"
        static let isEnabled = "OpenSourceClinic.isEnabled"
        static let syncInterval = "OpenSourceClinic.syncInterval"
        static let lastSyncDate = "OpenSourceClinic.lastSyncDate"
    }

    enum Defaults {
        static let url = "https://api.opensource.clinic"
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
