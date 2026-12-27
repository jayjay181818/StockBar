import XCTest
@testable import Stockbar

@MainActor
final class MenuBarScheduleTests: XCTestCase {
    private func date(_ utc: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: utc), utc)
    }

    private func assertEvaluation(_ schedule: MenuBarSchedule, market: MenuBarScheduleMarket,
                                  at utc: String, visible: Bool, next: String?,
                                  file: StaticString = #filePath, line: UInt = #line) throws {
        let result = MenuBarSchedulePolicy.evaluate(schedule, market: market, at: try date(utc))
        XCTAssertEqual(result.isVisible, visible, "visibility at \(utc)", file: file, line: line)
        XCTAssertEqual(result.nextChange, try next.map(date), "next change after \(utc)", file: file, line: line)
    }

    func testLondonMarketHoursFollowTheCloseAndTheCalendar() throws {
        let hourAfter = MenuBarSchedule.marketHours(MenuBarMarketHours(session: .regular, minutesAfterClose: 60))
        // Friday 4 December 2026: 08:00–16:30 London (GMT), shown until 17:30.
        try assertEvaluation(hourAfter, market: .london, at: "2026-12-04T17:29:00Z",
                             visible: true, next: "2026-12-04T17:30:00Z")
        try assertEvaluation(hourAfter, market: .london, at: "2026-12-04T17:30:00Z",
                             visible: false, next: "2026-12-07T08:00:00Z")
        // Christmas Eve is a half day (12:30); Christmas and the Boxing Day substitute are shut.
        try assertEvaluation(hourAfter, market: .london, at: "2026-12-24T13:00:00Z",
                             visible: true, next: "2026-12-24T13:30:00Z")
        try assertEvaluation(hourAfter, market: .london, at: "2026-12-24T13:30:00Z",
                             visible: false, next: "2026-12-29T08:00:00Z")
        // London has no pre-market or after-hours of its own: that falls back to regular.
        let extended = MenuBarSchedule.marketHours(MenuBarMarketHours(session: .extended, minutesAfterClose: 0))
        try assertEvaluation(extended, market: .london, at: "2026-12-04T16:30:00Z",
                             visible: false, next: "2026-12-07T08:00:00Z")
        // Around the clock, a London share follows New York: until Friday 20:00 New York.
        let aroundTheClock = MenuBarSchedule.marketHours(
            MenuBarMarketHours(session: .aroundTheClock, minutesAfterClose: 0))
        try assertEvaluation(aroundTheClock, market: .london, at: "2026-12-04T16:30:00Z",
                             visible: true, next: "2026-12-05T01:00:00Z")
        try assertEvaluation(aroundTheClock, market: .london, at: "2026-12-05T01:00:00Z",
                             visible: false, next: "2026-12-07T01:00:00Z")
    }

    func testUSAroundTheClockEndsAtTwentyHundredNewYorkOnFriday() throws {
        let schedule = MenuBarSchedule.marketHours(MenuBarMarketHours(session: .aroundTheClock, minutesAfterClose: 0))
        // Friday 20:00 New York is 01:00 Saturday in London in winter.
        try assertEvaluation(schedule, market: .us, at: "2026-12-05T00:59:00Z",
                             visible: true, next: "2026-12-05T01:00:00Z")
        try assertEvaluation(schedule, market: .us, at: "2026-12-05T01:00:00Z",
                             visible: false, next: "2026-12-07T01:00:00Z")
        // Mid-week the nights join up: one window from Sunday evening to Friday.
        try assertEvaluation(schedule, market: .us, at: "2026-12-08T03:00:00Z",
                             visible: true, next: "2026-12-12T01:00:00Z")
        // While New York is on summer time and London is not, the end is 00:00 London.
        try assertEvaluation(schedule, market: .us, at: "2027-03-19T23:59:00Z",
                             visible: true, next: "2027-03-20T00:00:00Z")
        // Thanksgiving is shut; the half day after it starts on Thursday evening and ends at 17:00.
        try assertEvaluation(schedule, market: .us, at: "2026-11-26T12:00:00Z",
                             visible: false, next: "2026-11-27T01:00:00Z")
        try assertEvaluation(schedule, market: .us, at: "2026-11-27T21:00:00Z",
                             visible: true, next: "2026-11-27T22:00:00Z")
    }

    func testUSRegularAndExtendedSessionsWithMargins() throws {
        let regular = MenuBarSchedule.marketHours(
            MenuBarMarketHours(session: .regular, minutesBeforeOpen: 30, minutesAfterClose: 0))
        try assertEvaluation(regular, market: .us, at: "2026-12-07T13:59:00Z",
                             visible: false, next: "2026-12-07T14:00:00Z")
        try assertEvaluation(regular, market: .us, at: "2026-12-07T14:00:00Z",
                             visible: true, next: "2026-12-07T21:00:00Z")
        let extended = MenuBarSchedule.marketHours(MenuBarMarketHours(session: .extended, minutesAfterClose: 0))
        try assertEvaluation(extended, market: .us, at: "2026-12-07T10:00:00Z",
                             visible: true, next: "2026-12-08T01:00:00Z")
        try assertEvaluation(extended, market: .us, at: "2026-12-08T02:00:00Z",
                             visible: false, next: "2026-12-08T09:00:00Z")
    }

    // Good test: guards the fix for a crash from a huge margin in an imported file (2026-12-04).
    func testImportedMarginsAreCappedAtADay() throws {
        let huge = MenuBarMarketHours(session: .regular, minutesBeforeOpen: .max, minutesAfterClose: .min)
        XCTAssertEqual(huge.beforeOpen, MenuBarMarketHours.maximumMargin)
        XCTAssertEqual(huge.afterClose, 0)
        // Neither the policy nor the summary traps on them.
        _ = MenuBarSchedulePolicy.evaluate(.marketHours(huge), market: .london, at: try date("2026-12-04T12:00:00Z"))
        XCTAssertFalse(MenuBarScheduleText.summary(.marketHours(huge), market: .us).isEmpty)
    }

    func testMarketHoursShowWhenNoCalendarCanAnswer() throws {
        let schedule = MenuBarSchedule.marketHours(MenuBarMarketHours())
        XCTAssertEqual(MenuBarSchedulePolicy.evaluate(schedule, market: .other, at: try date("2026-12-05T12:00:00Z")),
                       .alwaysVisible)
        XCTAssertEqual(MenuBarSchedulePolicy.evaluate(schedule, market: .london, at: try date("2029-06-02T12:00:00Z")),
                       .alwaysVisible)
        XCTAssertEqual(MenuBarSchedulePolicy.evaluate(.always, market: .us, at: Date()), .alwaysVisible)
    }

    func testCustomHoursRunPastMidnightOnChosenDays() throws {
        let schedule = MenuBarSchedule.custom(MenuBarCustomHours(
            weekdays: [2, 3, 4, 5, 6], startMinute: 7 * 60 + 30, endMinute: 60, timeZoneIdentifier: "Europe/London"))
        // Friday's window runs to 01:00 Saturday; nothing then until Monday 07:30.
        try assertEvaluation(schedule, market: .other, at: "2026-12-05T00:30:00Z",
                             visible: true, next: "2026-12-05T01:00:00Z")
        try assertEvaluation(schedule, market: .other, at: "2026-12-05T02:00:00Z",
                             visible: false, next: "2026-12-07T07:30:00Z")
        try assertEvaluation(schedule, market: .other, at: "2026-12-08T03:00:00Z",
                             visible: false, next: "2026-12-08T07:30:00Z")
        // In British Summer Time the same clock times move an hour in UTC.
        try assertEvaluation(schedule, market: .other, at: "2027-06-08T06:00:00Z",
                             visible: false, next: "2027-06-08T06:30:00Z")

        let never = MenuBarSchedule.custom(MenuBarCustomHours(weekdays: [], timeZoneIdentifier: "Europe/London"))
        try assertEvaluation(never, market: .other, at: "2026-12-08T12:00:00Z", visible: false, next: nil)
    }

    func testOverridesWinOverTheMarketAndSymbolsFindTheirMarket() {
        XCTAssertEqual(MenuBarScheduleMarket.market(for: "barc.l"), .london)
        XCTAssertEqual(MenuBarScheduleMarket.market(for: "AAPL"), .us)
        XCTAssertEqual(MenuBarScheduleMarket.market(for: "BRK-B"), .us)
        XCTAssertEqual(MenuBarScheduleMarket.market(for: "7203.T"), .other)
        XCTAssertEqual(MenuBarScheduleMarket.market(for: "^GSPC"), .other)
        // A known exchange time zone has to agree; otherwise the item is not scheduled by market.
        XCTAssertEqual(MenuBarScheduleMarket.market(for: "AAPL", exchangeTimeZone: "America/New_York"), .us)
        XCTAssertEqual(MenuBarScheduleMarket.market(for: "SAP", exchangeTimeZone: "Europe/Berlin"), .other)
        XCTAssertEqual(MenuBarScheduleMarket.market(for: "BARC.L", exchangeTimeZone: "Europe/London"), .london)
        XCTAssertEqual(MenuBarScheduleMarket.market(for: "BARC.L", exchangeTimeZone: "America/New_York"), .other)

        var settings = MenuBarScheduleSettings()
        let hours = MenuBarSchedule.marketHours(MenuBarMarketHours())
        settings.setMarketSchedule(hours, for: .london)
        XCTAssertEqual(settings.schedule(for: "BARC.L"), hours)
        XCTAssertEqual(settings.schedule(for: "AAPL"), .always)

        settings.setOverride(.always, for: " barc.l ")
        XCTAssertEqual(settings.schedule(for: "BARC.L"), .always)
        XCTAssertEqual(settings.schedule(for: "VOD.L"), hours)
        settings.setOverride(nil, for: "BARC.L")
        XCTAssertEqual(settings.schedule(for: "BARC.L"), hours)
    }

    func testSettingsRoundTripThroughDefaultsAndUnreadableDataFallsBack() throws {
        let suiteName = TestDefaultsSuite.makeName("MenuBarSchedule-")
        defer { TestDefaultsSuite.remove(suiteName) }
        let defaults = try XCTUnwrap(InMemoryTestDefaults(suiteName: suiteName))

        XCTAssertEqual(MenuBarScheduleSettings.load(defaults: defaults), MenuBarScheduleSettings())

        var settings = MenuBarScheduleSettings()
        settings.us = .marketHours(MenuBarMarketHours(session: .aroundTheClock, minutesBeforeOpen: 15))
        settings.setOverride(.custom(MenuBarCustomHours(weekdays: [2], timeZoneIdentifier: "Europe/London")),
                             for: "MU")
        settings.save(defaults: defaults)
        XCTAssertEqual(MenuBarScheduleSettings.load(defaults: defaults), settings)

        defaults.set(Data("not json".utf8), forKey: MenuBarScheduleSettings.userDefaultsKey)
        XCTAssertEqual(MenuBarScheduleSettings.load(defaults: defaults), MenuBarScheduleSettings())
    }

    func testControllerShowsOnlyScheduledItemsAndWakesAtTheEarliestChange() throws {
        func trade(_ symbol: String) -> RealTimeTrade {
            RealTimeTrade(trade: Trade(name: symbol, position: Position(unitSize: "1", positionAvgCost: "10")),
                          realTimeInfo: TradingInfo())
        }
        var settings = MenuBarScheduleSettings()
        settings.london = .marketHours(MenuBarMarketHours(session: .regular, minutesAfterClose: 60))
        settings.us = .marketHours(MenuBarMarketHours(session: .aroundTheClock, minutesAfterClose: 0))

        // Friday 18:00 London: London has gone, the US is on until 01:00.
        let result = StockMenuBarController.scheduledTrades(
            [trade("BARC.L"), trade("AAPL"), trade("7203.T")], schedules: settings, at: try date("2026-12-04T18:00:00Z"))

        XCTAssertEqual(result.visible.map(\.trade.name), ["AAPL", "7203.T"])
        XCTAssertEqual(result.nextChange, try date("2026-12-05T01:00:00Z"))
    }
}
