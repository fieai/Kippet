import Foundation

/// How long ago a clip was copied, at minute granularity.
///
/// SwiftUI's `Text(date, style: .relative)` refreshes itself many times a second and keeps the
/// whole shelf re-laying out even while the panel is hidden. Cards show this coarse value instead
/// and only refresh it once a minute while the shelf is open.
enum ClipAge: Equatable, Sendable {
    case justNow
    /// A short localized duration such as 「5分钟」 or "5 min"; the view appends 「前」.
    case ago(String)

    init(since date: Date, now: Date, locale: Locale = .current) {
        let elapsed = now.timeIntervalSince(date)
        guard elapsed >= 60 else {
            self = .justNow
            return
        }
        let minute = 60.0, hour = 3600.0, day = 86_400.0, week = 604_800.0
        let units: Set<Duration.UnitsFormatStyle.Unit>
        let step: Double
        switch elapsed {
        case ..<hour: (units, step) = ([.minutes], minute)
        case ..<day: (units, step) = ([.hours], hour)
        case ..<week: (units, step) = ([.days], day)
        default: (units, step) = ([.weeks], week)
        }
        // Count whole units so a card never claims to be older than it is.
        let whole = (elapsed / step).rounded(.down) * step
        let style = Duration.UnitsFormatStyle(allowedUnits: units, width: .abbreviated, maximumUnitCount: 1)
            .locale(locale)
        self = .ago(Duration.seconds(whole).formatted(style))
    }
}
