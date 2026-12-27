import Foundation
@preconcurrency import UserNotifications
import XCTest
@testable import Stockbar

/// `ReminderScheduler` on the recording centre, an injected clock and
/// calendar, and in-memory defaults. Never the system centre, never a provider.
@MainActor
final class ReminderSchedulerTests: XCTestCase {
    private final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var center: RecordingNotificationCenter!
    private var clock: Clock!
    private var rows: [CalendarRow] = []
    /// False makes the rows reader answer nil, as when the portfolio is not ready.
    private var portfolioReady = true
    private var rowReads = 0
    /// Called inside the rows reader, after it is counted.
    private var duringRowRead: (() -> Void)?
    private var fetches = 0
    /// The recorded attempt time each fetch found when it started.
    private var attemptsSeenByFetch: [Date?] = []

    private let allOn = StockbarReminderSettings(exDividend: true, payment: true, earnings: true)

    override func setUp() {
        super.setUp()
        suiteName = TestDefaultsSuite.makeName("ReminderScheduler-")
        defaults = InMemoryTestDefaults(suiteName: suiteName)
        center = RecordingNotificationCenter()
        center.status = .authorized
        clock = Clock(at("2026-12-08T08:00:00Z"))
        rows = []
        portfolioReady = true
        rowReads = 0
        duringRowRead = nil
        fetches = 0
        attemptsSeenByFetch = []
    }

    override func tearDown() {
        defaults = nil
        center = nil
        TestDefaultsSuite.remove(suiteName)
        suiteName = nil
        super.tearDown()
    }

    // MARK: Helpers

    private func at(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    private func calendar(_ identifier: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: identifier)!
        return calendar
    }

    private func makeScheduler(center: RecordingNotificationCenter? = nil,
                               calendar: Calendar? = nil,
                               isReady: @escaping @MainActor () async -> Bool = { true }) -> ReminderScheduler {
        let defaults = defaults!
        let clock = clock!
        return ReminderScheduler(
            center: center ?? self.center, defaults: defaults, now: { clock.now },
            calendar: calendar ?? self.calendar("UTC"), isReady: isReady,
            rows: { [unowned self] _ in
                rowReads += 1
                duringRowRead?()
                return portfolioReady ? rows : nil
            },
            fetch: { [unowned self] in
                fetches += 1
                attemptsSeenByFetch.append(defaults.object(forKey: ReminderScheduler.lastFetchAttemptKey) as? Date)
            }
        )
    }

    private func day(_ text: String) -> FolyncLedgerDay {
        FolyncLedgerDay(string: text)!
    }

    /// A made-up Calendar row.
    private func row(_ id: String, _ kind: CalendarEventKind, _ text: String, symbol: String = "ZZA",
                     payDay: String? = nil) -> CalendarRow {
        CalendarRow(id: id, kind: kind, day: day(text), symbol: symbol, payDay: payDay.map(day), endDay: nil,
                    amount: nil, currency: "", amountIsEstimate: false, amountIsPartial: false, pill: nil)
    }

    private func turnOn(_ settings: StockbarReminderSettings? = nil) {
        (settings ?? allOn).save(to: defaults)
    }

    private func planned(today: String, settings: StockbarReminderSettings? = nil) -> [PlannedReminder] {
        ReminderPlanner.plan(rows: rows, settings: settings ?? allOn, today: day(today))
    }

    private var ledger: [String: String] {
        guard let data = defaults.data(forKey: ReminderScheduler.ledgerKey) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    private func seedLedger(_ ledger: [String: String]) throws {
        defaults.set(try JSONEncoder().encode(ledger), forKey: ReminderScheduler.ledgerKey)
    }

    private func request(_ identifier: String, triggered: Bool = true) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "Made up"
        let trigger = triggered
            ? UNCalendarNotificationTrigger(dateMatching: DateComponents(year: 2026, month: 12, day: 20, hour: 9),
                                            repeats: false)
            : nil
        return UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
    }

