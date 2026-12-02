import SwiftUI

struct GlucoseTrendView: View {
    let state: WatchState
    let rotationDegrees: Double
    let isWatchStateDated: Bool

    /// Determines the status color based on the time elapsed since the last loop
    /// - Parameter timeString: The time string representing minutes since last loop (format: "X min")
    /// - Returns: A color indicating the status:
    ///   - Green: <= 5 minutes
    ///   - Yellow: 5-10 minutes
    ///   - Red: > 10 minutes or invalid time
    private func statusColor(for timeString: String?) -> Color {
        guard let timeString = timeString,
              timeString != "--",
              let minutes = timeString.split(separator: " ").first.flatMap({ Int($0) })
        else {
            return Color.secondary
        }

        guard !isWatchStateDated else {
            return Color.secondary
        }

        switch minutes {
        case ...5:
            return Color.loopGreen
        case 5 ... 10:
            return Color.loopYellow
        case 11...:
            return Color.loopRed
        default:
            return Color.secondary
        }
    }

    var circleSize: CGFloat {
        switch state.deviceType {
        case .watch40mm:
            return 82
        case .watch41mm,
             .watch42mm:
            return 86
        case .watch44mm:
            return 96
        case .unknown,
             .watch45mm:
            return 103
        case .watch49mm:
            return 105
        }
    }

    var lineWidth: CGFloat {
        switch state.deviceType {
        case .watch40mm,
             .watch41mm,
             .watch42mm,
             .watch44mm:
            return 1
        case .unknown,
             .watch45mm:
            return 1.5
        case .watch49mm:
            return 1.5
        }
    }

    var shadowRadius: CGFloat {
        switch state.deviceType {
        case .watch40mm,
             .watch41mm,
             .watch42mm:
            return 8
        case .watch44mm:
            return 9
        case .unknown,
             .watch45mm:
            return 12
        case .watch49mm:
            return 12
        }
    }

    var currentGlucoseFontSize: Font {
        switch state.deviceType {
        case .watch40mm,
             .watch41mm,
             .watch42mm,
             .watch44mm:
            return .title2
        case .unknown,
             .watch45mm:
            return .title
        case .watch49mm:
            return .title
        }
    }

    var minutesAgoFontSize: CGFloat {
        switch state.deviceType {
        case .watch40mm,
             .watch41mm:
            return 9
        case .unknown,
             .watch42mm,
             .watch44mm:
            return 10
        case .watch45mm:
            return 11
        case .watch49mm:
            return 10
        }
    }

    var body: some View {
        VStack(spacing: 2) {
            ZStack {
                Circle()
                    .stroke(statusColor(for: state.lastLoopTime), lineWidth: lineWidth)
                    .frame(width: circleSize, height: circleSize)
                    .background(Circle().fill(Color.bgDarkBlue))
                    .shadow(color: statusColor(for: state.lastLoopTime), radius: shadowRadius)

                TrendShape(
                    isWatchStateDated: isWatchStateDated,
                    rotationDegrees: rotationDegrees,
                    deviceType: state.deviceType
                )
                .animation(.spring(response: 0.5, dampingFraction: 0.6), value: rotationDegrees)
                .shadow(color: Color.black.opacity(0.5), radius: 5)

                VStack(alignment: .center) {
                    Text(isWatchStateDated ? "--" : state.currentGlucose)
                        .fontWeight(.semibold)
                        .font(currentGlucoseFontSize)
                        .foregroundStyle(isWatchStateDated ? Color.secondary : state.currentGlucoseColorString.toColor())

                    if let delta = state.delta {
                        Text(isWatchStateDated ? "--" : delta)
                            .fontWeight(.semibold)
                            .font(.system(.caption))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer(minLength: 2)

            Text(
                isWatchStateDated ?
                    String(localized: "STALE DATA", comment: "Information displayed when watch app data outdated or stale.") :
                    state
                    .lastLoopTime ?? "--"
            )
            .font(.system(size: minutesAgoFontSize))
            .fontWidth(isWatchStateDated ? .expanded : .standard)

            TimelineView(.periodic(from: .now, by: 60)) { context in
                let stale = isWatchStateDated || WatchDeviceStatusFormatter.isStale(
                    lastUpdate: state.lastWatchStateUpdate,
                    now: context.date
                )
                HStack(spacing: 10) {
                    Label(stale ? "--" : WatchDeviceStatusFormatter.reservoirText(state.reservoir), systemImage: "cross.vial.fill")
                        .foregroundStyle(stale ? Color.secondary : reservoirColor)
                        .accessibilityLabel(Text("Pump insulin remaining"))
                        .accessibilityValue(Text(stale ? "--" : WatchDeviceStatusFormatter.reservoirText(state.reservoir)))
                    Label(
                        stale ? "--" : WatchDeviceStatusFormatter.sensorRemainingText(until: state.sensorExpiresAt, now: context.date),
                        systemImage: "sensor.tag.radiowaves.forward.fill"
                    )
                    .foregroundStyle(stale ? Color.secondary : sensorColor(at: context.date))
                    .accessibilityLabel(Text("Sensor time remaining"))
                    .accessibilityValue(Text(stale ? "--" : WatchDeviceStatusFormatter.sensorRemainingText(
                        until: state.sensorExpiresAt,
                        now: context.date
                    )))
                }
                .font(.system(size: minutesAgoFontSize))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            }

            Spacer(minLength: 2)

        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var reservoirColor: Color {
        guard let units = state.reservoir, !units.isNaN, units >= 0 else { return .secondary }
        if units <= 10 { return .loopRed }
        if units <= 30 { return .orange }
        return .insulin
    }

    private func sensorColor(at date: Date) -> Color {
        guard let expiresAt = state.sensorExpiresAt else { return .secondary }
        let remaining = expiresAt.timeIntervalSince(date)
        if remaining <= 0 { return .loopRed }
        if remaining <= 24 * 60 * 60 { return .orange }
        return .secondary
    }
}
