import AppKit
import Combine
import Foundation
@preconcurrency import UserNotifications

/// Turns the reminders `ReminderPlanner` wants into scheduled notifications,
/// and keeps them right as events move and switches change.
///
/// While every switch is off and nothing was ever handed to the centre, it
/// does nothing at all: each pass reads the settings and the ledger from
/// defaults and stops, with no fetch and no call to the notification centre.
///
/// - A reminder still ahead is scheduled with a calendar trigger for 09:00 on
///   its day, wherever the Mac is then.
/// - One whose 09:00 has passed today is sent at once, once: the ledger
///   (`ledgerKey`) records every reminder handed to the centre, so a reminder
///   that fired at 09:00 is not sent again at 10:00.
/// - Pending `reminder.` requests that are no longer planned are removed. No
///   other request is ever touched.
/// - It never asks for permission: unless the owner has allowed notifications
///   it schedules nothing.
///
/// Every run is serialised, so two passes started together cannot schedule a
/// reminder twice.
@MainActor
final class ReminderScheduler {
    /// Identifier → fire day (`yyyy-MM-dd`) of each reminder handed to the centre.
    static let ledgerKey = "alerts.reminders.handed.v1"
    /// When the daily fetch was last attempted, recorded before it starts.
    static let lastFetchAttemptKey = "alerts.reminders.lastFetchAttempt.v1"
    static let identifierPrefix = "reminder."
    static let categoryIdentifier = StockbarNotificationRouting.reminderCategory
    static let threadIdentifier = "reminders"
    static let fetchInterval: TimeInterval = 24 * 60 * 60
    /// The pass cadence of a long-running session, as the automatic backup's.
    static let passInterval: TimeInterval = 6 * 60 * 60
    /// Ledger entries are kept until their fire day is more than this many days old.
    static let ledgerDaysKept = 2
    static let holdingsDebounce: TimeInterval = 5
    /// How long the live closures wait for the portfolio's first load.
    static let initialLoadWait: TimeInterval = 600

    /// The app's scheduler, set at launch, so the Reminders card can say a
    /// switch changed. Nil in tests and until launch has made it.
    static var shared: ReminderScheduler?

    /// Nil when the portfolio is not ready to be read: the pass then changes nothing.
    typealias RowsReader = @MainActor (FolyncLedgerDay) async -> [CalendarRow]?
    typealias Fetch = @MainActor () async -> Void
    typealias HoldingsReader = @MainActor () -> StockbarCalendarInputs

    private let center: any StockbarNotificationCentering
    private let defaults: UserDefaults
    private let now: () -> Date
    private let calendar: Calendar
    private let isReady: @MainActor () async -> Bool
    private let rows: RowsReader
    private let fetch: Fetch
    private let holdings: HoldingsReader?

    /// The last run queued; each run waits for the one before it.
    private var tail: Task<Void, Never>?
    private var timer: Timer?
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []
    private var holdingsWatch: AnyCancellable?

    /// - Parameters:
    ///   - calendar: its time zone decides "today" and when 09:00 is. The
    ///     auto-updating calendar follows a time zone change.
    ///   - rows: the Calendar's upcoming rows for a day, from saved data only.
    ///   - fetch: the daily fetch.
    ///   - holdings: what to watch for holdings coming or going; nil watches nothing.
    init(center: any StockbarNotificationCentering = StockbarNotificationCenters.current,
         defaults: UserDefaults = StockbarRuntimeStorage.userDefaults,
         now: @escaping () -> Date = Date.init,
         calendar: Calendar = .autoupdatingCurrent,
         isReady: @escaping @MainActor () async -> Bool = { true },
         rows: @escaping RowsReader,
         fetch: @escaping Fetch,
         holdings: HoldingsReader? = nil) {
        self.center = center
        self.defaults = defaults
        self.now = now
        self.calendar = calendar
        self.isReady = isReady
        self.rows = rows
        self.fetch = fetch
        self.holdings = holdings
    }

    // MARK: When it runs

    /// Called once at launch: a pass now, then one every six hours, on wake,
    /// when the day changes and on a clock or time zone change.
    func start() {
        guard timer == nil else { return }
        schedulePass()
        let timer = Timer.scheduledTimer(withTimeInterval: Self.passInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.schedulePass() }
        }
        timer.tolerance = 10 * 60
        self.timer = timer