    private var addedIDs: [String] { center.addedRequests.map(\.identifier) }
    private var pendingIDs: Set<String> { Set(center.pending.map(\.identifier)) }

    // MARK: Inert by default

    /// Nothing can switch a reminder on yet, so this is the released app.
    func testEverySwitchOffAndAnEmptyLedgerDoNothingAtAll() async {
        rows = [row("pay", .payment, "2026-12-10")]
        let scheduler = makeScheduler()

        scheduler.start()
        await scheduler.waitUntilIdle()
        await scheduler.reconcile()
        await scheduler.dailyFetchIfDue()
        await scheduler.pass()
        scheduler.settingsChanged()
        await scheduler.waitUntilIdle()
        scheduler.stop()

        // Saved, but every switch off: the same.
        StockbarReminderSettings().save(to: defaults)
        await scheduler.reconcile()
        await scheduler.dailyFetchIfDue()
        await scheduler.pass()

        XCTAssertTrue(center.isUntouched, "no centre call of any kind")
        XCTAssertEqual(center.pendingReads, 0)
        XCTAssertTrue(center.removedIdentifiers.isEmpty)
        XCTAssertEqual(fetches, 0, "no fetch")
        XCTAssertEqual(rowReads, 0, "nothing read")
        XCTAssertEqual(Set(defaults.dictionaryRepresentation().keys), [StockbarReminderSettings.key],
                       "no ledger and no fetch time written")
    }

    // MARK: Scheduling

    func testAReminderAheadIsScheduledForNineWithACalendarTrigger() async throws {
        rows = [row("ex", .exDividend, "2026-12-15", symbol: "ZZEX", payDay: "2027-01-08"),
                row("pay", .payment, "2026-12-10", symbol: "ZZPAY"),
                row("earn", .earnings, "2026-12-11", symbol: "ZZERN")]
        turnOn()
        let scheduler = makeScheduler()
        await scheduler.reconcile()

        let expected = planned(today: "2026-12-08")
        XCTAssertEqual(expected.count, 3)
        XCTAssertEqual(addedIDs, expected.map(\.id))
        XCTAssertTrue(center.requestedOptions.isEmpty, "never asks")
        for reminder in expected {
            let request = try XCTUnwrap(center.addedRequests.first { $0.identifier == reminder.id })
            XCTAssertEqual(request.content.title, reminder.title)
            XCTAssertEqual(request.content.body, reminder.body)
            XCTAssertEqual(request.content.sound, .default)
            XCTAssertEqual(request.content.categoryIdentifier, "REMINDER")
            XCTAssertEqual(request.content.threadIdentifier, "reminders")
            let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
            XCTAssertFalse(trigger.repeats)
            XCTAssertEqual(trigger.dateComponents, reminder.fireComponents)
            XCTAssertNil(trigger.dateComponents.timeZone, "09:00 wherever the Mac is")
            XCTAssertNil(trigger.dateComponents.calendar)
            XCTAssertEqual(trigger.dateComponents.hour, 9)
            XCTAssertEqual(trigger.dateComponents.minute, 0)
        }
        let ex = try XCTUnwrap(expected.first { $0.kind == .exDividend })
        XCTAssertEqual(ex.fireDay, day("2026-12-14"), "the day before")
        XCTAssertFalse(ex.body.isEmpty)
        XCTAssertEqual(ledger, Dictionary(uniqueKeysWithValues: expected.map { ($0.id, $0.fireDay.string) }))
        XCTAssertEqual(pendingIDs, Set(expected.map(\.id)))

        // A second reconcile adds and removes nothing.
        await scheduler.reconcile()
        XCTAssertEqual(center.addedRequests.count, 3)
        XCTAssertTrue(center.removedIdentifiers.isEmpty)
    }

