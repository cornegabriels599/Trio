import Foundation

extension OpenSourceClinicConfigModule {
    final class Provider: BaseProvider, OpenSourceClinicConfigProvider {
        @Injected() var openSourceClinicManager: OpenSourceClinicManager!
        @Injected() var keychain: Keychain!

        func testConnection(url: String, token: String) async throws {
            UserDefaults.standard.set(url, forKey: OpenSourceClinicConfig.Keys.url)
            OpenSourceClinicConfig.persistToken(token, in: keychain)
            try await openSourceClinicManager.testConnection()
        }
    }
}