        // A timer set hours ahead does not count time asleep.
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification)
        for name in [Notification.Name.NSCalendarDayChanged, .NSSystemClockDidChange, .NSSystemTimeZoneDidChange] {
            observe(.default, name)
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        for observer in observers { observer.center.removeObserver(observer.token) }
        observers = []
        holdingsWatch = nil
    }

    private func observe(_ notificationCenter: NotificationCenter, _ name: Notification.Name) {
        let token = notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.schedulePass() }
        }
        observers.append((notificationCenter, token))
    }

    /// A switch changed: reconciles at once, then fetches if the day's fetch
    /// is due (a switch turned on for the first time has nothing saved yet).
    func settingsChanged() {
        schedule { await $0.reconcileNow() }
        schedule { _ = await $0.dailyFetchNow() }
    }

    /// Reconciles planned reminders against what is pending.
    func reconcile() async {
        await schedule { await $0.reconcileNow() }.value
    }

    /// Fetches once a day while a switch is on, then reconciles.
    func dailyFetchIfDue() async {
        await schedule { _ = await $0.dailyFetchNow() }.value
    }

    /// What `start()` and its triggers run: the daily fetch if due, then a reconcile.
    func pass() async {
        await schedulePass().value
    }

    /// Waits for every run queued so far.
    func waitUntilIdle() async {
        await tail?.value
    }

    @discardableResult
    private func schedulePass() -> Task<Void, Never> {
        schedule { await $0.passNow() }
    }

    @discardableResult
    private func schedule(_ run: @escaping @MainActor (ReminderScheduler) async -> Void) -> Task<Void, Never> {
        let previous = tail
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await run(self)
        }
        tail = task
        return task
    }

    // MARK: Runs (called only from the queue)

    /// Off: two defaults reads, the settings and the ledger, and nothing else.
    private func passNow() async {
        let settings = StockbarReminderSettings.load(defaults: defaults)
        if await dailyFetchNow(settings: settings) { return }
        await reconcileNow(settings: settings)
    }

    /// True when the pass is complete, including when readiness timed out.
    private func dailyFetchNow(settings known: StockbarReminderSettings? = nil) async -> Bool {
        let settings = known ?? StockbarReminderSettings.load(defaults: defaults)
        guard settings.anyOn else { return false }
        let moment = now()
        if let last = defaults.object(forKey: Self.lastFetchAttemptKey) as? Date,
           // A clock set back leaves an attempt in the future: due again.
           last <= moment, moment.timeIntervalSince(last) < Self.fetchInterval {
            return false
        }
        guard await isReady() else { return true }
        // Recorded first, so a fetch that fails is not tried again on the next
        // pass: Folync rebuilds its whole report for each call.
        defaults.set(now(), forKey: Self.lastFetchAttemptKey)
        await fetch()
        await reconcileNow()
        return true
    }

    private func reconcileNow(settings known: StockbarReminderSettings? = nil) async {
        let settings = known ?? StockbarReminderSettings.load(defaults: defaults)
        let saved = loadLedger()
        guard settings.anyOn || !saved.isEmpty else {
            watchHoldings(false)
            return
        }
        watchHoldings(true)

        var planned: [PlannedReminder] = []
        if settings.anyOn {
            guard await isReady() else { return }
            let day = FolyncLedgerDay(now(), in: calendar.timeZone)
            // Not ready: planning from nothing would remove every pending reminder.
            guard let upcoming = await rows(day) else { return }
            planned = ReminderPlanner.plan(rows: upcoming, settings: settings, today: day)
        }
        // Read after the rows, which can wait for the portfolio to load.
        let moment = now()
        let today = FolyncLedgerDay(moment, in: calendar.timeZone)
        var ledger = saved

        let ours = await center.pendingRequests().map(\.identifier).filter { $0.hasPrefix(Self.identifierPrefix) }
        let plannedIDs = Set(planned.map(\.id))
        let stale = ours.filter { !plannedIDs.contains($0) }
        if !stale.isEmpty {
            await center.removePendingRequests(withIdentifiers: stale)
            for id in stale { ledger[id] = nil }
        }
        // Pruned whatever the permission, so a ledger left after the switches
        // are turned off empties and the scheduler goes quiet again.
        Self.prune(&ledger, today: today)
        if ledger != saved { saveLedger(ledger) }

        let pending = Set(ours)
        await addMissing(planned.filter { !pending.contains($0.id) }, at: moment, today: today, ledger: &ledger)
    }

    /// Hands over the planned reminders that are not pending, if the owner
    /// has allowed notifications. Never asks.
    private func addMissing(_ missing: [PlannedReminder], at moment: Date, today: FolyncLedgerDay,
                            ledger: inout [String: String]) async {
        guard !missing.isEmpty else { return }
        let status = await center.authorizationStatus()
        guard status == .authorized || status == .provisional else { return }

        for reminder in missing {
            let trigger: UNNotificationTrigger?
            switch handover(reminder, at: moment, today: today, ledger: ledger) {
            case .ahead: trigger = UNCalendarNotificationTrigger(dateMatching: reminder.fireComponents, repeats: false)
            case .now: trigger = nil
            case .skip: continue
            }
            await hand(reminder, trigger: trigger, ledger: &ledger)
        }
    }

    private enum Handover {
        /// 09:00 is still ahead: a calendar trigger.
        case ahead
        /// 09:00 has passed today: no trigger, so it arrives now.
        case now
        case skip
    }

    /// A reminder in the ledger was handed over before. It is not pending, so
    /// it has fired, and it is never handed over again: not later that day,
    /// and not when the clock or the time zone moves back to before 09:00.
    private func handover(_ reminder: PlannedReminder, at moment: Date, today: FolyncLedgerDay,
                          ledger: [String: String]) -> Handover {
        guard ledger[reminder.id] == nil, let fire = fireDate(reminder) else { return .skip }
        if fire > moment { return .ahead }
        return reminder.fireDay == today ? .now : .skip
    }

    /// Adds the request and records it in the ledger only once the centre has
    /// taken it, so a failure is tried again on the next pass.
    private func hand(_ reminder: PlannedReminder, trigger: UNNotificationTrigger?,
                      ledger: inout [String: String]) async {
        do {
            try await center.add(Self.request(for: reminder, trigger: trigger))
            ledger[reminder.id] = reminder.fireDay.string
            saveLedger(ledger)
        } catch {
            await Logger.shared.warning("Reminder \(reminder.id) not scheduled: \(error.localizedDescription)")
        }
    }

    /// 09:00 on the fire day in the scheduler's time zone. The day is a
    /// Gregorian date, as `FolyncLedgerDay` is.
    private func fireDate(_ reminder: PlannedReminder) -> Date? {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        return gregorian.date(from: reminder.fireComponents)
    }

    static func request(for reminder: PlannedReminder, trigger: UNNotificationTrigger?) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = reminder.title
        content.body = reminder.body
        content.sound = .default
        content.categoryIdentifier = categoryIdentifier
        content.threadIdentifier = threadIdentifier
        return UNNotificationRequest(identifier: reminder.id, content: content, trigger: trigger)
    }

    // MARK: The ledger

    private func loadLedger() -> [String: String] {
        guard let data = defaults.data(forKey: Self.ledgerKey),
              let ledger = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return ledger
    }

    private func saveLedger(_ ledger: [String: String]) {
        if ledger.isEmpty {
            defaults.removeObject(forKey: Self.ledgerKey)
        } else if let data = try? JSONEncoder().encode(ledger) {
            defaults.set(data, forKey: Self.ledgerKey)
        }
    }

    /// Drops entries whose fire day is more than `ledgerDaysKept` days before
    /// today, and any that cannot be read.
    static func prune(_ ledger: inout [String: String], today: FolyncLedgerDay) {
        let oldest = CalendarFigures.adding(days: -ledgerDaysKept, to: today)
        ledger = ledger.filter { _, day in FolyncLedgerDay(string: day).map { $0 >= oldest } ?? false }
    }

    // MARK: Holdings

    /// Watches the holdings only while reminders are in use, so an idle
    /// scheduler does no work on portfolio changes.
    private func watchHoldings(_ active: Bool) {
        guard let holdings else { return }
        guard active else {
            holdingsWatch = nil
            return
        }
        guard holdingsWatch == nil else { return }
        holdingsWatch = ObservationPublisher.values(of: holdings)
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .seconds(Self.holdingsDebounce), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.schedule { await $0.reconcileNow() } }
    }
}

