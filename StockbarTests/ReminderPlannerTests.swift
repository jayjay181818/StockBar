import XCTest
@testable import Stockbar

@MainActor
final class ReminderPlannerTests: XCTestCase {
    private let locale = Locale(identifier: "en_GB")
    private let allOn = StockbarReminderSettings(exDividend: true, payment: true, earnings: true)

    private func day(_ text: String, file: StaticString = #filePath, line: UInt = #line) throws -> FolyncLedgerDay {
        try XCTUnwrap(FolyncLedgerDay(string: text), text, file: file, line: line)
    }

    /// A made-up Calendar row.
    private func row(_ id: String, _ kind: CalendarEventKind, _ day: FolyncLedgerDay, symbol: String = "ZZA",
                     payDay: FolyncLedgerDay? = nil, endDay: FolyncLedgerDay? = nil, amount: Double? = nil,
                     currency: String = "", pill: CalendarPill? = nil) -> CalendarRow {
        CalendarRow(id: id, kind: kind, day: day, symbol: symbol, payDay: payDay, endDay: endDay, amount: amount,
                    currency: currency, amountIsEstimate: false, amountIsPartial: false, pill: pill)
    }

    private func plan(_ rows: [CalendarRow], _ settings: StockbarReminderSettings? = nil,
                      today: FolyncLedgerDay) -> [PlannedReminder] {
        ReminderPlanner.plan(rows: rows, settings: settings ?? allOn, today: today, locale: locale)
    }

    /// One row of each kind, a week out.
    private func oneOfEach(today: FolyncLedgerDay) -> [CalendarRow] {
        let later = CalendarFigures.adding(days: 7, to: today)
        return [row("ex", .exDividend, later, symbol: "ZZA"),
                row("pay", .payment, later, symbol: "ZZB"),
                row("earn", .earnings, later, symbol: "ZZC")]
    }

    // MARK: Switches

    func testAllOffGivesNothing() throws {
        let today = try day("2026-12-08")
        XCTAssertFalse(StockbarReminderSettings().anyOn)
        XCTAssertEqual(plan(oneOfEach(today: today), StockbarReminderSettings(), today: today), [])
    }

    func testEachSwitchAloneGivesOnlyItsKind() throws {
        let today = try day("2026-12-08")
        let rows = oneOfEach(today: today)
        let exOnly = plan(rows, StockbarReminderSettings(exDividend: true), today: today)
        XCTAssertEqual(exOnly.map(\.kind), [.exDividend])
        XCTAssertEqual(exOnly.map(\.fireDay), [try day("2026-12-14")])
        XCTAssertEqual(exOnly.map(\.symbol), ["ZZA"])

        let payOnly = plan(rows, StockbarReminderSettings(payment: true), today: today)
        XCTAssertEqual(payOnly.map(\.kind), [.payment])
        XCTAssertEqual(payOnly.map(\.fireDay), [try day("2026-12-15")])
        XCTAssertEqual(payOnly.map(\.symbol), ["ZZB"])

        let earningsOnly = plan(rows, StockbarReminderSettings(earnings: true), today: today)
        XCTAssertEqual(earningsOnly.map(\.kind), [.earnings])
        XCTAssertEqual(earningsOnly.map(\.fireDay), [try day("2026-12-14")])
        XCTAssertEqual(earningsOnly.map(\.symbol), ["ZZC"])

        XCTAssertEqual(plan(rows, allOn, today: today).count, 3)
    }

    // MARK: Pills

    func testOnlyEstimatedDatesAreSkipped() throws {
        let today = try day("2026-12-08")
        // A Sunday: ex-dividend and earnings remind on the Friday before.
        let later = try day("2026-12-20")
        let end = try day("2026-12-24")
        var rows: [CalendarRow] = []
        for kind in [CalendarEventKind.exDividend, .payment, .earnings] {
            for (name, pill) in [("none", nil), ("upcoming", .upcoming), ("declared", .declared),
                                 ("estimated", CalendarPill.estimated)] as [(String, CalendarPill?)] {
                rows.append(row("\(kind)-\(name)", kind, later, symbol: "ZZ\(name.prefix(1).uppercased())", pill: pill))
            }
        }
        // An earnings range carries the Estimated pill, so it is skipped too.
        rows.append(row("range", .earnings, later, symbol: "ZZR", endDay: end, pill: .estimated))

        let planned = plan(rows, today: today)
        XCTAssertEqual(planned.count, 9)
        XCTAssertFalse(planned.contains { $0.id.contains("estimated") })
        XCTAssertFalse(planned.contains { $0.symbol == "ZZR" })
        for kind in [CalendarEventKind.exDividend, .payment, .earnings] {
            let ids = Set(planned.filter { $0.kind == kind }.map(\.id))
            XCTAssertEqual(ids, Set(["none", "upcoming", "declared"].map {
                "reminder.\(kind)-\($0).\(kind == .payment ? "2026-12-20" : "2026-12-18")"
            }), "\(kind)")
        }
    }

