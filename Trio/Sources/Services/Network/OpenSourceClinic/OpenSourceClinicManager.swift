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
        UserDefaults.standard.bool(forKey: OpenSourceClinicConfig.Keys.isEnabled) && !token.isEmpty && baseURL != nil
    }

    private var baseURL: URL? {
        // Never redirect an existing credential to a new default when its saved URL is missing or invalid.
        guard let value = UserDefaults.standard.string(forKey: OpenSourceClinicConfig.Keys.url),
              let url = URL(string: value), url.host != nil else { return nil }
        return url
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
        guard let baseURL else { throw OpenSourceClinicAPI.APIError.invalidURL }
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
                warning(.storage, "Diabeside failed to start Core Data observers", error: error)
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
                guard let server = self.baseURL else { return }
                let credential = self.token
                let payload = try await self.buildSyncPayload()
                guard self.isEnabled, self.baseURL == server, self.token == credential else { return }
                try await self.api.sync(baseURL: server, token: credential, payload: payload)
                let settings = self.settingsManager.settings
                Task(priority: .utility) { [weak self] in
                    await ClinicArchive.shared.upload(server: server, token: credential, settings: settings) {
                        guard let self else { return false }
                        return self.isEnabled && self.baseURL == server && self.token == credential
                    }
                }
                self.lastSyncDate = Date()
                debug(.remote, "Diabeside sync succeeded")
            } catch {
                warning(.remote, "Diabeside sync failed", error: error)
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


// Read-only export. The archive has its own cursor and never gates a normal sync.
actor ClinicArchive {
    enum SchemaError: Error, Equatable {
        case storeUnavailable
        case missingEntity(String)
    }

    static let shared = ClinicArchive()
    private var running = false
    static let columns: [String: [String]] = [
        "BolusStored": ["amount", "isExternal", "isSMB", "programmedAmount", "pumpEvent"],
        "CarbEntryStored": ["carbs", "date", "fat", "isFPU", "isUploadedToHealth", "isUploadedToNS", "isUploadedToTidepool", "protein"],
        "ContactImageEntryStored": ["bobbleShowDelta", "bobbleShowMinutesAgo", "bottom", "colorMode", "backgroundMode", "fontSize", "fontSizeSecondary", "fontWeight", "fontWidth", "hasHighContrast", "layout", "primary", "ring", "ringGap", "ringWidth", "top"],
        "DeletedGlucoseStored": ["date", "glucose", "isManualGlucoseEntry"],
        "Forecast": ["date", "type", "orefDetermination"],
        "GlucoseStored": ["date", "direction", "glucose", "isManual", "isUploadedToHealth", "isUploadedToNS", "isUploadedToTidepool", "smoothedGlucose"],
        "LoopStatRecord": ["duration", "end", "interval", "loopStatus", "start"],
        "MealPresetStored": ["carbs", "fat", "protein"],
        "OpenAPS_Battery": ["date", "display", "percent", "status", "voltage"],
        "OrefDetermination": ["bolus", "carbRatio", "carbsRequired", "cob", "currentTarget", "deliverAt", "duration", "enacted", "eventualBG", "expectedDelta", "glucose", "insulinReq", "insulinSensitivity", "iob", "isUploadedToNS", "manualBolusErrorString", "minDelta", "rate", "reason", "received", "reservoir", "scheduledBasal", "sensitivityRatio", "smbToDeliver", "temp", "tempBasal", "threshold", "timestamp", "timestampEnacted"],
        "OverrideRunStored": ["endDate", "isUploadedToNS", "startDate", "target", "override"],
        "OverrideStored": ["advancedSettings", "cr", "date", "duration", "enabled", "end", "indefinite", "isf", "isfAndCr", "isPreset", "isUploadedToNS", "orderPosition", "percentage", "smbIsOff", "smbIsScheduledOff", "smbMinutes", "start", "target", "uamMinutes", "overrideRun"],
        "PumpEventStored": ["actionDuration", "insulinType", "isMutable", "isUploadedToHealth", "isUploadedToNS", "isUploadedToTidepool", "peakTime", "timestamp", "type", "bolus", "tempBasal"],
        "TDDStored": ["bolus", "date", "scheduledBasal", "tempBasal", "total", "weightedAverage"],
        "TempBasalStored": ["deliveredUnits", "duration", "endDate", "isScheduledBasal", "rate", "startDate", "tempType", "pumpEvent"],
        "TempTargetRunStored": ["endDate", "isUploadedToNS", "startDate", "target", "tempTarget"],
        "TempTargetStored": ["date", "duration", "enabled", "halfBasalTarget", "isPreset", "isUploadedToNS", "orderPosition", "target", "tempTargetRun"],
    ]

    func upload(server: URL, token: String, settings: TrioSettings, current: () -> Bool) async {
        let defaults = UserDefaults.standard
        let scope = OpenSourceClinicConfig.archiveScope(server, token)
        func allowed() -> Bool {
            !scope.isEmpty && defaults.string(forKey: OpenSourceClinicConfig.archiveKey) == scope && current()
        }
        guard !running, allowed() else { return }
        running = true
        defer { running = false }
        let cursor = "ClinicArchive.cursor." + scope
        let start = Date()
        let previous = defaults.object(forKey: cursor) as? Date
        let context = CoreDataStack.shared.newTaskContext()
        let client = OpenSourceClinicAPI()
        defaults.set("Uploading history…", forKey: OpenSourceClinicConfig.archiveStatus)
        do {
            let allowedSettings: Set<String> = [
                "units",
                "dosingMode",
                "isUploadEnabled",
                "isDownloadEnabled",
                "useLocalGlucoseSource",
                "debugOptions",
                "cgm",
                "uploadGlucose",
                "uploadCGMSensorStates",
                "useCalendar",
                "displayCalendarIOBandCOB",
                "displayCalendarEmojis",
                "glucoseBadge",
                "carbsRequiredThreshold",
                "showCarbsRequiredBadge",
                "useFPUconversion",
                "individualAdjustmentFactor",
                "minuteInterval",
                "delay",
                "useAppleHealth",
                "smoothGlucose",
                "eA1cDisplayUnit",
                "high",
                "low",
                "glucoseColorScheme",
                "xGridLines",
                "yGridLines",
                "hideInsulinBadge",
                "allowDilution",
                "insulinConcentration",
                "showCobIobChart",
                "rulerMarks",
                "bolusDisplayThreshold",
                "forecastDisplayType",
                "maxCarbs",
                "maxFat",
                "maxProtein",
                "confirmBolusFaster",
                "showForecastWatch",
                "overrideFactor",
                "fattyMeals",
                "fattyMealFactor",
                "sweetMeals",
                "sweetMealFactor",
                "displayPresets",
                "confirmBolus",
                "enableQuickPickTreatments",
                "useLiveActivity",
                "lockScreenView",
                "smartStackView",
                "displayGlucoseForecasts",
                "bolusShortcut",
                "timeInRangeType",
                "homeStatsPanelFace",
                "requireAdjustmentsConfirmation",
                "garminWatchface",
                "garminDatafield",
                "primaryAttributeChoice",
                "secondaryAttributeChoice",
                "isWatchfaceDataEnabled",
            ]
            let encoded = try JSONEncoder().encode(settings)
            guard let raw = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] else {
                throw URLError(.cannotParseResponse)
            }
            var snapshot = raw.filter { allowedSettings.contains($0.key) && ($0.value is NSNumber || $0.value is String) }
            // This enum uses a Decimal raw value, unlike the other settings enums.
            if let threshold = snapshot["bolusDisplayThreshold"] as? NSNumber {
                snapshot["bolusDisplayThreshold"] = threshold.stringValue
            }
            let config: [String: Any] = ["kind": "TrioSettings", "id": OpenSourceClinicConfig.digest("TrioSettings"), "fields": snapshot]
            let configData = try JSONSerialization.data(withJSONObject: [config])
            guard allowed() else { return }
            try await client.archive(baseURL: server, token: token, data: configData)
            // Recover from history pruning after an extended offline period.
            let recent = previous.flatMap { start.timeIntervalSince($0) >= 0 && start.timeIntervalSince($0) < 3600 ? $0 : nil }
            let groups = recent == nil ? Self.columns.keys.sorted() : ["changes"]
            for kind in groups {
                guard allowed() else { return }
                let ids = try await context.perform {
                    try Self.objectIDs(context, kind: kind, since: recent)
                }
                for index in stride(from: 0, to: ids.count, by: 150) {
                    guard allowed() else { return }
                    let batch = Array(ids[index ..< min(index + 150, ids.count)])
                    let data = try await context.perform {
                        defer { context.reset() }
                        let rows = try batch.compactMap { try Self.record($0, context: context) }
                        return rows.isEmpty ? nil as Data? : try JSONSerialization.data(withJSONObject: rows)
                    }
                    guard allowed() else { return }
                    if let data { try await client.archive(baseURL: server, token: token, data: data) }
                }
            }
            guard allowed() else { return }
            defaults.set(start, forKey: cursor)
            defaults.set("Archived " + Date().formatted(), forKey: OpenSourceClinicConfig.archiveStatus)
        } catch {
            if allowed() {
                defaults.set("Archive incomplete. Retrying at next sync.", forKey: OpenSourceClinicConfig.archiveStatus)
            }
        }
    }

    static func objectIDs(_ context: NSManagedObjectContext, kind: String, since: Date?) throws -> [NSManagedObjectID] {
        guard let since else {
            // A name not present in the active model can raise an Objective-C exception,
            // rather than a Swift Error, when Core Data resolves the fetch request.
            // Resolve it before fetching so archive failures stay recoverable.
            guard let coordinator = context.persistentStoreCoordinator,
                  !coordinator.persistentStores.isEmpty
            else { throw SchemaError.storeUnavailable }
            guard let entity = coordinator.managedObjectModel.entitiesByName[kind] else {
                throw SchemaError.missingEntity(kind)
            }
            let request = NSFetchRequest<NSManagedObjectID>()
            request.entity = entity
            request.resultType = .managedObjectIDResultType
            return try context.fetch(request)
        }
        let request = NSPersistentHistoryChangeRequest.fetchHistory(after: since.addingTimeInterval(-60))
        let result = try context.execute(request) as? NSPersistentHistoryResult
        guard let transactions = result?.result as? [NSPersistentHistoryTransaction] else {
            throw URLError(.cannotParseResponse)
        }
        var ids = Set<NSManagedObjectID>()
        for change in transactions.flatMap({ $0.changes ?? [] }) {
            let id = change.changedObjectID
            if columns[id.entity.name ?? ""] != nil {
                ids.insert(id)
            } else if id.entity.name == "ForecastValue", change.changeType != .delete,
                      let value = try? context.existingObject(with: id),
                      let parent = value.value(forKey: "forecast") as? NSManagedObject {
                ids.insert(parent.objectID)
            }
        }
        return Array(ids)
    }

    private static func identifier(_ id: NSManagedObjectID) -> String {
        OpenSourceClinicConfig.digest(id.uriRepresentation().absoluteString)
    }

    private static func record(_ id: NSManagedObjectID, context: NSManagedObjectContext) throws -> [String: Any]? {
        guard let kind = id.entity.name, let keys = columns[kind] else { return nil }
        let row: NSManagedObject
        do { row = try context.existingObject(with: id) }
        catch let error as NSError where error.code == NSManagedObjectReferentialIntegrityError { return nil }
        var fields = [String: Any]()
        for key in keys {
            switch row.value(forKey: key) {
            case let date as Date: fields[key] = date.timeIntervalSince1970 * 1000
            case let number as NSNumber: if number.doubleValue.isFinite { fields[key] = number }
            case let text as String:
                if text.range(of: "osc_device_|bearer |password=|api[_-]?key=|token=", options: [.regularExpression, .caseInsensitive]) == nil {
                    fields[key] = String(text.prefix(8000))
                }
            case let related as NSManagedObject: fields[key] = identifier(related.objectID)
            default: break
            }
        }
        if kind == "Forecast", let values = row.value(forKey: "forecastValues") as? NSSet {
            fields["values"] = values.compactMap { item -> [Int]? in
                guard let point = item as? NSManagedObject,
                      let index = point.value(forKey: "index") as? NSNumber,
                      let value = point.value(forKey: "value") as? NSNumber else { return nil }
                return [index.intValue, value.intValue]
            }.sorted { $0[0] < $1[0] }
        }
        return ["kind": kind, "id": identifier(id), "fields": fields]
    }
}
