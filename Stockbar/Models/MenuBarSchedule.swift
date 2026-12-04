import Foundation

/// The market a holding's menu bar schedule follows by default.
enum MenuBarScheduleMarket: String, Codable, CaseIterable, Sendable {
    case london
    case us
    case other

    /// London for a UK listing, US for a plain US ticker, anything else
    /// other. A known exchange time zone that disagrees makes it other, so the
    /// item shows rather than following the wrong market's hours.
    static func market(for symbol: String, exchangeTimeZone: String = "") -> Self {
        let symbol = symbol.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let zone = exchangeTimeZone.trimmingCharacters(in: .whitespacesAndNewlines)
        if SymbolMetadata.isUKSymbol(symbol) {
            return zone.isEmpty || zone == "Europe/London" ? .london : .other
        }
        if USOvernightSession.isUSEquityCandidate(symbol) {
            return zone.isEmpty || zone == "America/New_York" ? .us : .other
        }
        return .other
    }

    var title: String {
        switch self {
        case .london: "London shares"
        case .us: "US shares"
        case .other: "Other listings"
        }
    }

    /// Whether the bundled exchange calendars cover this market.
    var hasMarketHours: Bool { self != .other }
}

/// Show the item around the market's sessions, from the bundled exchange
/// calendar, so weekends, holidays and half days need no setting.
struct MenuBarMarketHours: Codable, Equatable, Hashable, Sendable {
    enum Session: String, Codable, CaseIterable, Sendable {
        /// The regular session: 08:00–16:30 London, 09:30–16:00 New York.
        case regular
        /// US only: pre-market and after-hours, 04:00–20:00 New York.
        case extended
        /// From 20:00 New York the evening before each New York trading day
        /// until 20:00 on it, so Sunday evening to Friday 20:00 New York: the
        /// end of US after-hours, 01:00 Saturday in the UK most of the year.
        /// Offered to London shares too, always on New York's calendar.
        case aroundTheClock

        static func available(for market: MenuBarScheduleMarket) -> [Self] {
            switch market {
            case .us: [.regular, .extended, .aroundTheClock]
            case .london: [.regular, .aroundTheClock]
            case .other: []
            }
        }
    }

    var session: Session = .regular
    var minutesBeforeOpen: Int = 0
    var minutesAfterClose: Int = 60

    /// Margins are capped at a day: an imported settings file can hold any
    /// integer, and the arithmetic on them must not overflow.
    static let maximumMargin = 24 * 60
    var beforeOpen: Int { min(max(minutesBeforeOpen, 0), Self.maximumMargin) }
    var afterClose: Int { min(max(minutesAfterClose, 0), Self.maximumMargin) }

    /// The session actually used: one the market does not offer falls back to regular.
    func effectiveSession(for market: MenuBarScheduleMarket) -> Session {
        Session.available(for: market).contains(session) ? session : .regular
    }
}

/// Show the item on chosen days of the week between two clock times.
struct MenuBarCustomHours: Codable, Equatable, Hashable, Sendable {
    /// `Calendar` weekdays: 1 is Sunday, 7 is Saturday.
    var weekdays: Set<Int> = [2, 3, 4, 5, 6]
    /// Minutes after local midnight.
    var startMinute: Int = 8 * 60
    /// Minutes after local midnight. At or before `startMinute` the window
    /// runs past midnight into the next day; equal means a whole day.
    var endMinute: Int = 17 * 60
    var timeZoneIdentifier: String = TimeZone.current.identifier

    var timeZone: TimeZone { TimeZone(identifier: timeZoneIdentifier) ?? .current }
    var crossesMidnight: Bool { endMinute <= startMinute }
}

enum MenuBarSchedule: Codable, Equatable, Hashable, Sendable {
    case always
    case marketHours(MenuBarMarketHours)
    case custom(MenuBarCustomHours)

    enum Kind: String, CaseIterable, Sendable {
        case always, marketHours, custom
    }

    var kind: Kind {
        switch self {
        case .always: .always
        case .marketHours: .marketHours
        case .custom: .custom
        }
    }
}

/// Which stock items are shown when: one schedule per market, and an
/// optional override per symbol. Kept in defaults rather than on the holding,
/// so it applies equally to manual, Trading 212 and Folync holdings.
struct MenuBarScheduleSettings: Codable, Equatable, Sendable {
    static let userDefaultsKey = "menuBar.schedules.v1"

    var london: MenuBarSchedule = .always
    var us: MenuBarSchedule = .always
    var other: MenuBarSchedule = .always
    /// Keyed by upper-cased symbol.
    var overrides: [String: MenuBarSchedule] = [:]

    func marketSchedule(_ market: MenuBarScheduleMarket) -> MenuBarSchedule {
        switch market {
        case .london: london
        case .us: us
        case .other: other
        }
    }

    mutating func setMarketSchedule(_ schedule: MenuBarSchedule, for market: MenuBarScheduleMarket) {
        switch market {
        case .london: london = schedule
        case .us: us = schedule
        case .other: other = schedule
        }
    }