    // MARK: The day before

    func testDayBeforeCrossesMonthYearAndLeapDay() throws {
        let cases: [(today: String, event: String, kind: CalendarEventKind, fire: String)] = [
            // Saturday 1 May: the Friday before, across the month end.
            ("2027-04-20", "2027-05-01", .exDividend, "2027-04-30"),
            // Monday 3 May: back over the weekend and the month end.
            ("2027-04-20", "2027-05-03", .earnings, "2027-04-30"),
            // Friday 1 January: the Thursday before, across the year end.
            ("2026-12-20", "2027-01-01", .earnings, "2026-12-31"),
            // Monday 1 January 2029: the Friday before, across the year end over a weekend.
            ("2028-12-20", "2029-01-01", .exDividend, "2028-12-29"),
            // Wednesday 1 March 2028: Tuesday 29 February.
            ("2028-02-20", "2028-03-01", .exDividend, "2028-02-29"),
            // Monday 1 March 2032: back over Sunday 29 February to Friday 27 February.
            ("2032-02-20", "2032-03-01", .earnings, "2032-02-27"),
            // Monday 1 March 2027, no leap day: Friday 26 February.
            ("2027-02-20", "2027-03-01", .earnings, "2027-02-26"),
            // A Monday's reminder arrives on the Friday: never on the weekend.
            ("2027-01-01", "2027-01-11", .exDividend, "2027-01-08")
        ]
        for item in cases {
            let planned = plan([row("r", item.kind, try day(item.event))], today: try day(item.today))
            XCTAssertEqual(planned.map(\.fireDay), [try day(item.fire)], "\(item.event)")
            XCTAssertEqual(planned.first?.id, "reminder.r.\(item.fire)")
        }
    }

    /// 0 is Monday, 6 Sunday: the fire day is always Monday to Friday.
    func testExDividendAndEarningsRemindOnTheLastWeekdayBefore() throws {
        let today = try day("2026-12-08")
        let cases: [(event: String, weekday: Int, fire: String)] = [
            ("2026-12-14", 0, "2026-12-11"),  // Monday: the Friday before.
            ("2026-12-15", 1, "2026-12-14"),  // Tuesday: Monday.
            ("2026-12-16", 2, "2026-12-15"),  // Wednesday: Tuesday.
            ("2026-12-17", 3, "2026-12-16"),  // Thursday: Wednesday.
            ("2026-12-18", 4, "2026-12-17"),  // Friday: Thursday.
            ("2026-12-19", 5, "2026-12-18"),  // Saturday: the Friday before.
            ("2026-12-20", 6, "2026-12-18")   // Sunday: the Friday before.
        ]
        for kind in [CalendarEventKind.exDividend, .earnings] {
            for item in cases {
                let event = try day(item.event)
                XCTAssertEqual(CalendarFigures.weekdayIndex(event), item.weekday, item.event)
                let planned = plan([row("r", kind, event)], today: today)
                XCTAssertEqual(planned.map(\.fireDay), [try day(item.fire)], "\(kind) \(item.event)")
                XCTAssertEqual(planned.first?.id, "reminder.r.\(item.fire)")
                XCTAssertLessThan(CalendarFigures.weekdayIndex(try day(item.fire)), 5, "a weekday")
            }
        }
    }

    func testAPaymentRemindsOnItsOwnDayAtTheWeekendToo() throws {
        let today = try day("2026-12-08")
        // Saturday, Sunday and Monday.
        for text in ["2026-12-19", "2026-12-20", "2026-12-14"] {
            let planned = plan([row("p", .payment, try day(text))], today: today)
            XCTAssertEqual(planned.map(\.fireDay), [try day(text)], text)
            XCTAssertEqual(planned.first?.id, "reminder.p.\(text)")
        }
    }

