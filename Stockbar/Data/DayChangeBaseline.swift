import Foundation

/// The regular-session facts of a standalone quote, kept beside the price so
/// the 1D baseline can be worked out again as the clock moves. Only quotes
/// Stockbar fetched itself carry this; a Folync holding never does.
struct RegularSessionQuote: Codable, Equatable, Sendable {
    /// The exchange's time for `regularMarketPrice`, seconds since 1970; 0 when unknown.
    let regularMarketTime: Int
    let regularMarketPrice: Double
    let previousClose: Double
    /// The exchange-local date ("yyyy-MM-dd") of the session `previousClose`
    /// closed, as the quote script read it from the daily bars; nil when unknown.
    let previousCloseDate: String?
    /// When the quote was fetched, seconds since 1970.
    let fetchedAt: Int
    var providerSymbol: String?
}

/// The 1D change of a standalone portfolio is measured from one moment, T:
/// the end of the most recent trading day, the later of New York's and
/// London's official closes that day. Each holding's baseline is the official
/// close of its own market's last session that ended at or before T.
enum DayChangeBaseline {
    enum Resolution: Equatable {
        /// The official close of `session`, the holding's last session ended by T.
        case lastClose(Double, session: String)
        /// No calendar covers the holding (or the date): the provider's previous close, as before.
        case providerPreviousClose(Double)
        /// The quote does not carry the close of the session the calendar asks for.
        case unknown

        /// NaN when unknown, so callers' finite checks leave the holding out.
        var price: Double {
            switch self {
            case .lastClose(let price, _), .providerPreviousClose(let price): price
            case .unknown: .nan
            }
        }
    }

    /// T: the end of the most recent trading day that had ended by `now`. A
    /// trading day is a calendar date on which either market has a regular
    /// session; it ends at the later of their closes. Nil when either calendar
    /// is missing or does not cover a date the search needs.
    static func lastClose(at now: Date,
                          markets: [ExchangeSessionCalendar?] = [.newYork, .london]) -> Date? {
        guard !markets.isEmpty, markets.allSatisfy({ $0 != nil }) else { return nil }
        let markets = markets.compactMap { $0 }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        guard let start = utc.date(byAdding: .day, value: 1, to: now) else { return nil }
        for offset in 0..<15 {
            guard let day = utc.date(byAdding: .day, value: -offset, to: start) else { return nil }
            let parts = utc.dateComponents([.year, .month, .day], from: day)
            let key = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
            var end: Date?
            for market in markets {
                guard let isOpen = market.isTradingDay(key) else { return nil }
                if isOpen, let close = market.session(on: key)?.close { end = max(end ?? close, close) }
            }
            if let end, end <= now { return end }
        }
        return nil
    }

    /// The calendar for a holding: New York for a plain US ticker in New York
    /// time, London for a ".L" listing in London time. Anything else has none.
    static func market(symbol: String, timeZone: String,
                       newYork: ExchangeSessionCalendar? = .newYork,
                       london: ExchangeSessionCalendar? = .london) -> ExchangeSessionCalendar? {
        let symbol = symbol.uppercased()
        if timeZone == "America/New_York", USOvernightSession.isUSEquityCandidate(symbol) { return newYork }
        if timeZone == "Europe/London", symbol.hasSuffix(".L") { return london }
        return nil
    }

    static func resolve(symbol: String, info: TradingInfo, at now: Date,
                        newYork: ExchangeSessionCalendar? = .newYork,
                        london: ExchangeSessionCalendar? = .london) -> Resolution {
        let provider = Resolution.providerPreviousClose(info.prevClosePrice)
        guard let quote = info.regularSession,
              let market = market(symbol: quote.providerSymbol ?? symbol, timeZone: info.exchangeTimezoneName,
                                  newYork: newYork, london: london),
              let cutoff = lastClose(at: now, markets: [newYork, london]),
              let session = market.lastSession(closedBy: cutoff) else { return provider }

        let observed = quote.regularMarketTime > 0
            ? Date(timeIntervalSince1970: TimeInterval(quote.regularMarketTime)) : nil
        // A regular price observed on that session's date is its close. One
        // fetched just before the bell is the latest price known for it: the
        // holding is valued at that same price, so its 1D reads 0 until a later
        // quote arrives, rather than unknown for the closed market's refresh
        // interval every evening.
        if let observed, market.key(observed) == session.key,
           quote.regularMarketPrice.isFinite, quote.regularMarketPrice > 0 {
            return .lastClose(quote.regularMarketPrice, session: session.key)
        }
        guard quote.previousClose.isFinite, quote.previousClose > 0 else { return .unknown }
        // The previous close counts when the quote script dated it to that
        // session, or, undated (Twelve Data, FMP, a backfilled close), when the
        // quote itself is from a later session: the session before any session
        // that began after T is that last closed one.
        if quote.previousCloseDate == session.key {
            return .lastClose(quote.previousClose, session: session.key)
        }
        if quote.previousCloseDate == nil, let observed, observed > session.close {
            return .lastClose(quote.previousClose, session: session.key)
        }
        return .unknown
    }
}

extension RealTimeTrade {
    /// The price the 1D change is measured from: NaN when it is not known.
    func dayChangeBaseline(at now: Date = Date()) -> Double {
        DayChangeBaseline.resolve(symbol: trade.name, info: realTimeInfo, at: now).price
    }
}
