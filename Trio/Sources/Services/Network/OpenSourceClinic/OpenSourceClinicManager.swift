import Combine
import CoreData
import Foundation
import Swinject
import UIKit

protocol OpenSourceClinicManager {
    func syncAll() async
    func uploadGlucose() async
    func uploadPreferences() async
    func uploadTherapyProfile() async
    func testConnection() async throws
    func configurationDidChange()
    var isEnabled: Bool { get }
    var lastSyncDate: Date? { get }
}

final class BaseOpenSourceClinicManager: OpenSourceClinicManager, Injectable {
    @Injected() private var keychain: Keychain!
    @Injected() private var storage: FileStorage!
    @Injected() private var settingsManager: SettingsManager!
    @Injected() private var notificationCenter: NotificationCenter!
    @Injected() private var broadcaster: Broadcaster!

    private let api = OpenSourceClinicAPI()
    private var backgroundContext = CoreDataStack.shared.newTaskContext()
    private let viewContext = CoreDataStack.shared.persistentContainer.viewContext
    private var subscriptions = Set<AnyCancellable>()
    private var timerCancellable: AnyCancellable?
    private let dataChanged = PassthroughSubject<Void, Never>()
    private var inFlightSync: Task<Void, Never>?
    private let syncLock = NSLock()

    private let glucoseControllerDelegate = FetchedResultsControllerDelegate()
    private let carbControllerDelegate = FetchedResultsControllerDelegate()
    private let pumpControllerDelegate = FetchedResultsControllerDelegate()
    private let determinationControllerDelegate = FetchedResultsControllerDelegate()

    private lazy var glucoseController: NSFetchedResultsController<GlucoseStored> = {
        makeController(
            entity: GlucoseStored.self,
            key: "date",
            predicate: NSPredicate.predicateForOneDayAgo,
            delegate: glucoseControllerDelegate
        )
    }()

    private lazy var carbController: NSFetchedResultsController<CarbEntryStored> = {
        makeController(
            entity: CarbEntryStored.self,
            key: "date",
            predicate: NSPredicate.carbsHistory,
            delegate: carbControllerDelegate
        )
    }()

    private lazy var pumpController: NSFetchedResultsController<PumpEventStored> = {
        makeController(
            entity: PumpEventStored.self,
            key: "timestamp",
            predicate: NSPredicate(format: "timestamp >= %@", Date.oneDayAgo as NSDate),
            delegate: pumpControllerDelegate
        )
    }()

    private lazy var determinationController: NSFetchedResultsController<OrefDetermination> = {
        makeController(
            entity: OrefDetermination.self,
            key: "timestamp",
            predicate: NSPredicate.predicateFor30MinAgoForDetermination,
            delegate: determinationControllerDelegate
        )
    }()

