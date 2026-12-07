import Foundation
import Testing
@testable import Kippet

struct ClipAgeTests {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private let english = Locale(identifier: "en_US")

    private func age(_ seconds: TimeInterval) -> ClipAge {
        ClipAge(since: now.addingTimeInterval(-seconds), now: now, locale: english)
    }

    @Test func underAMinuteIsJustNow() {
        #expect(age(0) == .justNow)
        #expect(age(59.9) == .justNow)
        // A clip dated slightly in the future (clock change) is not negative.
        #expect(age(-30) == .justNow)
    }

    @Test func countsWholeUnitsInTheLargestFittingUnit() {
        #expect(age(60) == .ago("1 min"))
        #expect(age(59 * 60 + 59) == .ago("59 min"))
        #expect(age(3600) == .ago("1 hr"))
        #expect(age(2 * 3600 + 59 * 60) == .ago("2 hr"))
        #expect(age(86_400 * 3 + 3600) == .ago("3 days"))
        #expect(age(86_400 * 15) == .ago("2 wks"))
    }

    @Test func valueOnlyChangesAtMinuteBoundaries() {
        // The card refreshes once a minute, so seconds within the same minute must agree.
        #expect(age(5 * 60) == age(5 * 60 + 59))
        #expect(age(5 * 60) != age(6 * 60))
    }

    @Test func usesTheGivenLocale() {
        let chinese = ClipAge(since: now.addingTimeInterval(-300), now: now, locale: Locale(identifier: "zh_Hans"))
        guard case let .ago(text) = chinese else {
            Issue.record("Expected a duration")
            return
        }
        #expect(text.contains("5"))
        #expect(text.contains("分钟"))
    }
}
