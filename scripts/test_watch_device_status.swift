import Foundation

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() { fatalError(message) }
}
@main enum WatchDeviceStatusChecks {
    static func main() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        check(WatchDeviceStatusFormatter.reservoirText(nil) == "--", "Unknown reservoir must not look empty")
        check(WatchDeviceStatusFormatter.reservoirText(-1) == "--", "Unavailable transport value must not be shown")
        check(WatchDeviceStatusFormatter.reservoirText(.nan) == "--", "Invalid reservoir must not be shown")
        check(WatchDeviceStatusFormatter.reservoirText(0) == "0 U", "A confirmed empty reservoir must remain visible")
        check(WatchDeviceStatusFormatter.reservoirText(85) == "85 U", "Reservoir amount changed")
        check(WatchDeviceStatusFormatter.reservoirText(Decimal(UInt64(0xDEAD_BEEF))) == "50+ U", "Omnipod marker must never be shown as billions of units")
        check(WatchDeviceStatusFormatter.sensorRemainingText(until: nil, now: now) == "--", "Unknown sensor lifetime must not be guessed")
        check(WatchDeviceStatusFormatter.sensorRemainingText(until: now, now: now) == "Expired", "Expired sensor must not show positive remaining time")
        check(WatchDeviceStatusFormatter.sensorRemainingText(until: now.addingTimeInterval(-3600), now: now) == "Expired", "Past expiry must not wrap into remaining days")
        check(WatchDeviceStatusFormatter.sensorRemainingText(until: now.addingTimeInterval(5 * 86400 + 14 * 3600), now: now) == "5d 14h", "Sensor days/hours are wrong")
        check(WatchDeviceStatusFormatter.sensorRemainingText(until: now.addingTimeInterval(86400), now: now) == "1d", "One day boundary is wrong")
        check(WatchDeviceStatusFormatter.sensorRemainingText(until: now.addingTimeInterval(86399), now: now) == "23h", "Must not round up to a full remaining day")
        check(WatchDeviceStatusFormatter.sensorRemainingText(until: now.addingTimeInterval(60), now: now) == "1m", "One minute boundary is wrong")
        check(WatchDeviceStatusFormatter.sensorRemainingText(until: now.addingTimeInterval(30), now: now) == "<1m", "Sub-minute countdown is wrong")
        check(WatchDeviceStatusFormatter.isStale(lastUpdate: nil, now: now), "Never-synced values must be hidden")
        check(!WatchDeviceStatusFormatter.isStale(lastUpdate: now.timeIntervalSince1970 - 300, now: now), "Five minute freshness boundary is wrong")
        check(WatchDeviceStatusFormatter.isStale(lastUpdate: now.timeIntervalSince1970 - 301, now: now), "Old device values must be hidden")
        check(WatchDeviceStatusFormatter.reservoirUnits(from: NSNumber(value: -1)) == nil, "Removed pump must clear cached units")
        check(WatchDeviceStatusFormatter.reservoirUnits(from: NSNumber(value: 0)) == 0, "Empty pump must not be treated as missing")
        check(WatchDeviceStatusFormatter.reservoirUnits(from: NSNumber(value: Double.nan)) == nil, "Transport NaN must be rejected")
        check(WatchDeviceStatusFormatter.reservoirUnits(from: nil) == nil, "Old payload must clear cached units")
        check(WatchDeviceStatusFormatter.sensorExpiration(from: 0.0) == nil, "Removed sensor must clear its old expiry")
        check(WatchDeviceStatusFormatter.sensorExpiration(from: Double.infinity) == nil, "Invalid sensor timestamp must be rejected")
        check(WatchDeviceStatusFormatter.sensorExpiration(from: now.timeIntervalSince1970) == now, "Sensor timestamp round trip failed")
        print("24 device status boundary checks passed")
    }
}