    /// The Friday before a Monday has passed at the weekend: no reminder, and
    /// none on the weekend instead.
    func testNoFallbackWhenTheWeekdayBeforeHasPassed() throws {
        let monday = try day("2026-12-14")
        for kind in [CalendarEventKind.exDividend, .earnings] {
            let rows = [row("r", kind, monday)]
            XCTAssertEqual(plan(rows, today: try day("2026-12-12")), [], "Saturday: \(kind)")
            XCTAssertEqual(plan(rows, today: try day("2026-12-13")), [], "Sunday: \(kind)")

            let friday = plan(rows, today: try day("2026-12-11"))
            XCTAssertEqual(friday.map(\.id), ["reminder.r.2026-12-11"], "Friday: due today, \(kind)")
            XCTAssertEqual(friday.map(\.fireDay), [try day("2026-12-11")])
        }
    }

    // MARK: The window

    func testWindowRunsFromTodayToFortyFiveDaysAhead() throws {
        let today = try day("2026-12-08")
        let in45 = try day("2027-01-22")
        let in46 = try day("2027-01-23")
        XCTAssertEqual(CalendarFigures.adding(days: ReminderPlanner.daysAhead, to: today), in45)
        let rows = [
            row("pay-today", .payment, today),
            row("pay-45", .payment, in45),
            row("pay-46", .payment, in46),
            // Its reminder would have been yesterday.
            row("ex-today", .exDividend, today),
            row("earn-today", .earnings, today),
            // Its reminder is today.
            row("earn-tomorrow", .earnings, today.next),
            // Its reminder is on day 45.
            row("ex-46", .exDividend, in46),
            // Already past.
            row("pay-yesterday", .payment, try day("2026-12-07"))
        ]
        let planned = plan(rows, today: today)
        XCTAssertEqual(planned.map(\.id), [
            "reminder.pay-today.2026-12-08",
            "reminder.earn-tomorrow.2026-12-08",
            // Same fire day: the earlier event first.
            "reminder.pay-45.2027-01-22",
            "reminder.ex-46.2027-01-22"
        ])
    }

    func testTheWindowIsMeasuredOnTheRemindersDay() throws {
        // Tuesday: day 45 is Friday 22 January.
        let tuesday = try day("2026-12-08")
        XCTAssertEqual(CalendarFigures.adding(days: 45, to: tuesday), try day("2027-01-22"))
        let kept = plan([
            row("ex-sat-46", .exDividend, try day("2027-01-23")),
            row("earn-sun-47", .earnings, try day("2027-01-24")),
            row("ex-mon-48", .exDividend, try day("2027-01-25"))
        ], today: tuesday)
        XCTAssertEqual(kept.map(\.id), ["reminder.ex-sat-46.2027-01-22", "reminder.earn-sun-47.2027-01-22",
                                         "reminder.ex-mon-48.2027-01-22"], "each Friday is day 45")

        // Thursday: day 46 is Monday 25 January.
        let thursday = try day("2026-12-10")
        XCTAssertEqual(CalendarFigures.adding(days: 46, to: thursday), try day("2027-01-25"))
        let planned = plan([
            // Its reminder is Monday, day 46.
            row("earn-tue-47", .earnings, try day("2027-01-26")),
            // On day 46 itself, but its reminder is Friday, day 43.
            row("ex-mon-46", .exDividend, try day("2027-01-25"))
        ], today: thursday)
        XCTAssertEqual(planned.map(\.id), ["reminder.ex-mon-46.2027-01-22"])
    }

    // MARK: Order and limit

