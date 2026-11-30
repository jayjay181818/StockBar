import Foundation

/// A market's regular sessions, from a bundled exchange calendar
/// (`us_equity_sessions.json`, `uk_equity_sessions.json`). Every question
/// returns nil outside the calendar's years rather than guessing.
struct ExchangeSessionCalendar: Sendable {
    private struct File: Decodable {
        let timeZone: String
        let open: String
        let close: String
        let earlyClose: String
        let firstYear: Int
        let lastYear: Int
        let holidays: Set<String>
        let earlyCloses: Set<String>
    }

    /// One regular session: its exchange-local date and its official hours.
    struct Session: Equatable, Sendable {
        let key: String
        let open: Date
        let close: Date
    }

    let calendar: Calendar
    let years: ClosedRange<Int>
    let holidays: Set<String>
    let earlyCloses: Set<String>
    /// Minutes after local midnight.
    let openMinute: Int
    let closeMinute: Int
    let earlyCloseMinute: Int

    static let newYork = load("us_equity_sessions")
    static let london = load("uk_equity_sessions")

    static func load(_ resource: String, bundle: Bundle = .main) -> Self? {
        guard let url = bundle.url(forResource: resource, withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(File.self, from: data),
              let zone = TimeZone(identifier: file.timeZone),
              let open = minute(file.open), let close = minute(file.close),
              let early = minute(file.earlyClose), file.firstYear <= file.lastYear else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return Self(calendar: calendar, years: file.firstYear...file.lastYear, holidays: file.holidays,
                    earlyCloses: file.earlyCloses, openMinute: open, closeMinute: close, earlyCloseMinute: early)
    }

    private static func minute(_ text: String) -> Int? {
        let parts = text.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else { return nil }
        return parts[0] * 60 + parts[1]
    }

    /// The exchange-local date of an instant, as "yyyy-MM-dd".
    func key(_ instant: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: instant)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Local time `minute` on the date `key`, in the exchange's zone.
    private func instant(_ key: String, minute: Int) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2],
                                                  hour: minute / 60, minute: minute % 60))
    }

    /// Nil beyond the published calendar.
    func isTradingDay(_ key: String) -> Bool? {
        guard let noon = instant(key, minute: 12 * 60), years.contains(calendar.component(.year, from: noon))
        else { return nil }
        return !calendar.isDateInWeekend(noon) && !holidays.contains(key)
    }

    func isTradingDay(_ date: Date) -> Bool? { isTradingDay(key(date)) }

    func isEarlyClose(_ key: String) -> Bool { earlyCloses.contains(key) }

    /// The regular session on `key`; nil when the market is shut that day or
    /// the day is outside the calendar.
    func session(on key: String) -> Session? {
        guard isTradingDay(key) == true,
              let open = instant(key, minute: openMinute),
              let close = instant(key, minute: isEarlyClose(key) ? earlyCloseMinute : closeMinute)
        else { return nil }
        return Session(key: key, open: open, close: close)
    }

    /// The latest session that had closed by `instant`; nil when the search
    /// leaves the calendar's years.
    func lastSession(closedBy instant: Date) -> Session? {
        var cursor = instant
        for _ in 0..<15 {
            let day = key(cursor)
            guard let isOpen = isTradingDay(day) else { return nil }
            if isOpen, let session = session(on: day), session.close <= instant { return session }
            guard let previous = calendar.date(byAdding: .day, value: -1, to: cursor) else { return nil }
            cursor = previous
        }
        return nil
    }
}

/// The overnight window belongs to the following US trading day. A listing's
/// primary exchange alone does not establish the feed's hours or eligibility.
enum USOvernightSession {
    enum Schedule: String {
        case until0355 = "us-0355" // Nasdaq ETA2026-72, also the conservative shared window.
        case until0400 = "us-0400" // NYSE Arca and Cboe EDGX.
        case brokerEligible // Trading 212's 20:00 start, only for explicitly eligible instruments.
    }

    private static let sessions = ExchangeSessionCalendar.newYork

    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York") ?? .gmt
        return calendar
    }()

    static func isUSEquityCandidate(_ symbol: String) -> Bool {
        symbol.range(of: #"^[A-Z]{1,6}(-[A-Z])?$"#, options: .regularExpression) != nil
    }

    static func key(_ day: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: day)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Nil beyond the published exchange calendar.
    private static func tradingDay(_ date: Date) -> Bool? {
        sessions?.isTradingDay(key(date))
    }

    static func tradeDate(at instant: Date, schedule: Schedule) -> Date? {
        let time = calendar.dateComponents([.hour, .minute], from: instant)
        let minute = (time.hour ?? 0) * 60 + (time.minute ?? 0)
        let start = schedule == .brokerEligible ? 20 * 60 : 21 * 60
        let end = schedule == .until0355 ? 235 : 240
        guard minute >= start || minute < end,
              let day = calendar.date(byAdding: .day, value: minute >= start ? 1 : 0,
                                      to: calendar.startOfDay(for: instant)),
              tradingDay(day) == true,
              schedule == .brokerEligible || key(day) >= "2026-12-07" else { return nil }
        return day
    }

    static func previousCloseDate(before day: Date) -> String? {
        var cursor = day
        while let previous = calendar.date(byAdding: .day, value: -1, to: cursor),
              let isOpen = tradingDay(previous) {
            if isOpen { return key(previous) }
            cursor = previous
        }
        return nil
    }

    /// US clock fallback for ordinary sessions, including abbreviated late trading.
    static func ordinaryState(at instant: Date) -> String? {
        guard let isOpen = tradingDay(instant) else { return nil }
        guard isOpen else { return "CLOSED" }
        let clock = calendar.dateComponents([.hour, .minute], from: instant)
        let minute = (clock.hour ?? 0) * 60 + (clock.minute ?? 0)
        let abbreviated = sessions?.earlyCloses.contains(key(instant)) == true
        switch minute {
        case 240..<570: return "PRE"
        case 570..<(abbreviated ? 780 : 960): return "REGULAR"
        case (abbreviated ? 780 : 960)..<(abbreviated ? 1020 : 1200): return "POST"
        default: return "CLOSED"
        }
    }
}

