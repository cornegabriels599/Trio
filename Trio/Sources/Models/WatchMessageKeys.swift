import Foundation

enum WatchMessageKeys {
    // Request/Response Keys
    static let date = "date"
    static let units = "units"
    static let requestWatchUpdate = "requestWatchUpdate"
    static let watchState = "watchState"
    static let acknowledged = "acknowledged"
    static let ackCode = "ackCode"
    static let message = "message"

    // Treatment Keys
    static let bolus = "bolus"
    static let carbs = "carbs"
    static let cancelBolus = "cancelBolus"
    static let bolusCanceled = "bolusCanceled"
    static let bolusProgress = "bolusProgress"
    static let activeBolusAmount = "activeBolusAmount"
    static let deliveredAmount = "deliveredAmount"
    static let bolusProgressTimestamp = "bolusProgressTimestamp"
    /// Bolus safety checks (`BolusSafetyCheck` raw values) the user confirmed on the Watch to bolus through
    static let overriddenBolusChecks = "overriddenBolusChecks"
    /// When the phone asked the Watch to confirm a bolus past a safety check, on the phone's clock, sent back unchanged
    static let bolusOverrideIssuedAt = "bolusOverrideIssuedAt"

    // Recommendation Keys
    static let requestBolusRecommendation = "requestBolusRecommendation"
    static let recommendedBolus = "recommendedBolus"

    // Override Keys
    static let cancelOverride = "cancelOverride"
    static let activateOverride = "activateOverride"

    // Temp Target Keys
    static let cancelTempTarget = "cancelTempTarget"
    static let activateTempTarget = "activateTempTarget"

    // Watch State Data Keys
    static let currentGlucose = "currentGlucose"
    static let currentGlucoseColorString = "currentGlucoseColorString"
    static let trend = "trend"
    static let delta = "delta"
    static let iob = "iob"
    static let cob = "cob"
    static let lastLoopTime = "lastLoopTime"
    static let lastLoopDate = "lastLoopDate"
    static let reservoir = "reservoir"
    static let sensorExpiresAt = "sensorExpiresAt"
    static let glucoseValues = "glucoseValues"
    static let minYAxisValue = "minYAxisValue"
    static let maxYAxisValue = "maxYAxisValue"
    static let overridePresets = "overridePresets"
    static let tempTargetPresets = "tempTargetPresets"

    // Limits and Settings Keys
    static let maxBolus = "maxBolus"
    static let maxCarbs = "maxCarbs"
    static let maxFat = "maxFat"
    static let maxProtein = "maxProtein"
    static let bolusIncrement = "bolusIncrement"
    static let confirmBolusFaster = "confirmBolusFaster"
    static let watchUsageMode = "watchUsageMode"

    static let lowGlucoseLimit = "lowGlucoseLimit"
    static let highGlucoseLimit = "highGlucoseLimit"

    static let complicationCornerValue = "complicationCornerValue"
    static let complicationSecondaryValue = "complicationSecondaryValue"
    static let complicationStaleMinutes = "complicationStaleMinutes"
    static let complicationColorMode = "complicationColorMode"
    static let complicationRingStops = "complicationRingStops"

    // Notification Actions
    static let snoozeDuration = "snoozeDuration"
    static let snoozeUntilDate = "snoozeUntilDate"

    // Forecast
    static let showForecastWatch = "showForecastWatch"
    /// Whether the watch's own urgent low alarm should use Critical Alerts.
    static let useCriticalAlertsWatch = "useCriticalAlertsWatch"
    /// Latest CGM export for the watch's own sensor link; can be absent while the phone is starting.
    static let watchSensorConfiguration = "watchSensorConfiguration"
    /// The CGM's Read on Apple Watch; independent of whether the phone's CGM manager is loaded yet.
    static let watchReadsSensor = "watchReadsSensor"
    static let watchNightscout = "watchNightscout"
    /// Watch to phone, as application context: the watch's battery for the device status.
    static let watchBattery = "watchBattery"
    /// Phone to watch: Settings › Apple Watch › Watch Battery to Nightscout.
    static let watchBatteryToNightscout = "watchBatteryToNightscout"
    /// mg/dL bounds, target and color scheme the watch colors its own readings by.
    static let glucoseRangeLow = "glucoseRangeLow"
    static let glucoseRangeHigh = "glucoseRangeHigh"
    static let glucoseRangeTarget = "glucoseRangeTarget"
    static let glucoseColorScheme = "glucoseColorScheme"
    /// mg/dL of the phone's glucose alarms that are on, the most cautious of each; 0: none.
    static let glucoseAlarmUrgentLow = "glucoseAlarmUrgentLow"
    static let glucoseAlarmLow = "glucoseAlarmLow"
    static let glucoseAlarmHigh = "glucoseAlarmHigh"
    static let isForecastCone = "isForecastCone"
    static let forecastData = "forecastData"
    static let forecastStartDate = "forecastStartDate"
    static let forecastConeMin = "forecastConeMin"
    static let forecastConeMax = "forecastConeMax"
    static let forecastLines = "forecastLines"
}

/// Shared formatting for the device-status row. Does not calculate doses or
/// infer sensor lifetimes; all values originate from the iPhone's device data.
enum WatchDeviceStatusFormatter {
    // Watch arm64_32 uses 32-bit Int literals; construct this marker via UInt64.
    static let reservoirAboveMaximum = Decimal(UInt64(0xDEAD_BEEF))

    static func reservoirUnits(from rawValue: Any?) -> Decimal? {
        guard let units = rawValue as? NSNumber,
              units.doubleValue.isFinite, units.doubleValue >= 0 else { return nil }
        return units.decimalValue
    }

    static func sensorExpiration(from rawValue: Any?) -> Date? {
        guard let timestamp = rawValue as? TimeInterval,
              timestamp.isFinite, timestamp > 0 else { return nil }
        return Date(timeIntervalSince1970: timestamp)
    }

    static func reservoirText(_ units: Decimal?) -> String {
        guard let units, !units.isNaN, units >= 0 else { return "--" }
        let unit = String(localized: "U", comment: "Insulin unit")
        if units == reservoirAboveMaximum { return "50+ " + unit }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        guard let amount = formatter.string(from: NSDecimalNumber(decimal: units)) else { return "--" }
        return amount + " " + unit
    }

    static func sensorRemainingText(until expiresAt: Date?, now: Date) -> String {
        guard let expiresAt else { return "--" }
        let remaining = expiresAt.timeIntervalSince(now)
        guard remaining.isFinite else { return "--" }
        guard remaining > 0 else { return String(localized: "Expired", comment: "Sensor has expired") }
        let totalMinutes = Int(min(remaining / 60, Double(Int.max / 2)))
        let days = totalMinutes / (60 * 24)
        let hours = (totalMinutes / 60) % 24
        let minutes = totalMinutes % 60
        let d = String(localized: "d", comment: "Abbreviation for Days")
        let h = String(localized: "h", comment: "Abbreviation for Hours")
        let m = String(localized: "m", comment: "Abbreviation for Minutes")
        if days > 0, hours > 0 { return "\(days)\(d) \(hours)\(h)" }
        if days > 0 { return "\(days)\(d)" }
        if hours > 0 { return "\(hours)\(h)" }
        if minutes > 0 { return "\(minutes)\(m)" }
        return "<1" + m
    }

    static func isStale(lastUpdate: TimeInterval?, now: Date) -> Bool {
        guard let lastUpdate, lastUpdate.isFinite else { return true }
        return now.timeIntervalSince1970 - lastUpdate > 5 * 60
    }
}