    var lastSyncDate: Date? {
        get {
            let interval = UserDefaults.standard.double(forKey: OpenSourceClinicConfig.Keys.lastSyncDate)
            guard interval > 0 else { return nil }
            return Date(timeIntervalSince1970: interval)
        }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.timeIntervalSince1970, forKey: OpenSourceClinicConfig.Keys.lastSyncDate)
            } else {
                UserDefaults.standard.removeObject(forKey: OpenSourceClinicConfig.Keys.lastSyncDate)
            }
        }
    }

    init(resolver: Resolver) {
        injectServices(resolver)
        _ = OpenSourceClinicConfig.storedToken(in: keychain)
        broadcaster.register(SettingsObserver.self, observer: self)
        broadcaster.register(PreferencesObserver.self, observer: self)
        wireTriggers()
        restartTimer()
        Task { await syncIfDue() }
    }

    var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: OpenSourceClinicConfig.Keys.isEnabled) && !token.isEmpty
    }

    private var baseURL: URL {
        let urlString = UserDefaults.standard.string(forKey: OpenSourceClinicConfig.Keys.url)
            ?? OpenSourceClinicConfig.Defaults.url
        return URL(string: urlString) ?? URL(string: OpenSourceClinicConfig.Defaults.url)!
    }

    private var token: String {
        OpenSourceClinicConfig.storedToken(in: keychain)
    }

    func configurationDidChange() {
        restartTimer()
    }

    // MARK: - Full Sync

    func syncAll() async {
        guard isEnabled else { return }
        await performSync()
    }

    func uploadGlucose() async {
        await syncIfDue()
    }

    func uploadPreferences() async {
        await syncIfDue()
    }

    func uploadTherapyProfile() async {
        await syncIfDue()
    }

    func testConnection() async throws {
        guard !token.isEmpty else {
            throw OpenSourceClinicAPI.APIError.unauthorized
        }
        try await api.testConnection(baseURL: baseURL, token: token)
    }

    // MARK: - Scheduling

    private func wireTriggers() {
        let onChange = { [weak self] in
            _ = self?.dataChanged.send()
        }
        glucoseControllerDelegate.onContentChange = onChange
        carbControllerDelegate.onContentChange = onChange
        pumpControllerDelegate.onContentChange = onChange
        determinationControllerDelegate.onContentChange = onChange

        dataChanged
            .debounce(for: .seconds(8), scheduler: DispatchQueue.main)
            .sink { [weak self] in
                Task { await self?.syncIfDue() }
            }
            .store(in: &subscriptions)

        Task { @MainActor in
            do {
                try self.glucoseController.performFetch()
                try self.carbController.performFetch()
                try self.pumpController.performFetch()
                try self.determinationController.performFetch()
            } catch {
                warning(.service, "opensource.clinic failed to start Core Data observers", error: error)
            }
        }

        notificationCenter
            .publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                Task { await self?.syncIfDue() }
            }
            .store(in: &subscriptions)
    }

    private func makeController<T: NSManagedObject>(
        entity: T.Type,
        key: String,
        predicate: NSPredicate,
        delegate: FetchedResultsControllerDelegate
    ) -> NSFetchedResultsController<T> {
        let request = NSFetchRequest<T>(entityName: String(describing: entity))
        request.sortDescriptors = [NSSortDescriptor(key: key, ascending: false)]
        request.predicate = predicate
        request.fetchLimit = 50
        let controller = NSFetchedResultsController(
            fetchRequest: request,
            managedObjectContext: viewContext,
            sectionNameKeyPath: nil,
            cacheName: nil
        )
        controller.delegate = delegate
        return controller
    }

    private func restartTimer() {
        timerCancellable?.cancel()
        guard isEnabled else { return }
        let interval = max(OpenSourceClinicConfig.syncInterval, 60)
        timerCancellable = Timer.publish(every: interval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                Task { await self?.syncIfDue() }
            }
    }

    private func syncIfDue() async {
        guard isEnabled else { return }
        if let lastSyncDate, Date().timeIntervalSince(lastSyncDate) < OpenSourceClinicConfig.syncInterval {
            return
        }
        await performSync()
    }

    private func performSync() async {
        syncLock.lock()
        if inFlightSync != nil {
            syncLock.unlock()
            await inFlightSync?.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let payload = try await self.buildSyncPayload()
                try await self.api.sync(baseURL: self.baseURL, token: self.token, payload: payload)
                self.lastSyncDate = Date()
                debug(.service, "opensource.clinic sync succeeded")
            } catch {
                warning(.service, "opensource.clinic sync failed", error: error)
            }
        }
        inFlightSync = task
        syncLock.unlock()
        await task.value
        syncLock.lock()
        inFlightSync = nil
        syncLock.unlock()
    }

    // MARK: - Data Fetching

    private func fetchRecentGlucose() async throws -> [BloodGlucose] {
        let results = try await CoreDataStack.shared.fetchEntitiesAsync(
            ofType: GlucoseStored.self,
            onContext: backgroundContext,
            predicate: NSPredicate.predicateForOneDayAgo,
            key: "date",
            ascending: false
        )

        return await backgroundContext.perform {
            guard let fetchedResults = results as? [GlucoseStored] else { return [] }
            return fetchedResults.map { result in
                BloodGlucose(
                    id: result.id?.uuidString ?? UUID().uuidString,
                    sgv: Int(result.glucose),
                    direction: BloodGlucose.Direction(from: result.direction ?? ""),
                    date: Decimal(result.date?.timeIntervalSince1970 ?? Date().timeIntervalSince1970) * 1000,
                    dateString: result.date ?? Date(),
                    unfiltered: Decimal(result.glucose),
                    filtered: Decimal(result.glucose),
                    noise: nil,
                    glucose: Int(result.glucose),
                    type: "sgv"
                )
            }
        }
    }

    private func fetchTreatments() async throws -> TreatmentsPayload {
        async let carbs = fetchCarbTreatments()
        async let insulin = fetchInsulinTreatments()
        let entries = try await carbs + insulin
        return TreatmentsPayload(entries: entries.sorted { $0.date > $1.date })
    }

    private func fetchCarbTreatments() async throws -> [TreatmentEntry] {
        let results = try await CoreDataStack.shared.fetchEntitiesAsync(
            ofType: CarbEntryStored.self,
            onContext: backgroundContext,
            predicate: NSPredicate.carbsHistory,
            key: "date",
            ascending: false,
            fetchLimit: 400
        )
        return await backgroundContext.perform {
            guard let items = results as? [CarbEntryStored] else { return [] }
            return items.compactMap { entry in
                guard !entry.isFPU else { return nil }
                return TreatmentEntry(
                    type: "carbs",
                    date: (entry.date ?? Date()).timeIntervalSince1970 * 1000,
                    insulin: nil,
                    carbs: Decimal(entry.carbs),
                    duration: nil,
                    rate: nil
                )
            }
        }
    }

    private func fetchInsulinTreatments() async throws -> [TreatmentEntry] {
        let predicate = NSPredicate(format: "timestamp >= %@", Date.oneDayAgo as NSDate)
        let results = try await CoreDataStack.shared.fetchEntitiesAsync(
            ofType: PumpEventStored.self,
            onContext: backgroundContext,
            predicate: predicate,
            key: "timestamp",
            ascending: false,
            fetchLimit: 400,
            relationshipKeyPathsForPrefetching: ["bolus", "tempBasal"]
        )
        return await backgroundContext.perform {
            guard let events = results as? [PumpEventStored] else { return [] }
            return events.compactMap { event in
                let date = (event.timestamp ?? Date()).timeIntervalSince1970 * 1000
                if event.type == PumpEventStored.EventType.bolus.rawValue
                    || event.type == PumpEventStored.EventType.smb.rawValue
                    || event.type == PumpEventStored.EventType.mealBolus.rawValue
                    || event.type == PumpEventStored.EventType.correctionBolus.rawValue
                    || event.type == PumpEventStored.EventType.snackBolus.rawValue
                    || event.type == PumpEventStored.EventType.isExternal.rawValue
                {
                    let amount = event.bolus?.amount as Decimal? ?? 0
                    return TreatmentEntry(
                        type: event.type == PumpEventStored.EventType.smb.rawValue ? "smb" : "bolus",
                        date: date,
                        insulin: amount,
                        carbs: nil,
                        duration: nil,
                        rate: nil
                    )
                }
                if event.type == PumpEventStored.EventType.tempBasal.rawValue,
                   let temp = event.tempBasal
                {
                    return TreatmentEntry(
                        type: "tempBasal",
                        date: date,
                        insulin: nil,
                        carbs: nil,
                        duration: Decimal(temp.duration),
                        rate: temp.rate as Decimal?
                    )
                }
                return nil
            }
        }
    }

    private func fetchDeviceStatus() async throws -> DeviceStatusPayload {
        let determinationResults = try await CoreDataStack.shared.fetchEntitiesAsync(
            ofType: OrefDetermination.self,
            onContext: backgroundContext,
            predicate: NSPredicate.all,
            key: "timestamp",
            ascending: false,
            fetchLimit: 1
        )
        let tddResults = try await CoreDataStack.shared.fetchEntitiesAsync(
            ofType: TDDStored.self,
            onContext: backgroundContext,
            predicate: NSPredicate.all,
            key: "date",
            ascending: false,
            fetchLimit: 1
        )

        let iobFile = storage.retrieve(OpenAPS.Monitor.iob, as: [IOBEntry].self)?.first

        return await backgroundContext.perform {
            let determination = (determinationResults as? [OrefDetermination])?.first
            let tdd = (tddResults as? [TDDStored])?.first?.total as Decimal?

            let iobPayload: IOBPayload? = {
                if let iobFile {
                    return IOBPayload(
                        iob: iobFile.iob,
                        basaliob: iobFile.basaliob,
                        bolusiob: iobFile.bolusiob,
                        activity: iobFile.activity
                    )
                }
                if let iob = determination?.iob as Decimal? {
                    return IOBPayload(iob: iob, basaliob: 0, bolusiob: 0, activity: 0)
                }
                return nil
            }()

            let cob: Decimal? = {
                if let cobValue = determination?.cob {
                    return Decimal(cobValue)
                }
                return nil
            }()

            return DeviceStatusPayload(iob: iobPayload, cob: cob, tdd: tdd)
        }
    }

    private func buildAutotunePayload() -> AutotunePayload? {
        guard let raw = storage.retrieveRaw(OpenAPS.Settings.autotune),
              let data = raw.data(using: .utf8),
              let file = try? JSONCoding.decoder.decode(AutotuneFile.self, from: data)
        else {
            return AutotunePayload(enabled: false, onlyBasals: false, recommended: nil)
        }

        return AutotunePayload(
            enabled: true,
            onlyBasals: false,
            recommended: AutotuneRecommended(
                carbRatio: file.carbRatio,
                isf: file.sensitivity,
                basal: file.basalProfile?.map {
                    BasalRate(start: $0.start, minutes: $0.minutes, rate: $0.rate)
                }
            )
        )
    }

    // MARK: - Payload Builders

    private func buildSyncPayload() async throws -> TrioSyncPayload {
        let glucoseEntries = try await fetchRecentGlucose()
        let units = settingsManager.settings.units == .mgdL ? "mg/dL" : "mmol/L"

        let glucose = GlucosePayload(
            units: units,
            entries: glucoseEntries.map { entry in
                let value: Decimal = settingsManager.settings.units == .mmolL
                    ? (entry.sgv ?? 0).asMmolL
                    : Decimal(entry.sgv ?? 0)
                return GlucoseEntry(
                    date: entry.dateString.timeIntervalSince1970 * 1000,
                    value: value,
                    direction: entry.direction?.rawValue ?? "None"
                )
            }
        )

        let profile = buildTherapyProfilePayload()
        let preferences = settingsManager.preferences
        let treatments = try await fetchTreatments()
        let deviceStatus = try await fetchDeviceStatus()

        let deviceInfo = DeviceInfo(
            app: "trio",
            version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            os: "ios",
            osVersion: UIDevice.current.systemVersion
        )

        return TrioSyncPayload(
            device: deviceInfo,
            timestamp: ISO8601DateFormatter().string(from: Date()),
            glucose: glucose,
            therapyProfile: profile,
            preferences: preferences,
            treatments: treatments,
            deviceStatus: deviceStatus,
            autotune: buildAutotunePayload()
        )
    }

    private func buildTherapyProfilePayload() -> TherapyProfilePayload {
        let basal = storage.retrieve(OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self) ?? []
        let isf = storage.retrieve(OpenAPS.Settings.insulinSensitivities, as: InsulinSensitivities.self)
        let cr = storage.retrieve(OpenAPS.Settings.carbRatios, as: CarbRatios.self)
        let targets = storage.retrieve(OpenAPS.Settings.bgTargets, as: BGTargets.self)
        let pump = storage.retrieve(OpenAPS.Settings.settings, as: PumpSettings.self)

        return TherapyProfilePayload(
            dia: pump?.insulinActionCurve ?? 4,
            basal: basal.map { TimeRate(time: $0.start, rate: $0.rate) },
            isf: isf?.sensitivities.map { TimeValue(time: $0.start, value: $0.sensitivity) } ?? [],
            carbRatio: cr?.schedule.map { TimeValue(time: $0.start, value: $0.ratio) } ?? [],
            targets: targets?.targets.map { TimeTarget(time: $0.start, low: $0.low, high: $0.high) } ?? [],
            maxBolus: pump?.maxBolus ?? 10,
            maxBasal: pump?.maxBasal ?? 3
        )
    }
}

extension BaseOpenSourceClinicManager: SettingsObserver {
    func settingsDidChange(_: TrioSettings) {
        Task { await syncIfDue() }
    }
}

extension BaseOpenSourceClinicManager: PreferencesObserver {
    func preferencesDidChange(_: Preferences) {
        Task { await syncIfDue() }
    }
}

private struct AutotuneFile: Decodable {
    let carbRatio: Decimal?
    let sensitivity: Decimal?
    let basalProfile: [BasalProfileEntry]?

    enum CodingKeys: String, CodingKey {
        case carbRatio = "carb_ratio"
        case sensitivity = "sens"
        case basalProfile = "basalprofile"
        case isf = "sensitivity"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        carbRatio = try container.decodeIfPresent(Decimal.self, forKey: .carbRatio)
        sensitivity = try container.decodeIfPresent(Decimal.self, forKey: .sensitivity)
            ?? container.decodeIfPresent(Decimal.self, forKey: .isf)
        basalProfile = try container.decodeIfPresent([BasalProfileEntry].self, forKey: .basalProfile)
    }
}
