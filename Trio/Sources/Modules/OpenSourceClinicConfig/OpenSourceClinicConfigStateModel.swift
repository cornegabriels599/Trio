import Combine
import Foundation

extension OpenSourceClinicConfigModule {
    final class StateModel: BaseStateModel<OpenSourceClinicConfigModule.Provider> {
        @Published var url: String = ""
        @Published var token: String = ""
        @Published var isEnabled: Bool = false
        @Published var syncInterval: TimeInterval = 300
        @Published var isTesting: Bool = false
        @Published var testResult: String?
        @Published var lastSyncDate: Date?

        override func subscribe() {
            url = UserDefaults.standard.string(forKey: OpenSourceClinicConfig.Keys.url)
                ?? OpenSourceClinicConfig.Defaults.url
            token = OpenSourceClinicConfig.storedToken(in: provider.keychain)
            isEnabled = UserDefaults.standard.bool(forKey: OpenSourceClinicConfig.Keys.isEnabled)
            syncInterval = OpenSourceClinicConfig.syncInterval
            lastSyncDate = provider.openSourceClinicManager.lastSyncDate

            $url
                .dropFirst()
                .removeDuplicates()
                .sink { [weak self] _ in self?.save() }
                .store(in: &lifetime)
            $token
                .dropFirst()
                .removeDuplicates()
                .sink { [weak self] _ in
                    self?.save()
                    self?.provider.openSourceClinicManager.configurationDidChange()
                }
                .store(in: &lifetime)
            $isEnabled
                .dropFirst()
                .removeDuplicates()
                .sink { [weak self] enabled in
                    guard let self else { return }
                    self.save()
                    self.provider.openSourceClinicManager.configurationDidChange()
                    if enabled {
                        Task { await self.provider.openSourceClinicManager.syncAll() }
                    }
                }
                .store(in: &lifetime)
            $syncInterval
                .dropFirst()
                .removeDuplicates()
                .sink { [weak self] _ in
                    self?.save()
                    self?.provider.openSourceClinicManager.configurationDidChange()
                }
                .store(in: &lifetime)
        }

        func save() {
            UserDefaults.standard.set(url, forKey: OpenSourceClinicConfig.Keys.url)
            UserDefaults.standard.set(isEnabled, forKey: OpenSourceClinicConfig.Keys.isEnabled)
            UserDefaults.standard.set(syncInterval, forKey: OpenSourceClinicConfig.Keys.syncInterval)
            OpenSourceClinicConfig.persistToken(token, in: provider.keychain)
        }

        func testConnection() async {
            save()
            isTesting = true
            testResult = nil
            do {
                try await provider.testConnection(url: url, token: token)
                testResult = "Connection successful"
            } catch {
                testResult = "Failed: \(error.localizedDescription)"
            }
            isTesting = false
        }

        func syncNow() async {
            save()
            await provider.openSourceClinicManager.syncAll()
            lastSyncDate = provider.openSourceClinicManager.lastSyncDate
        }

        func refreshStatus() {
            lastSyncDate = provider.openSourceClinicManager.lastSyncDate
            if token.isEmpty {
                token = OpenSourceClinicConfig.storedToken(in: provider.keychain)
            }
        }
    }
}