    func testMoreThanTheLimitKeepsTheSoonestInOrder() throws {
        let today = try day("2026-12-08")
        var rows: [CalendarRow] = []
        // (fire day, event day, id) of every reminder the rows give.
        var all: [(fire: FolyncLedgerDay, event: FolyncLedgerDay, id: String)] = []
        // Days back from the event to its reminder, Monday to Sunday.
        let daysBack = [3, 1, 1, 1, 1, 1, 2]
        for offset in 0..<30 {
            let date = CalendarFigures.adding(days: offset, to: today)
            rows.append(row("pay-\(offset)", .payment, date, symbol: "ZZB"))
            all.append((date, date, "pay-\(offset)"))
            // Tuesday to Friday, the reminder falls on the same day as the
            // payment above; Saturday, Sunday and Monday, on the Friday before.
            let event = date.next
            rows.append(row("ex-\(offset)", .exDividend, event, symbol: "ZZA"))
            let fire = CalendarFigures.adding(days: -daysBack[CalendarFigures.weekdayIndex(event)], to: event)
            all.append((fire, event, "ex-\(offset)"))
        }
        let planned = plan(rows.reversed(), today: today)
        XCTAssertEqual(planned.count, ReminderPlanner.limit)
        // Soonest fire day first; on one fire day, by the rows' Calendar order,
        // the earlier event first.
        let expected = all.sorted { lhs, rhs in
            lhs.fire != rhs.fire ? lhs.fire < rhs.fire : lhs.event < rhs.event
        }.prefix(ReminderPlanner.limit).map { "reminder.\($0.id).\($0.fire.string)" }
        XCTAssertEqual(planned.map(\.id), Array(expected))
        // The first Friday, 11 December: its payment, then the ex-dividend
        // dates on Saturday, Sunday and Monday.
        XCTAssertEqual(Array(planned.map(\.id)[6..<10]), [
            "reminder.pay-3.2026-12-11", "reminder.ex-3.2026-12-11",
            "reminder.ex-4.2026-12-11", "reminder.ex-5.2026-12-11"
        ])
    }

    func testOnOneFireDayRowsFollowTheCalendarOrder() throws {
        let today = try day("2026-12-08")
        let event = try day("2026-12-10")
        let rows = [
            row("e2", .earnings, event, symbol: "ZZB"),
            row("e1", .earnings, event, symbol: "ZZA"),
            row("x1", .exDividend, event, symbol: "ZZC")
        ]
        XCTAssertEqual(plan(rows, today: today).map(\.id),
                       ["reminder.x1.2026-12-09", "reminder.e1.2026-12-09", "reminder.e2.2026-12-09"])

        // Friday 11 December is the reminder's day for Saturday, Sunday and
        // Monday alike: the earlier event first.
        let weekend = [
            row("mon", .exDividend, try day("2026-12-14"), symbol: "ZZA"),
            row("sun", .earnings, try day("2026-12-13"), symbol: "ZZB"),
            row("sat", .exDividend, try day("2026-12-12"), symbol: "ZZC"),
            row("fri", .payment, try day("2026-12-11"), symbol: "ZZD")
        ]
        XCTAssertEqual(plan(weekend, today: today).map(\.id),
                       ["reminder.fri.2026-12-11", "reminder.sat.2026-12-11",
                        "reminder.sun.2026-12-11", "reminder.mon.2026-12-11"])
    }

    // MARK: Ids

    func testIdsAreStableChangeWithTheDayAndDropDuplicates() throws {
        let today = try day("2026-12-08")
        let rows = oneOfEach(today: today)
        let first = plan(rows, today: today)
        XCTAssertEqual(first, plan(rows, today: today))
        XCTAssertEqual(first.map(\.id), ["reminder.ex.2026-12-14", "reminder.earn.2026-12-14", "reminder.pay.2026-12-15"])

        let moved = plan([row("pay", .payment, try day("2026-12-16"), symbol: "ZZB")], today: today)
        XCTAssertEqual(moved.map(\.id), ["reminder.pay.2026-12-16"])

        let duplicated = plan([row("dup", .payment, try day("2026-12-16"), symbol: "ZZD"),
                               row("dup", .payment, try day("2026-12-16"), symbol: "ZZE")], today: today)
        XCTAssertEqual(duplicated.map(\.id), ["reminder.dup.2026-12-16"])
        XCTAssertEqual(duplicated.map(\.symbol), ["ZZD"])
    }

    // MARK: When it fires