    static func key(for symbol: String) -> String {
        symbol.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func override(for symbol: String) -> MenuBarSchedule? {
        overrides[Self.key(for: symbol)]
    }

    mutating func setOverride(_ schedule: MenuBarSchedule?, for symbol: String) {
        overrides[Self.key(for: symbol)] = schedule
    }

    /// The schedule that applies to `symbol`: its override, else its market's.
    func schedule(for symbol: String, exchangeTimeZone: String = "") -> MenuBarSchedule {
        override(for: symbol)
            ?? marketSchedule(MenuBarScheduleMarket.market(for: symbol, exchangeTimeZone: exchangeTimeZone))
    }

    func evaluate(symbol: String, exchangeTimeZone: String = "", at now: Date) -> MenuBarSchedulePolicy.Evaluation {
        MenuBarSchedulePolicy.evaluate(
            schedule(for: symbol, exchangeTimeZone: exchangeTimeZone),
            market: MenuBarScheduleMarket.market(for: symbol, exchangeTimeZone: exchangeTimeZone),
            at: now
        )
    }

    static func load(defaults: UserDefaults = StockbarRuntimeStorage.userDefaults) -> Self {
        guard let data = defaults.data(forKey: userDefaultsKey),
              let settings = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return settings
    }

    func save(defaults: UserDefaults = StockbarRuntimeStorage.userDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.userDefaultsKey)
    }
}

/// Decides whether a schedule shows its item at an instant, and when that
/// next changes, so the menu bar needs one timer rather than a poll.
enum MenuBarSchedulePolicy {
    struct Evaluation: Equatable, Sendable {
        let isVisible: Bool
        /// When `isVisible` next flips; nil when it never does within the
        /// days searched, or the calendar cannot say.
        let nextChange: Date?

        static let alwaysVisible = Self(isVisible: true, nextChange: nil)
    }

    private struct Window {
        var start: Date
        var end: Date
    }

    static func evaluate(_ schedule: MenuBarSchedule,
                         market: MenuBarScheduleMarket,
                         at now: Date,
                         newYork: ExchangeSessionCalendar? = .newYork,
                         london: ExchangeSessionCalendar? = .london) -> Evaluation {
        switch schedule {
        case .always:
            return .alwaysVisible
        case .marketHours(let hours):
            let calendar: ExchangeSessionCalendar?
            switch (market, hours.effectiveSession(for: market)) {
            case (.other, _): calendar = nil
            case (_, .aroundTheClock), (.us, _): calendar = newYork
            case (.london, _): calendar = london
            }
            // No calendar, or a date beyond it: show rather than guess.
            guard let calendar, let windows = marketWindows(hours, market: market, calendar: calendar, around: now)
            else { return .alwaysVisible }
            return evaluate(windows, at: now)
        case .custom(let hours):
            return evaluate(customWindows(hours, around: now), at: now)
        }
    }

    private static func evaluate(_ windows: [Window], at now: Date) -> Evaluation {
        let merged = merge(windows)
        if let current = merged.first(where: { $0.start <= now && now < $0.end }) {
            return Evaluation(isVisible: true, nextChange: current.end)
        }
        return Evaluation(isVisible: false, nextChange: merged.first(where: { $0.start > now })?.start)
    }

    private static func merge(_ windows: [Window]) -> [Window] {
        var merged: [Window] = []
        for window in windows.filter({ $0.start < $0.end }).sorted(by: { $0.start < $1.start }) {
            if let last = merged.last, window.start <= last.end {
                merged[merged.count - 1].end = max(last.end, window.end)
            } else {
                merged.append(window)
            }
        }
        return merged
    }

    /// The days searched either side of now: enough to span the longest run
    /// of closed days (a long weekend plus holidays) and a whole week.
    private static let daysBefore = 3
    private static let daysAfter = 10

    /// Nil when the calendar cannot say whether today is a trading day.
    private static func marketWindows(_ hours: MenuBarMarketHours,
                                      market: MenuBarScheduleMarket,
                                      calendar: ExchangeSessionCalendar,
                                      around now: Date) -> [Window]? {
        guard calendar.isTradingDay(calendar.key(now)) != nil else { return nil }
        let session = hours.effectiveSession(for: market)
        let before = TimeInterval(hours.beforeOpen * 60)
        let after = TimeInterval(hours.afterClose * 60)
        var windows: [Window] = []
        for offset in -daysBefore...daysAfter {
            guard let day = calendar.calendar.date(byAdding: .day, value: offset, to: now) else { continue }
            let key = calendar.key(day)
            guard let regular = calendar.session(on: key) else { continue }
            let start: Date
            let end: Date
            switch session {
            case .regular:
                start = regular.open
                end = regular.close
            case .extended, .aroundTheClock:
                // After-hours run four hours past the close: 20:00, or 17:00 on a half day.
                end = regular.close.addingTimeInterval(4 * 3600)
                guard let preMarket = calendar.instant(key, minute: 4 * 60) else { continue }
                if session == .extended {
                    start = preMarket
                } else {
                    guard let evening = calendar.instant(key, minute: 20 * 60),
                          let previousEvening = calendar.calendar.date(byAdding: .day, value: -1, to: evening)
                    else { continue }
                    start = previousEvening
                }
            }
            windows.append(Window(start: start.addingTimeInterval(-before), end: end.addingTimeInterval(after)))
        }
        return windows
    }

    private static func customWindows(_ hours: MenuBarCustomHours, around now: Date) -> [Window] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = hours.timeZone
        let today = calendar.startOfDay(for: now)
        let startMinute = min(max(hours.startMinute, 0), 24 * 60 - 1)
        let endMinute = min(max(hours.endMinute, 0), 24 * 60 - 1)
        var windows: [Window] = []
        for offset in -daysBefore...daysAfter {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today),
                  hours.weekdays.contains(calendar.component(.weekday, from: day)),
                  let start = calendar.date(bySettingHour: startMinute / 60, minute: startMinute % 60,
                                            second: 0, of: day),
                  let endDay = endMinute <= startMinute ? calendar.date(byAdding: .day, value: 1, to: day) : day,
                  let end = calendar.date(bySettingHour: endMinute / 60, minute: endMinute % 60,
                                          second: 0, of: endDay)
            else { continue }
            windows.append(Window(start: start, end: end))
        }
        return windows
    }
}