    func testAnEventThatMovesDayReplacesItsRequest() async throws {
        rows = [row("pay", .payment, "2026-12-10")]
        turnOn()
        let scheduler = makeScheduler()
        await scheduler.reconcile()
        let old = try XCTUnwrap(addedIDs.first)

        rows = [row("pay", .payment, "2026-12-12")]
        await scheduler.reconcile()
        let new = try XCTUnwrap(planned(today: "2026-12-08").first).id
        XCTAssertNotEqual(old, new)
        XCTAssertEqual(center.removedIdentifiers, [[old]])
        XCTAssertEqual(addedIDs, [old, new])
        XCTAssertEqual(pendingIDs, [new])
        XCTAssertEqual(Set(ledger.keys), [new])
    }

    func testASwitchTurnedOffRemovesItsRequestsAndNothingElse() async throws {
        rows = [row("pay", .payment, "2026-12-10", symbol: "ZZPAY"),
                row("earn", .earnings, "2026-12-11", symbol: "ZZERN")]
        center.seedPending(request("price-alert-made-up"))
        center.seedPending(request("Reminder-not-ours"))
        turnOn()
        let scheduler = makeScheduler()
        await scheduler.reconcile()
        let all = planned(today: "2026-12-08")
        let payID = try XCTUnwrap(all.first { $0.kind == .payment }).id
        let earnID = try XCTUnwrap(all.first { $0.kind == .earnings }).id

        turnOn(StockbarReminderSettings(exDividend: true, payment: false, earnings: true))
        await scheduler.reconcile()
        XCTAssertEqual(center.removedIdentifiers, [[payID]])
        XCTAssertEqual(pendingIDs, [earnID, "price-alert-made-up", "Reminder-not-ours"])

        // Every switch off: the rest go, and with the ledger empty it is quiet again.
        StockbarReminderSettings().save(to: defaults)
        await scheduler.reconcile()
        XCTAssertEqual(center.removedIdentifiers, [[payID], [earnID]])
        XCTAssertEqual(pendingIDs, ["price-alert-made-up", "Reminder-not-ours"], "no reminder. prefix: never touched")
        XCTAssertTrue(ledger.isEmpty)
        XCTAssertNil(defaults.object(forKey: ReminderScheduler.ledgerKey))

        let reads = center.pendingReads
        let statusReads = center.statusReads
        await scheduler.reconcile()
        await scheduler.pass()
        XCTAssertEqual(center.pendingReads, reads, "quiet again")
        XCTAssertEqual(center.statusReads, statusReads)
        XCTAssertEqual(fetches, 0)
    }

    // MARK: Late, fired, passed

    func testLateOnTheFireDayItIsSentOnceWithNoTrigger() async throws {
        clock.now = at("2026-12-08T10:00:00Z")
        rows = [row("pay", .payment, "2026-12-08")]
        turnOn()
        let scheduler = makeScheduler()
        await scheduler.reconcile()

        let reminder = try XCTUnwrap(planned(today: "2026-12-08").first)
        XCTAssertEqual(addedIDs, [reminder.id])
        XCTAssertNil(try XCTUnwrap(center.addedRequests.first).trigger, "arrives now")
        XCTAssertEqual(center.delivered.map(\.identifier), [reminder.id])
        XCTAssertEqual(ledger, [reminder.id: "2026-12-08"])

        clock.now = at("2026-12-08T15:00:00Z")
        await scheduler.reconcile()
        XCTAssertEqual(center.addedRequests.count, 1, "not again the same day")

        clock.now = at("2026-12-09T10:00:00Z")
        await scheduler.reconcile()
        XCTAssertEqual(center.addedRequests.count, 1, "nor the next day")
    }

    func testAReminderThatFiredIsNotSentAgainThatDay() async throws {
        rows = [row("pay", .payment, "2026-12-08")]
        turnOn()
        let scheduler = makeScheduler()
        await scheduler.reconcile()  // 08:00: scheduled for 09:00.
        XCTAssertNotNil(try XCTUnwrap(center.addedRequests.first).trigger)

        center.deliverPending()  // 09:00 comes.
        clock.now = at("2026-12-08T10:00:00Z")
        await scheduler.reconcile()
        XCTAssertEqual(center.addedRequests.count, 1)
        XCTAssertTrue(center.removedIdentifiers.isEmpty)
    }