    func testFireComponentsAreNineLocalWithNoZoneOnClockChangeDays() throws {
        let cases: [(today: String, event: String, kind: CalendarEventKind, fire: String, zone: String)] = [
            // Clocks change on a Sunday, so only a payment's reminder falls on one.
            ("2027-03-20", "2027-03-28", .payment, "2027-03-28", "Europe/London"),
            ("2027-10-20", "2027-10-31", .payment, "2027-10-31", "Europe/London"),
            ("2027-03-01", "2027-03-14", .payment, "2027-03-14", "America/New_York"),
            // A Monday's reminder is on the Friday before the change.
            ("2027-10-20", "2027-11-01", .earnings, "2027-10-29", "Europe/London"),
            ("2027-03-01", "2027-03-15", .exDividend, "2027-03-12", "America/New_York")
        ]
        for item in cases {
            let reminder = try XCTUnwrap(plan([row("r", item.kind, try day(item.event))], today: try day(item.today)).first)
            let components = reminder.fireComponents
            let fire = try day(item.fire)
            XCTAssertEqual(components.year, fire.year)
            XCTAssertEqual(components.month, fire.month)
            XCTAssertEqual(components.day, fire.day)
            XCTAssertEqual(components.hour, 9)
            XCTAssertEqual(components.minute, 0)
            XCTAssertNil(components.timeZone)
            XCTAssertNil(components.calendar)

            // Read in the Mac's zone, that is 09:00 there, even on the day the clocks change.
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: item.zone))
            let instant = try XCTUnwrap(calendar.date(from: components))
            let local = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: instant)
            XCTAssertEqual([local.year, local.month, local.day, local.hour, local.minute],
                           [fire.year, fire.month, fire.day, 9, 0], item.zone)
        }
    }

    // MARK: Words

    func testTitlesAndBodiesNameTheSymbolAndEventOnly() throws {
        let today = try day("2026-12-01")
        let rows = [
            row("ex-paid", .exDividend, try day("2026-12-04"), symbol: "ZZA.L", payDay: try day("2026-12-11"),
                amount: 58.4, currency: "GBP", pill: .declared),
            row("ex-unknown", .exDividend, try day("2026-12-05"), symbol: "ZZB", amount: 1.25, currency: "USD"),
            row("pay", .payment, try day("2026-12-06"), symbol: "ZZC", amount: 96.2, currency: "GBP",
                pill: .upcoming),
            row("earn", .earnings, try day("2026-12-08"), symbol: "ZZD")
        ]
        let planned = plan(rows, today: today)
        XCTAssertEqual(planned.map(\.title), [
            "ZZA.L goes ex-dividend tomorrow",
            // Saturday: the reminder is on Friday, the day before.
            "ZZB goes ex-dividend tomorrow",
            "ZZC pays a dividend today",
            "ZZD reports earnings tomorrow"
        ])
        XCTAssertEqual(planned.map(\.body), ["The dividend is paid on 11 Dec.", "", "", ""])
        for reminder in planned {
            for text in [reminder.title, reminder.body] {
                for amountText in ["58", "1.25", "96", "£", "$", "GBP", "USD"] {
                    XCTAssertFalse(text.contains(amountText), "\(text) names \(amountText)")
                }
            }
        }
    }

    func testTitlesSayTomorrowOnlyWhenTheEventIsTheNextDay() throws {
        let today = try day("2026-12-08")
        let cases: [(event: String, ex: String, earnings: String)] = [
            ("2026-12-15", "ZZA goes ex-dividend tomorrow", "ZZA reports earnings tomorrow"),       // Tuesday
            ("2026-12-18", "ZZA goes ex-dividend tomorrow", "ZZA reports earnings tomorrow"),       // Friday
            // Saturday's reminder is on Friday, the day before.
            ("2026-12-19", "ZZA goes ex-dividend tomorrow", "ZZA reports earnings tomorrow"),
            ("2026-12-20", "ZZA goes ex-dividend on Sunday", "ZZA reports earnings on Sunday"),     // from Friday
            ("2026-12-14", "ZZA goes ex-dividend on Monday", "ZZA reports earnings on Monday")      // from Friday
        ]
        for item in cases {
            let event = try day(item.event)
            XCTAssertEqual(plan([row("x", .exDividend, event)], today: today).map(\.title), [item.ex])
            XCTAssertEqual(plan([row("e", .earnings, event)], today: today).map(\.title), [item.earnings])
        }
        // A payment is always today, whatever the day of the week.
        for text in ["2026-12-14", "2026-12-19", "2026-12-20"] {
            XCTAssertEqual(plan([row("p", .payment, try day(text))], today: today).map(\.title),
                           ["ZZA pays a dividend today"])
        }
        // Asked directly, the title follows the same rule.
        XCTAssertEqual(ReminderPlanner.title(for: row("s", .earnings, try day("2026-12-19")), locale: locale),
                       "ZZA reports earnings tomorrow")
    }

    func testTheWeekdayInATitleFollowsTheLocale() throws {
        let french = Locale(identifier: "fr_FR")
        let monday = try day("2026-12-14")
        let expected = monday.formattingDate.formatted(
            Date.FormatStyle(locale: french, calendar: IncomeFigures.utcCalendar,
                             timeZone: IncomeFigures.utcCalendar.timeZone).weekday(.wide))
        XCTAssertNotEqual(expected, "Monday")
        XCTAssertEqual(ReminderPlanner.weekday(monday, locale: french), expected)
        let planned = ReminderPlanner.plan(rows: [row("x", .exDividend, monday)], settings: allOn,
                                           today: try day("2026-12-08"), locale: french)
        XCTAssertEqual(planned.map(\.title), ["ZZA goes ex-dividend on \(expected)"])
        // The words around it stay English, as every title is.
        XCTAssertEqual(ReminderPlanner.weekday(monday, locale: locale), "Monday")
    }

    func testPayDayIsWrittenAsTheCalendarWritesADay() throws {
        for text in ["2026-12-11", "2027-01-01", "2027-09-30"] {
            let pay = try day(text)
            XCTAssertEqual(ReminderPlanner.dayMonth(pay, locale: locale), IncomeText.dayMonth(pay, locale: locale))
        }
    }

    // MARK: Settings

    func testSettingsDefaultToAllOffAndAnyOnFollowsEachSwitch() {
        XCTAssertEqual(StockbarReminderSettings(), StockbarReminderSettings(exDividend: false, payment: false, earnings: false))
        XCTAssertFalse(StockbarReminderSettings().anyOn)
        XCTAssertTrue(StockbarReminderSettings(exDividend: true).anyOn)
        XCTAssertTrue(StockbarReminderSettings(payment: true).anyOn)
        XCTAssertTrue(StockbarReminderSettings(earnings: true).anyOn)
        XCTAssertEqual(StockbarReminderSettings.key, "alerts.reminders.v1")
    }

    func testSettingsRoundTripAndUnreadableDataReadsAllOff() throws {
        let name = TestDefaultsSuite.makeName("ReminderSettings-")
        defer { TestDefaultsSuite.remove(name) }
        let defaults = try XCTUnwrap(InMemoryTestDefaults(suiteName: name))

        XCTAssertEqual(StockbarReminderSettings.load(defaults: defaults), StockbarReminderSettings())

        let saved = StockbarReminderSettings(exDividend: true, payment: false, earnings: true)
        saved.save(to: defaults)
        XCTAssertNotNil(defaults.data(forKey: StockbarReminderSettings.key))
        XCTAssertEqual(StockbarReminderSettings.load(defaults: defaults), saved)

        StockbarReminderSettings(payment: true).save(to: defaults)
        XCTAssertEqual(StockbarReminderSettings.load(defaults: defaults), StockbarReminderSettings(payment: true))

        defaults.set(Data("not json".utf8), forKey: StockbarReminderSettings.key)
        XCTAssertEqual(StockbarReminderSettings.load(defaults: defaults), StockbarReminderSettings())

        defaults.set("a string", forKey: StockbarReminderSettings.key)
        XCTAssertEqual(StockbarReminderSettings.load(defaults: defaults), StockbarReminderSettings())
    }

    func testSettingsMissingFieldReadsOffAndKeepsTheOthers() throws {
        let name = TestDefaultsSuite.makeName("ReminderSettings-")
        defer { TestDefaultsSuite.remove(name) }
        let defaults = try XCTUnwrap(InMemoryTestDefaults(suiteName: name))

        defaults.set(Data(#"{"exDividend":true,"earnings":true}"#.utf8), forKey: StockbarReminderSettings.key)
        XCTAssertEqual(StockbarReminderSettings.load(defaults: defaults),
                       StockbarReminderSettings(exDividend: true, payment: false, earnings: true))

        defaults.set(Data(#"{"payment":true,"laterSwitch":true}"#.utf8), forKey: StockbarReminderSettings.key)
        XCTAssertEqual(StockbarReminderSettings.load(defaults: defaults), StockbarReminderSettings(payment: true))

        defaults.set(Data(#"{"exDividend":"yes","payment":true}"#.utf8), forKey: StockbarReminderSettings.key)
        XCTAssertEqual(StockbarReminderSettings.load(defaults: defaults), StockbarReminderSettings(payment: true))

        defaults.set(Data("{}".utf8), forKey: StockbarReminderSettings.key)
        XCTAssertEqual(StockbarReminderSettings.load(defaults: defaults), StockbarReminderSettings())
    }
}