/// Additive wire shape shared by Folync holdings and the Python quote bridge.
struct OvernightEvidence: Codable, Equatable, Sendable {
    struct Quote: Codable, Equatable, Sendable {
        let price: Double
        let timestamp: String
        let changePct: Double?
        let closeDate: String?
        var currency: String?
    }

    let tradeDate: String
    let schedule: String?
    let quote: Quote?
    var expiresAt: String?

    var clock: USOvernightSession.Schedule {
        schedule == "us-0400" ? .until0400 : .until0355
    }

    /// A retained bar remains visible with its as-of time for the session.
    /// Only recent observations support normal cadence. Retries still use the circuit breaker.
    func hasRecentObservation(at now: Date) -> Bool {
        guard let day = USOvernightSession.tradeDate(at: now, schedule: clock),
              let (_, observed) = observation(on: day, at: now) else { return false }
        return now.timeIntervalSince(observed) <= 15 * 60
    }

    func isUnexpired(at now: Date) -> Bool {
        guard let expiresAt else { return true }
        guard let cutoff = FolyncSupplementalDateParser.instant(expiresAt) else { return false }
        return now < cutoff
    }

    func observation(on day: Date, at now: Date) -> (Quote, Date)? {
        guard isUnexpired(at: now), tradeDate == USOvernightSession.key(day), let quote,
              quote.price.isFinite, quote.price > 0,
              let observed = FolyncSupplementalDateParser.instant(quote.timestamp),
              observed <= now, USOvernightSession.tradeDate(at: observed, schedule: clock) == day
        else { return nil }
        return (quote, observed)
    }
}

extension KeyedDecodingContainer {
    /// A malformed optional quote must not invalidate an otherwise usable portfolio.
    func decodeIfPresent(_ type: OvernightEvidence.Type, forKey key: Key) throws -> OvernightEvidence? {
        try? decode(type, forKey: key)
    }
}

struct OvernightQuoteDisplay: Equatable {
    let heading: String
    let detail: String
    let observedAt: Date?
    let price: Double?
    var percent: Double?
    var quoteCurrency: String?

    static func make(symbol: String, currency: String, evidence: OvernightEvidence?, folync: Bool,
                     broker: Bool = false, at now: Date) -> Self? {
        guard USOvernightSession.isUSEquityCandidate(symbol.uppercased()),
              evidence != nil || currency.uppercased() == "USD" else { return nil }
        let clock = evidence?.clock ?? (broker ? .brokerEligible : .until0355)
        guard let day = USOvernightSession.tradeDate(at: now, schedule: clock) else { return nil }
        let key = USOvernightSession.key(day)
        guard let evidence, evidence.tradeDate == key else {
            return Self(heading: "Overnight coverage unknown", detail: "Trade date \(key)",
                        observedAt: nil, price: nil)
        }
        guard evidence.isUnexpired(at: now) else { return nil }
        let source = folync ? "Folync · Yahoo 5m" : "Yahoo"
        // Folync's overnight price is in the listing currency, while its
        // regular financial figures may already be converted to portfolio units.
        let units = folync ? evidence.quote?.currency : currency
        guard let (quote, observed) = evidence.observation(on: day, at: now),
              let units, units.range(of: #"^[A-Z]{3}$"#, options: .regularExpression) != nil else {
            return Self(heading: "Overnight quote unavailable", detail: "\(source) · Trade date \(key)",
                        observedAt: nil, price: nil)
        }
        let amount = MenuPopoverFormatter.currencyExact(quote.price, currency: units)
        var percent: Double?
        if let pct = quote.changePct, pct.isFinite {
            // Folync supplies its own comparable-close decision. Persisted
            // standalone observations may predate the Python split guard.
            if folync || (abs(pct) <= 25 && quote.closeDate != nil && quote.closeDate == USOvernightSession.previousCloseDate(before: day)) {
                percent = pct
            }
        }
        let change = percent.map { MenuPopoverFormatter.percent($0) } ?? "change unavailable"
        let when = observed.formatted(Date.FormatStyle(timeZone: USOvernightSession.calendar.timeZone)
            .month().day().hour().minute().timeZone(.specificName(.short)))
        return Self(heading: "Overnight \(amount) · \(change)", detail: "\(source) · As of \(when) · Trade date \(key)",
                    observedAt: observed, price: quote.price, percent: percent, quoteCurrency: units)
    }
}