    // Good test: guards the fix for a reminder sent twice when the clock moved back (2026-12-08).
    /// A time zone change that moves the clock back to before 09:00 must not
    /// send a reminder that has already fired.
    func testAReminderThatFiredIsNotScheduledAgainWhenTheClockMovesBack() async throws {
        rows = [row("pay", .payment, "2026-12-08")]
        turnOn()
        let scheduler = makeScheduler()
        await scheduler.reconcile()  // 08:00: scheduled for 09:00.
        center.deliverPending()  // 09:00 comes.

        clock.now = at("2026-12-08T08:30:00Z")  // Before 09:00 again.
        await scheduler.reconcile()
        XCTAssertEqual(center.addedRequests.count, 1)
        XCTAssertTrue(center.pending.isEmpty)
    }

    // Good test: guards the fix for reminders removed while the portfolio was loading (2026-12-08).
    /// A portfolio that is not ready gives no rows to plan from. Planning from
    /// nothing would remove every pending reminder, so the pass changes nothing.
    func testWhileThePortfolioIsNotReadyNothingIsRemovedOrAdded() async throws {
        rows = [row("pay", .payment, "2026-12-10")]
        turnOn()
        let scheduler = makeScheduler()
        await scheduler.reconcile()
        XCTAssertEqual(center.pending.count, 1)
        let ledgerBefore = ledger

        portfolioReady = false
        await scheduler.reconcile()
        XCTAssertEqual(center.pending.count, 1)
        XCTAssertTrue(center.removedIdentifiers.isEmpty)
        XCTAssertEqual(center.addedRequests.count, 1)
        XCTAssertEqual(ledger, ledgerBefore)
    }

    // Good test: guards the fix for reminders removed after a failed load (2026-12-13).
    func testFailedInitialLoadPreservesRemindersAndDailyAttemptUntilSuccessfulEmptyRead() async {
        let model = DataModel(currencyConverter: CurrencyConverter(refreshOnInit: false, loadHistoryOnInit: false),
                              startRuntimeServices: false)
        model.setPortfolioLoadStateForTesting(requiresInitialLoad: true, completed: true, failed: true)
        model.markInitialPortfolioSourceResolved()
        rows = [row("pay", .payment, "2026-12-10")]
        turnOn()
        await makeScheduler().reconcile()
        XCTAssertEqual(center.pending.count, 1)
        let saved = ledger
        XCTAssertEqual(saved.count, 1)

        rows = []
        let scheduler = makeScheduler(isReady: { await ReminderScheduler.portfolioIsReady(model) })
        await scheduler.pass()
        await scheduler.reconcile()
        XCTAssertEqual(center.pending.count, 1)
        XCTAssertTrue(center.removedIdentifiers.isEmpty)
        XCTAssertEqual(ledger, saved)
        XCTAssertNil(defaults.object(forKey: ReminderScheduler.lastFetchAttemptKey))
        XCTAssertEqual(fetches, 0)
        XCTAssertEqual(rowReads, 1)

        model.setPortfolioLoadStateForTesting(requiresInitialLoad: true, completed: true, failed: false)
        await scheduler.pass()
        XCTAssertEqual(attemptsSeenByFetch, [clock.now])
        XCTAssertTrue(center.pending.isEmpty)
        XCTAssertTrue(ledger.isEmpty)
    }

    /// The day turns while the rows are read (they wait for the portfolio):
    /// a reminder planned for yesterday has passed and is skipped.
    func testAFireTimePassedOnAnEarlierDayIsSkipped() async {
        clock.now = at("2026-12-08T23:59:30Z")
        rows = [row("pay", .payment, "2026-12-08")]
        let clock = clock!
        let afterMidnight = at("2026-12-09T00:00:30Z")
        duringRowRead = { clock.now = afterMidnight }
        turnOn()
        let scheduler = makeScheduler()
        await scheduler.reconcile()
        XCTAssertEqual(planned(today: "2026-12-08").count, 1, "planned for the 8th")
        XCTAssertTrue(center.addedRequests.isEmpty)
        XCTAssertTrue(ledger.isEmpty)
    }

