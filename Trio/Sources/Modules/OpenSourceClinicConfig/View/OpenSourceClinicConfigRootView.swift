import SwiftUI
import Swinject

extension OpenSourceClinicConfigModule {
    struct RootView: BaseView {
        let resolver: Resolver
        @StateObject var state = StateModel()

        @Environment(\.colorScheme) var colorScheme
        @Environment(AppState.self) var appState

        @AppStorage(OpenSourceClinicConfig.archiveKey) private var archiveScope = ""
        @AppStorage(OpenSourceClinicConfig.archiveStatus) private var archiveStatus = ""

        private var destination: String {
            OpenSourceClinicConfig.archiveScope(URL(string: state.url), state.token)
        }

        var body: some View {
            Form {
                Section(
                    header: Text("Diabeside"),
                    content: {
                        Toggle("Enable Sync", isOn: $state.isEnabled)
                            .tint(.green)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Server URL")
                                .font(.headline)
                            TextField("https://www.diabeside.eu", text: $state.url)
                                .textContentType(.URL)
                                .autocapitalization(.none)
                                .disableAutocorrection(true)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("API Token")
                                .font(.headline)
                            SecureField("osc_device_...", text: $state.token)
                                .textContentType(.password)
                                .autocapitalization(.none)
                            if !state.token.isEmpty {
                                Text("Saved token from this device is in use.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Sync Interval")
                                .font(.headline)
                            Picker("Interval", selection: $state.syncInterval) {
                                Text("5 min").tag(TimeInterval(300))
                                Text("10 min").tag(TimeInterval(600))
                                Text("15 min").tag(TimeInterval(900))
                                Text("30 min").tag(TimeInterval(1800))
                            }
                            .pickerStyle(.segmented)
                        }
                    }
                ).listRowBackground(Color.chart)

                Section(
                    header: Text("Trio archive"),
                    content: {
                        Toggle("Archive extended history", isOn: Binding(
                            get: { !destination.isEmpty && archiveScope == destination },
                            set: { enabled in
                                state.save()
                                archiveStatus = ""
                                archiveScope = enabled ? destination : ""
                                if enabled { Task { await state.syncNow() } }
                            }
                        ))
                        .disabled(destination.isEmpty && archiveScope.isEmpty)
                        Text("Sends available local history and future changes to the configured HTTPS server, including glucose, insulin, meals, pump events, forecasts, loop decisions and settings. Turning this off stops future archive uploads. Existing copies remain on the server.")
                            .font(.footnote)
                        if !archiveScope.isEmpty && archiveScope == destination {
                            Text(state.isEnabled ? archiveStatus : "Sync paused").font(.footnote)
                        }
                    }
                ).listRowBackground(Color.chart)

                Section(
                    header: Text("Connection"),
                    content: {
                        Button {
                            Task { await state.testConnection() }
                        } label: {
                            HStack {
                                if state.isTesting {
                                    ProgressView()
                                        .padding(.trailing, 8)
                                }
                                Text(state.isTesting ? "Testing..." : "Test Connection")
                            }
                        }
                        .disabled(state.isTesting || state.token.isEmpty)

                        if let result = state.testResult {
                            Text(result)
                                .foregroundColor(result.contains("successful") ? .green : .red)
                                .font(.caption)
                        }

                        Button {
                            Task { await state.syncNow() }
                        } label: {
                            HStack {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                Text("Sync Now")
                            }
                        }
                        .disabled(!state.isEnabled || state.token.isEmpty)

                        if let lastSync = state.lastSyncDate {
                            HStack {
                                Text("Last sync")
                                Spacer()
                                Text(lastSync, style: .relative)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                ).listRowBackground(Color.chart)

                Section(
                    header: Text("Help"),
                    content: {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Connect Trio to your Nightscout instance in Diabeside.")
                                .font(.footnote)
                            Text(
                                "Trio uploads glucose, treatments, IOB/COB, and therapy settings automatically at the interval you choose. You can also tap Sync Now."
                            )
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            Text("Use the Trio device token for your Nightscout instance in Diabeside.")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                    }
                ).listRowBackground(Color.chart)
            }
            .scrollContentBackground(.hidden)
            .background(appState.trioBackgroundColor(for: colorScheme))
            .navigationTitle("Diabeside")
            .navigationBarTitleDisplayMode(.automatic)
            .onAppear {
                configureView()
                state.refreshStatus()
            }
            .onDisappear { state.save() }
        }
    }
}
