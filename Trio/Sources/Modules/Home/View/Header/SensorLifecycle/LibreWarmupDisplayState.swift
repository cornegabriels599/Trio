import Foundation

/// Home's clock-driven representation of a real Libre sensor warmup.
///
/// The manager's published warmup flag advances when a sensor packet arrives.
/// Keeping the authoritative activation date here lets the Home ring advance
/// continuously and leave warmup exactly at the 60-minute boundary.
struct LibreWarmupDisplayState: Equatable {
    let activatedAt: Date
    let endsAt: Date

    init(activatedAt: Date, duration: TimeInterval) {
        self.activatedAt = activatedAt
        endsAt = activatedAt.addingTimeInterval(duration)
    }

    func isActive(at date: Date) -> Bool {
        date >= activatedAt && date < endsAt
    }

    func progress(at date: Date) -> Double {
        let duration = endsAt.timeIntervalSince(activatedAt)
        guard duration > 0 else { return 1 }
        return min(max(date.timeIntervalSince(activatedAt) / duration, 0), 1)
    }
}