    // MARK: The last weekday before

    /// A copy that scheduled a Monday event's reminder for the Sunday under the
    /// old rule loses it on the first reconcile after the update, and gains the
    /// Friday's.
    func testAnOldSundayReminderIsReplacedByTheFridayOne() async throws {
        clock.now = at("2027-01-07T08:00:00Z")  // Thursday.
        rows = [row("ex", .exDividend, "2027-01-11", symbol: "ZZEX"),  // Monday.
                row("earn", .earnings, "2027-01-11", symbol: "ZZERN")]
        let oldIDs = ["reminder.ex.2027-01-10", "reminder.earn.2027-01-10"]
        for id in oldIDs { center.seedPending(request(id)) }
        try seedLedger(Dictionary(uniqueKeysWithValues: oldIDs.map { ($0, "2027-01-10") }))
        turnOn()
        await makeScheduler().reconcile()

        let newIDs = ["reminder.ex.2027-01-08", "reminder.earn.2027-01-08"]
        XCTAssertEqual(planned(today: "2027-01-07").map(\.id), newIDs)
        XCTAssertEqual(center.removedIdentifiers.map(Set.init), [Set(oldIDs)])
        XCTAssertEqual(addedIDs, newIDs)
        XCTAssertEqual(pendingIDs, Set(newIDs))
        XCTAssertEqual(ledger, ["reminder.ex.2027-01-08": "2027-01-08", "reminder.earn.2027-01-08": "2027-01-08"])
        for request in center.addedRequests {
            let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
            XCTAssertEqual(trigger.dateComponents.day, 8, "Friday at 09:00")
        }
    }

    /// The Friday's reminder for a Monday event is the only one: nothing
    /// follows it over the weekend.
    func testAFridayReminderIsNotFollowedByAnotherAtTheWeekend() async throws {
        clock.now = at("2027-01-08T10:00:00Z")  // Friday, after 09:00.
        rows = [row("ex", .exDividend, "2027-01-11", symbol: "ZZEX"),  // Monday.
                row("earn", .earnings, "2027-01-11", symbol: "ZZERN")]
        turnOn()
        let scheduler = makeScheduler()
        await scheduler.reconcile()

        let ids = ["reminder.ex.2027-01-08", "reminder.earn.2027-01-08"]
        XCTAssertEqual(addedIDs, ids)
        XCTAssertTrue(center.addedRequests.allSatisfy { $0.trigger == nil }, "handed over at once")
        XCTAssertEqual(center.delivered.map(\.identifier), ids)

        for moment in ["2027-01-09T08:00:00Z", "2027-01-09T10:00:00Z",   // Saturday.
                       "2027-01-10T08:00:00Z", "2027-01-10T10:00:00Z"] {  // Sunday.
            clock.now = at(moment)
            await scheduler.reconcile()
            XCTAssertEqual(addedIDs, ids, "nothing more: \(moment)")
            XCTAssertTrue(center.pending.isEmpty, moment)
        }
        XCTAssertTrue(planned(today: "2027-01-09").isEmpty)
        XCTAssertTrue(planned(today: "2027-01-10").isEmpty)
    }

    // MARK: Permission

    func testWithoutPermissionNothingIsAddedStaleRequestsStillGoAndNothingIsAsked() async throws {
        for status in [UNAuthorizationStatus.denied, .notDetermined] {
            let center = RecordingNotificationCenter()
            center.status = status
            center.seedPending(request("reminder.gone.2026-12-09"))
            center.seedPending(request("price-alert-made-up"))
            try seedLedger(["reminder.gone.2026-12-09": "2026-12-09", "reminder.old.2026-12-01": "2026-12-01"])
            rows = [row("pay", .payment, "2026-12-10")]
            turnOn()
            await makeScheduler(center: center).reconcile()

            XCTAssertTrue(center.addedRequests.isEmpty, "\(status.rawValue)")
            XCTAssertEqual(center.removedIdentifiers, [["reminder.gone.2026-12-09"]], "\(status.rawValue)")
            XCTAssertEqual(Set(center.pending.map(\.identifier)), ["price-alert-made-up"], "\(status.rawValue)")
            XCTAssertTrue(center.requestedOptions.isEmpty, "never asks: \(status.rawValue)")
            XCTAssertTrue(ledger.isEmpty, "dropped and pruned all the same: \(status.rawValue)")
        }
    }