// MARK: - The live app

extension ReminderScheduler {
    /// The scheduler the app runs: the Calendar's saved upcoming rows for the
    /// current portfolio, and the daily fetch through the coordinator and the
    /// events service. Both wait until the portfolio is ready, so a pass at
    /// launch neither plans from nor fetches for an empty portfolio, or for a
    /// Folync portfolio that has not been applied yet.
    static func live(dataModel: DataModel) -> ReminderScheduler {
        ReminderScheduler(
            isReady: { [weak dataModel] in
                guard let dataModel else { return false }
                return await portfolioIsReady(dataModel)
            },
            rows: { [weak dataModel] today in
                guard let dataModel else { return nil }
                let target = dataModel.preferredCurrency
                let converter = dataModel.currencyConverter
                return await StockbarNextUpModel.savedUpcomingRows(
                    .current(dataModel), today: today, currency: target,
                    convert: { amount, from in converter.convertWithLoadedRates(amount: amount, from: from, to: target) },
                    dividends: FolyncSupplementalCoordinator.shared, events: InstrumentEventsService.shared
                )
            },
            fetch: { [weak dataModel] in
                guard let dataModel else { return }
                await fetchUpcoming(.current(dataModel), today: FolyncLedgerDay(Date(), in: .current),
                                    router: FolyncSupplementalCoordinator.shared,
                                    events: InstrumentEventsService.shared,
                                    eventsAllowed: InstrumentEventsService.canAnswer)
            },
            holdings: { [weak dataModel] in
                dataModel.map(StockbarCalendarInputs.current)
                    ?? StockbarCalendarInputs(isFolyncEnabled: false, isFolyncPortfolio: false,
                                              holdings: [], localHoldings: [])
            }
        )
    }

    /// True once the first trade load has finished and the portfolio's source
    /// (local, Trading 212 or Folync) is settled. The trade load finishes
    /// first, and for a moment a Folync portfolio then reads as another
    /// portfolio. False if that takes longer than `initialLoadWait`.
    static func portfolioIsReady(_ dataModel: DataModel) async -> Bool {
        guard await dataModel.waitForInitialTradeLoad(timeout: initialLoadWait),
              !dataModel.portfolioLoadFailed else { return false }
        let deadline = Date().addingTimeInterval(initialLoadWait)
        while !dataModel.isInitialPortfolioSourceResolved && Date() < deadline {
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                return false
            }
        }
        return dataModel.isInitialPortfolioSourceResolved && !dataModel.portfolioLoadFailed
    }

    /// The daily fetch: only what the Calendar's upcoming view asks for,
    /// unforced, one call at a time, so the fetch policy and the provider
    /// access policy apply unchanged. Never past earnings.
    /// - Folync on, Folync portfolio: Income's dividends query, then one
    ///   events call for the holdings' Yahoo symbols.
    /// - Folync on, another portfolio: nothing.
    /// - Folync off: one events call for the local holdings.
    static func fetchUpcoming(_ inputs: StockbarCalendarInputs, today: FolyncLedgerDay,
                              router: any StockbarIncomeRouting, events: any InstrumentEventsProviding,
                              eventsAllowed: Bool) async {
        let symbols: [String]
        if inputs.isFolyncEnabled {
            guard inputs.isFolyncPortfolio else { return }
            _ = await router.routeDividends(IncomeFigures.query(today: today), forceRefresh: false)
            var seen = Set<String>()
            symbols = inputs.holdings.compactMap(\.yahooSymbol).filter { seen.insert($0.uppercased()).inserted }
        } else {
            symbols = inputs.localHoldings.map(\.symbol)
        }
        guard eventsAllowed, !symbols.isEmpty else { return }
        _ = await events.events(for: symbols, forceRefresh: false)
    }
}