    // MARK: The ledger

    func testLedgerEntriesMoreThanTwoDaysOldArePruned() async throws {
        try seedLedger(["reminder.a.2026-12-05": "2026-12-05", "reminder.b.2026-12-06": "2026-12-06",
                        "reminder.c.2026-12-08": "2026-12-08", "reminder.d": "not a day"])
        turnOn()
        let scheduler = makeScheduler()
        await scheduler.reconcile()
        XCTAssertEqual(ledger, ["reminder.b.2026-12-06": "2026-12-06", "reminder.c.2026-12-08": "2026-12-08"])

        // With every switch off, the ledger empties as the days pass and the
        // scheduler goes quiet.
        StockbarReminderSettings().save(to: defaults)
        clock.now = at("2026-12-11T08:00:00Z")
        await scheduler.reconcile()
        XCTAssertTrue(ledger.isEmpty)
        let reads = center.pendingReads
        await scheduler.reconcile()
        XCTAssertEqual(center.pendingReads, reads)
    }

    func testAFailedAddDoesNotStopTheOthersAndIsTriedAgain() async throws {
        rows = [row("a", .payment, "2026-12-10", symbol: "ZZA"),
                row("b", .payment, "2026-12-11", symbol: "ZZB"),
                row("c", .payment, "2026-12-12", symbol: "ZZC")]
        turnOn()
        let all = planned(today: "2026-12-08").map(\.id)
        center.failingIdentifiers = [all[0]]
        let scheduler = makeScheduler()
        await scheduler.reconcile()
        XCTAssertEqual(addedIDs, all, "each was tried")
        XCTAssertEqual(pendingIDs, Set(all.dropFirst()))
        XCTAssertEqual(Set(ledger.keys), Set(all.dropFirst()), "only what the centre took")

        center.failingIdentifiers = []
        await scheduler.reconcile()
        XCTAssertEqual(addedIDs, all + [all[0]])
        XCTAssertEqual(pendingIDs, Set(all))
    }

    // MARK: Time zones and clock changes

    /// 21:00 UTC on the 8th is 10:00 on the 9th in Auckland.
    func testTodayAndNineFollowTheInjectedTimeZone() async throws {
        clock.now = at("2026-12-08T21:00:00Z")
        rows = [row("pay", .payment, "2026-12-09")]
        turnOn()

        let auckland = RecordingNotificationCenter()
        auckland.status = .authorized
        await makeScheduler(center: auckland, calendar: calendar("Pacific/Auckland")).reconcile()
        XCTAssertEqual(auckland.addedRequests.count, 1)
        XCTAssertNil(auckland.addedRequests.first?.trigger, "09:00 has passed in Auckland: sent now")

        defaults.removeObject(forKey: ReminderScheduler.ledgerKey)
        let losAngeles = RecordingNotificationCenter()
        losAngeles.status = .authorized
        await makeScheduler(center: losAngeles, calendar: calendar("America/Los_Angeles")).reconcile()
        XCTAssertTrue(losAngeles.addedRequests.first?.trigger is UNCalendarNotificationTrigger,
                      "13:00 on the 8th in Los Angeles: still ahead")
    }

    /// London's clocks go forward at 01:00 UTC on 28 March 2027: 09:00 that
    /// day is 08:00 UTC.
    func testNineOnAClockChangeDayIsLocalNine() async throws {
        rows = [row("pay", .payment, "2027-03-28")]
        turnOn()
        let london = calendar("Europe/London")

        clock.now = at("2027-03-28T07:30:00Z")  // 08:30 in London.
        let before = RecordingNotificationCenter()
        before.status = .authorized
        await makeScheduler(center: before, calendar: london).reconcile()
        XCTAssertTrue(before.addedRequests.first?.trigger is UNCalendarNotificationTrigger, "still ahead")

        defaults.removeObject(forKey: ReminderScheduler.ledgerKey)
        clock.now = at("2027-03-28T08:30:00Z")  // 09:30 in London, 08:30 UTC.
        let after = RecordingNotificationCenter()
        after.status = .authorized
        await makeScheduler(center: after, calendar: london).reconcile()
        XCTAssertEqual(after.addedRequests.count, 1)
        XCTAssertNil(after.addedRequests.first?.trigger, "09:00 has passed in London: sent now")
    }

    // MARK: The daily fetch

    func testTheDailyFetchRunsOnceADayRecordingTheAttemptFirst() async throws {
        let scheduler = makeScheduler()
        await scheduler.dailyFetchIfDue()
        XCTAssertEqual(fetches, 0, "not while every switch is off")
        XCTAssertNil(defaults.object(forKey: ReminderScheduler.lastFetchAttemptKey))

        turnOn()
        let first = clock.now
        await scheduler.dailyFetchIfDue()
        XCTAssertEqual(fetches, 1)
        XCTAssertEqual(attemptsSeenByFetch, [first], "recorded before the fetch")
        XCTAssertEqual(defaults.object(forKey: ReminderScheduler.lastFetchAttemptKey) as? Date, first,
                       "recorded though the fetch found nothing")
        XCTAssertEqual(rowReads, 1, "then reconciled")

        clock.now = first.addingTimeInterval(23 * 60 * 60)
        await scheduler.dailyFetchIfDue()
        await scheduler.pass()
        XCTAssertEqual(fetches, 1, "not again within 24 hours")
        XCTAssertEqual(rowReads, 2, "the pass reconciled without fetching")

        clock.now = first.addingTimeInterval(24 * 60 * 60)
        await scheduler.pass()
        XCTAssertEqual(fetches, 2, "again after")
        XCTAssertEqual(rowReads, 3, "a pass that fetched reconciled once")
        XCTAssertEqual(attemptsSeenByFetch.last, clock.now)

        // A clock set back leaves the last attempt in the future: due again.
        clock.now = first.addingTimeInterval(-60 * 60)
        await scheduler.dailyFetchIfDue()
        XCTAssertEqual(fetches, 3)
    }

    func testTurningASwitchOnReconcilesAndFetches() async {
        rows = [row("pay", .payment, "2026-12-10")]
        let scheduler = makeScheduler()
        turnOn()
        scheduler.settingsChanged()
        await scheduler.waitUntilIdle()
        XCTAssertEqual(fetches, 1)
        XCTAssertEqual(center.addedRequests.count, 1)
    }

    // MARK: Serialised

    // Good test: guards the fix for each reminder scheduled twice by overlapping updates (2026-12-08).
    func testTwoReconcilesStartedTogetherScheduleEachReminderOnce() async throws {
        rows = [row("a", .payment, "2026-12-10", symbol: "ZZA"),
                row("b", .payment, "2026-12-11", symbol: "ZZB")]
        turnOn()
        let first = try XCTUnwrap(planned(today: "2026-12-08").first).id
        // The first add is held back. Unserialised, the second run would read
        // nothing pending and add everything again.
        center.beforeAdd = { identifier in
            if identifier == first { try? await Task.sleep(for: .milliseconds(150)) }
        }
        let scheduler = makeScheduler()
        async let one: Void = scheduler.reconcile()
        async let two: Void = scheduler.reconcile()
        _ = await (one, two)

        XCTAssertEqual(center.addedRequests.count, 2)
        XCTAssertEqual(Set(addedIDs).count, 2)
    }
}
