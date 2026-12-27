import AppKit
import PDFKit
import SwiftUI
import XCTest
@testable import Stockbar

@MainActor
final class OvernightSessionTests: XCTestCase {
    private func date(_ utc: String) throws -> Date {
        try XCTUnwrap(FolyncSupplementalDateParser.instant(utc))
    }

    private func evidence(_ stamp: String = "2026-12-07T02:05:00Z", close: String? = "2026-12-04",
                          schedule: String? = nil) -> OvernightEvidence {
        OvernightEvidence(tradeDate: "2026-12-07", schedule: schedule,
                          quote: .init(price: 102, timestamp: stamp, changePct: 2, closeDate: close, currency: "USD"))
    }

    func testTradeDatesOnVenueBoundariesDSTAndHolidayReopen() throws {
        typealias Schedule = USOvernightSession.Schedule
        let cases: [(String, Schedule, String?)] = [
            ("2026-11-30T02:05:00Z", .until0355, nil),
            ("2026-12-07T01:05:00Z", .brokerEligible, "2026-12-07"),
            ("2026-12-07T01:59:59Z", .until0400, nil),
            ("2026-12-07T02:00:00Z", .until0355, "2026-12-07"),
            ("2026-12-07T08:54:59Z", .until0355, "2026-12-07"),
            ("2026-12-07T08:55:00Z", .until0355, nil),
            ("2026-12-07T08:59:59Z", .until0400, "2026-12-07"),
            ("2026-12-07T09:00:00Z", .until0400, nil),
            ("2026-12-12T02:05:00Z", .until0400, nil),
            ("2026-12-25T02:05:00Z", .until0355, nil),
            ("2027-01-01T02:05:00Z", .until0355, nil),
            ("2027-01-19T02:05:00Z", .until0355, "2027-01-19"),
            ("2027-03-15T01:05:00Z", .until0355, "2027-03-15"),
            ("2027-11-08T02:05:00Z", .until0355, "2027-11-08"),
            ("2027-12-31T02:05:00Z", .until0355, "2027-12-31"),
            ("2029-01-03T02:05:00Z", .until0400, nil)
        ]
        for (utc, schedule, expected) in cases {
            let day = USOvernightSession.tradeDate(at: try date(utc), schedule: schedule)
            XCTAssertEqual(day.map(USOvernightSession.key), expected, utc)
        }
        XCTAssertEqual(USOvernightSession.ordinaryState(at: try date("2026-12-24T18:00:00Z")), "POST")
        XCTAssertEqual(USOvernightSession.ordinaryState(at: try date("2026-12-24T22:00:00Z")), "CLOSED")
        XCTAssertEqual(USOvernightSession.previousCloseDate(before: try date("2026-12-28T17:00:00Z")), "2026-12-24")
        XCTAssertEqual(USOvernightSession.previousCloseDate(before: try date("2027-01-04T17:00:00Z")), "2026-12-31")
    }

    func testOnlyRecentTimestampedSymbolsLeaveClosedMarketCadence() throws {
        let now = try date("2026-12-07T02:07:00Z")
        func ttl(_ symbol: String, _ quote: OvernightEvidence?) -> Double {
            RefreshService.freshnessInterval(forRefreshInterval: 60, symbol: symbol, at: now, overnight: quote)
        }
        XCTAssertEqual(ttl("AAPL", evidence()), 54)
        XCTAssertEqual(ttl("AAPL", nil), 1800)
        XCTAssertEqual(ttl("AAPL", evidence("2026-12-07T02:08:00Z")), 1800)
        XCTAssertEqual(ttl("VOD.L", evidence()), 1800)
        XCTAssertFalse(evidence().hasRecentObservation(at: try date("2026-12-07T02:30:00Z")))
        var broker = TradingInfo()
        broker.marketState = "POST" // A retained Friday flag cannot enable Sunday polling.
        broker.lastUpdateTime = Int(now.timeIntervalSince1970)
        XCTAssertTrue(BrokerLinkedMarketDataRefreshPolicy.shouldSkipMarketRefresh(symbol: "AAPL", tradingInfo: broker, now: now))
    }

    func testCachedQuotesExpireAtTheRightCutoffAndKeepUnknownInputsDistinct() throws {
        func display(_ quote: OvernightEvidence?, _ utc: String, symbol: String = "AAPL", folync: Bool = true) throws -> OvernightQuoteDisplay? {
            .make(symbol: symbol, currency: "USD", evidence: quote, folync: folync, at: try date(utc))
        }
        let launch = "2026-12-07T02:07:00Z"
        var expired = evidence()
        expired.expiresAt = launch
        XCTAssertNil(try display(expired, launch))
        XCTAssertNil(try display(evidence(), launch, symbol: "VOD.L"))
        XCTAssertEqual(try display(nil, launch)?.heading, "Overnight coverage unknown")
        let absent = OvernightEvidence(tradeDate: "2026-12-07", schedule: nil, quote: nil)
        XCTAssertEqual(try display(absent, launch)?.heading, "Overnight quote unavailable")
        XCTAssertEqual(try display(evidence("2026-12-07T03:05:00Z"), launch)?.heading, "Overnight quote unavailable")
        XCTAssertEqual(try display(evidence("2026-12-04T21:05:00Z"), launch)?.heading, "Overnight quote unavailable")
        XCTAssertTrue(try XCTUnwrap(display(evidence(close: "2026-12-03"), launch, folync: false)).heading.contains("change unavailable"))
        XCTAssertNil(try display(evidence(schedule: "unknown"), "2026-12-07T08:56:00Z"))
        XCTAssertEqual(try display(evidence(schedule: "us-0400"), "2026-12-07T08:56:00Z")?.price, 102)
        XCTAssertEqual(try display(evidence(), "2026-12-08T02:05:00Z")?.heading, "Overnight coverage unknown")
    }

    func testCachedStandaloneSplitComparisonIsSuppressedWhileFolyncOwnsItsMove() throws {
        let observed = try date("2026-12-07T02:05:00Z")
        func display(folync: Bool, pct: Double?) throws -> OvernightQuoteDisplay {
            let quote = OvernightEvidence.Quote(price: 50.5, timestamp: "2026-12-07T02:05:00Z",
                                                changePct: pct, closeDate: "2026-12-04", currency: "USD")
            let session = OvernightEvidence(tradeDate: "2026-12-07", schedule: nil, quote: quote)
            return try XCTUnwrap(.make(symbol: "AAPL", currency: "USD", evidence: session, folync: folync, at: observed))
        }
        let standalone = try display(folync: false, pct: -49.5)
        XCTAssertEqual(standalone.price, 50.5)
        XCTAssertEqual(standalone.observedAt, observed)
        XCTAssertTrue(standalone.heading.contains("change unavailable"))
        XCTAssertNil(standalone.percent)
        XCTAssertEqual(try display(folync: true, pct: -49.5).percent, -49.5)
        XCTAssertNil(try display(folync: true, pct: nil).percent)
    }

    func testNativePopoverRowRendersObservedPriceTimeAndTradeDate() throws {
        let now = try date("2026-12-07T02:09:00Z")
        let presentation = try XCTUnwrap(OvernightQuoteDisplay.make(
            symbol: "AAPL", currency: "USD", evidence: evidence(), folync: true, at: now))
        XCTAssertEqual(presentation.observedAt, try date("2026-12-07T02:05:00Z"))
        let metrics = MenuPopoverMetrics(exchangeName: "US Market", marketValue: 100, totalPnL: 3,
                                         totalPnLPercent: 3, dayPnL: 7, dayPnLPercent: 7,
                                         priceChange: 7, priceChangePercent: 7, units: 1,
                                         avgCost: 97, currency: "USD", updatedText: "Fixture",
                                         canEditUnits: false, overnight: presentation)
        let popover = MenuPriceChartView(symbol: "AAPL", currentPrice: 100, currency: "USD", metrics: metrics)
        let pdf = try renderPDF(popover)
        let page = try XCTUnwrap(PDFDocument(data: pdf)?.string)
        for text in ["Overnight", "102", MenuPopoverFormatter.percent(2), "Yahoo 5m", "05",
                     "2026-12-07", "100", "24h P&L", MenuPopoverFormatter.percent(7)] {
            XCTAssertTrue(page.contains(text), "Missing \(text) from native popover: \(page)")
        }
        // Export the native quote row at the popover width. The full popover
        // also contains AppKit controls that SwiftUI cannot export as vectors.
        let row = OvernightQuoteRow(display: presentation)
            .frame(width: 298, alignment: .leading).padding(16)
            .environment(\.colorScheme, .light).background(.white)
        let attachment = XCTAttachment(data: try renderPDF(row), uniformTypeIdentifier: "com.adobe.pdf")
        attachment.name = "Sunday overnight quote in Stockbar"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func renderPDF(_ view: some View) throws -> Data {
        let pdf = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: pdf as CFMutableData))
        let renderer = ImageRenderer(content: view)
        renderer.render { size, draw in
            var page = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &page, nil) else { return }
            context.beginPDFPage(nil)
            draw(context)
            context.endPDFPage()
            context.closePDF()
        }
        return pdf as Data
    }
}

/// The 1D baseline: T, the end of the latest trading day across New York and
/// London, and each holding's last official close at or before it.
@MainActor
final class DayChangeBaselineTests: XCTestCase {
    private func at(_ utc: String) throws -> Date {
        try XCTUnwrap(FolyncSupplementalDateParser.instant(utc))
    }

    private func seconds(_ utc: String) throws -> Int { Int(try at(utc).timeIntervalSince1970) }

    /// A standalone quote as the refresh stores it. Times are UTC.
    private func quote(_ symbol: String, time: String?, price: Double, previous: Double,
                       previousDate: String?, fetched: String) throws -> TradingInfo {
        var info = TradingInfo()
        info.currentPrice = price
        info.prevClosePrice = previous
        info.previousClose = previous
        info.exchangeTimezoneName = symbol.hasSuffix(".L") ? "Europe/London" : "America/New_York"
        info.currency = symbol.hasSuffix(".L") ? "GBP" : "USD"
        info.regularMarketTime = try time.map(seconds) ?? 0
        info.regularSession = RegularSessionQuote(
            regularMarketTime: try time.map(seconds) ?? 0, regularMarketPrice: price, previousClose: previous,
            previousCloseDate: previousDate, fetchedAt: try seconds(fetched))
        return info
    }

    private func baseline(_ symbol: String, _ info: TradingInfo, _ now: String) throws -> DayChangeBaseline.Resolution {
        DayChangeBaseline.resolve(symbol: symbol, info: info, at: try at(now))
    }

    private func lastClose(_ now: String) throws -> Date? {
        DayChangeBaseline.lastClose(at: try at(now))
    }

    // Good test: guards the fix for yesterday's move shown as today's (2026-11-30).
    func testTheOwnersTableOfMondayAndThanksgivingMornings() throws {
        // Mon 30 Nov 09:13: T is Friday's New York early close, 18:00 UK.
        XCTAssertEqual(try lastClose("2026-11-30T09:13:00Z"), try at("2026-11-27T18:00:00Z"))
        let usFriday = try quote("FAKEUS", time: "2026-11-27T18:00:00Z", price: 100, previous: 98,
                                 previousDate: "2026-11-25", fetched: "2026-11-28T10:00:00Z")
        XCTAssertEqual(try baseline("FAKEUS", usFriday, "2026-11-30T09:13:00Z"), .lastClose(100, session: "2026-11-27"))
        let ukMonday = try quote("FAKE.L", time: "2026-11-30T09:12:00Z", price: 205, previous: 200,
                                 previousDate: "2026-11-27", fetched: "2026-11-30T09:13:00Z")
        XCTAssertEqual(try baseline("FAKE.L", ukMonday, "2026-11-30T09:13:00Z"), .lastClose(200, session: "2026-11-27"))

        // Mon 17:00: London has shut, New York is open; T is still Friday.
        XCTAssertEqual(try lastClose("2026-11-30T17:00:00Z"), try at("2026-11-27T18:00:00Z"))
        let usMonday = try quote("FAKEUS", time: "2026-11-30T16:59:00Z", price: 101, previous: 100,
                                 previousDate: "2026-11-27", fetched: "2026-11-30T17:00:00Z")
        XCTAssertEqual(try baseline("FAKEUS", usMonday, "2026-11-30T17:00:00Z"), .lastClose(100, session: "2026-11-27"))
        let ukClosed = try quote("FAKE.L", time: "2026-11-30T16:35:00Z", price: 210, previous: 200,
                                 previousDate: "2026-11-27", fetched: "2026-11-30T16:59:00Z")
        XCTAssertEqual(try baseline("FAKE.L", ukClosed, "2026-11-30T17:00:00Z"), .lastClose(200, session: "2026-11-27"),
                       "Monday's full move, not reset at 16:30")

        // Tue 1 Dec 09:00: T is Monday's New York close, 21:00 UK.
        XCTAssertEqual(try lastClose("2026-12-01T09:00:00Z"), try at("2026-11-30T21:00:00Z"))
        let usClosed = try quote("FAKEUS", time: "2026-11-30T21:00:00Z", price: 103, previous: 100,
                                 previousDate: "2026-11-27", fetched: "2026-12-01T08:59:00Z")
        XCTAssertEqual(try baseline("FAKEUS", usClosed, "2026-12-01T09:00:00Z"), .lastClose(103, session: "2026-11-30"))
        let ukTuesday = try quote("FAKE.L", time: "2026-12-01T08:59:00Z", price: 212, previous: 210,
                                  previousDate: "2026-11-30", fetched: "2026-12-01T09:00:00Z")
        XCTAssertEqual(try baseline("FAKE.L", ukTuesday, "2026-12-01T09:00:00Z"), .lastClose(210, session: "2026-11-30"))

        // Fri 27 Nov 09:00, after Thanksgiving: T is London's Thursday close.
        XCTAssertEqual(try lastClose("2026-11-27T09:00:00Z"), try at("2026-11-26T16:30:00Z"))
        let usWednesday = try quote("FAKEUS", time: "2026-11-25T21:00:00Z", price: 99, previous: 97,
                                    previousDate: "2026-11-24", fetched: "2026-11-26T12:00:00Z")
        XCTAssertEqual(try baseline("FAKEUS", usWednesday, "2026-11-27T09:00:00Z"), .lastClose(99, session: "2026-11-25"))
        let ukFriday = try quote("FAKE.L", time: "2026-11-27T08:59:00Z", price: 199, previous: 198,
                                 previousDate: "2026-11-26", fetched: "2026-11-27T09:00:00Z")
        XCTAssertEqual(try baseline("FAKE.L", ukFriday, "2026-11-27T09:00:00Z"), .lastClose(198, session: "2026-11-26"))

        // Fri 27 Nov 17:00: T is still Thursday 16:30.
        XCTAssertEqual(try lastClose("2026-11-27T17:00:00Z"), try at("2026-11-26T16:30:00Z"))
        let usFridayOpen = try quote("FAKEUS", time: "2026-11-27T16:59:00Z", price: 100, previous: 99,
                                     previousDate: "2026-11-25", fetched: "2026-11-27T17:00:00Z")
        XCTAssertEqual(try baseline("FAKEUS", usFridayOpen, "2026-11-27T17:00:00Z"), .lastClose(99, session: "2026-11-25"))
        let ukFridayClosed = try quote("FAKE.L", time: "2026-11-27T16:35:00Z", price: 200, previous: 198,
                                       previousDate: "2026-11-26", fetched: "2026-11-27T16:59:00Z")
        XCTAssertEqual(try baseline("FAKE.L", ukFridayClosed, "2026-11-27T17:00:00Z"), .lastClose(198, session: "2026-11-26"))
    }

    func testUKBankHolidayHalfDaysClockChangesAndWeekends() throws {
        // Summer bank holiday, Mon 31 Aug 2026: New York trades, London does not.
        XCTAssertEqual(try lastClose("2026-08-31T17:00:00Z"), try at("2026-08-28T20:00:00Z"))
        XCTAssertEqual(try lastClose("2026-09-01T07:00:00Z"), try at("2026-08-31T20:00:00Z"))
        let ukTuesday = try quote("FAKE.L", time: "2026-09-01T08:00:00Z", price: 101, previous: 100,
                                  previousDate: "2026-08-28", fetched: "2026-09-01T08:01:00Z")
        XCTAssertEqual(try baseline("FAKE.L", ukTuesday, "2026-09-01T08:01:00Z"), .lastClose(100, session: "2026-08-28"))

        // Christmas Eve 2026: London's half day ends 12:30, New York's early close 13:00 ET.
        let london = try XCTUnwrap(ExchangeSessionCalendar.london)
        let newYork = try XCTUnwrap(ExchangeSessionCalendar.newYork)
        XCTAssertEqual(london.session(on: "2026-12-24")?.close, try at("2026-12-24T12:30:00Z"))
        XCTAssertEqual(london.session(on: "2026-12-31")?.close, try at("2026-12-31T12:30:00Z"))
        XCTAssertEqual(london.session(on: "2028-12-22")?.close, try at("2028-12-22T12:30:00Z"))
        XCTAssertEqual(newYork.session(on: "2026-12-24")?.close, try at("2026-12-24T18:00:00Z"))
        XCTAssertNil(london.session(on: "2026-12-28"), "Boxing Day substitute")
        XCTAssertEqual(try lastClose("2026-12-24T17:00:00Z"), try at("2026-12-23T21:00:00Z"))
        XCTAssertEqual(try lastClose("2026-12-24T18:30:00Z"), try at("2026-12-24T18:00:00Z"))
        XCTAssertEqual(try lastClose("2026-12-31T21:30:00Z"), try at("2026-12-31T21:00:00Z"))
        let ukHalfDay = try quote("FAKE.L", time: "2026-12-24T12:35:00Z", price: 205, previous: 200,
                                  previousDate: "2026-12-23", fetched: "2026-12-24T13:00:00Z")
        XCTAssertEqual(try baseline("FAKE.L", ukHalfDay, "2026-12-24T15:00:00Z"), .lastClose(200, session: "2026-12-23"))
        XCTAssertEqual(try baseline("FAKE.L", ukHalfDay, "2026-12-24T18:30:00Z"), .lastClose(205, session: "2026-12-24"))

        // Only New York has changed its clocks (March) or only London (late October).
        XCTAssertEqual(try lastClose("2027-03-16T20:30:00Z"), try at("2027-03-16T20:00:00Z"))
        XCTAssertEqual(try lastClose("2027-03-16T19:30:00Z"), try at("2027-03-15T20:00:00Z"))
        XCTAssertEqual(try lastClose("2026-10-28T20:30:00Z"), try at("2026-10-28T20:00:00Z"))
        XCTAssertEqual(try lastClose("2026-11-04T20:30:00Z"), try at("2026-11-03T21:00:00Z"))
        let ukOctober = try quote("FAKE.L", time: "2026-10-28T16:35:00Z", price: 50, previous: 49,
                                  previousDate: "2026-10-27", fetched: "2026-10-28T16:40:00Z")
        XCTAssertEqual(try baseline("FAKE.L", ukOctober, "2026-10-28T19:59:00Z"), .lastClose(49, session: "2026-10-27"))
        XCTAssertEqual(try baseline("FAKE.L", ukOctober, "2026-10-28T20:00:00Z"), .lastClose(50, session: "2026-10-28"))

        // A weekend: Friday's closes.
        XCTAssertEqual(try lastClose("2026-12-05T12:00:00Z"), try at("2026-12-04T21:00:00Z"))
        XCTAssertEqual(try lastClose("2026-12-06T23:00:00Z"), try at("2026-12-04T21:00:00Z"))
        let usFriday = try quote("FAKEUS", time: "2026-12-04T21:00:00Z", price: 80, previous: 79,
                                 previousDate: "2026-12-03", fetched: "2026-12-04T21:05:00Z")
        XCTAssertEqual(try baseline("FAKEUS", usFriday, "2026-12-06T12:00:00Z"), .lastClose(80, session: "2026-12-04"))
    }

    func testUnknownBaselinesAndMarketsWithoutACalendar() throws {
        let now = "2026-11-30T09:13:00Z"
        // A previous close dated to the wrong session is not a baseline.
        let ukMonday = try quote("FAKE.L", time: "2026-11-30T09:12:00Z", price: 205, previous: 200,
                                 previousDate: "2026-11-26", fetched: now)
        XCTAssertEqual(try baseline("FAKE.L", ukMonday, now), .unknown)
        XCTAssertTrue(try baseline("FAKE.L", ukMonday, now).price.isNaN)
        // Undated (Twelve Data, FMP, a backfilled close), it counts when the quote
        // is from a session after the last closed one, and not otherwise.
        let undated = try quote("FAKE.L", time: "2026-11-30T09:12:00Z", price: 205, previous: 200,
                                previousDate: nil, fetched: now)
        XCTAssertEqual(try baseline("FAKE.L", undated, now), .lastClose(200, session: "2026-11-27"))
        let undatedOld = try quote("FAKE.L", time: "2026-11-26T15:00:00Z", price: 205, previous: 200,
                                   previousDate: nil, fetched: "2026-11-26T15:00:00Z")
        XCTAssertEqual(try baseline("FAKE.L", undatedOld, now), .unknown)
        // A price fetched just before Friday's early close is the latest price known
        // for Friday: the holding is valued at it, so its 1D reads 0, not unknown.
        let early = try quote("FAKEUS", time: "2026-11-27T17:55:00Z", price: 100, previous: 98,
                              previousDate: "2026-11-25", fetched: "2026-11-27T17:55:00Z")
        XCTAssertEqual(try baseline("FAKEUS", early, now), .lastClose(100, session: "2026-11-27"))
        // Neither calendar: the provider's previous close, as before.
        for (symbol, zone) in [("FAKE.TO", "America/Toronto"), ("FAKE.DE", "America/New_York"), ("GBPUSD=X", "Europe/London")] {
            var info = early
            info.exchangeTimezoneName = zone
            XCTAssertEqual(DayChangeBaseline.resolve(symbol: symbol, info: info, at: try at(now)), .providerPreviousClose(98))
        }
        // Beyond the calendars' years, and with no session facts (a Folync holding), likewise.
        XCTAssertNil(try lastClose("2029-01-03T12:00:00Z"))
        XCTAssertEqual(try baseline("FAKEUS", early, "2029-01-03T12:00:00Z"), .providerPreviousClose(98))
        var folync = TradingInfo()
        folync.currentPrice = 105
        folync.prevClosePrice = 101
        XCTAssertEqual(try baseline("FAKEUS", folync, now), .providerPreviousClose(101))
        // T comes from both calendars whatever the portfolio holds: on Thanksgiving
        // a US-only portfolio measures from Wednesday, and T is London's close.
        XCTAssertEqual(try lastClose("2026-11-26T17:00:00Z"), try at("2026-11-26T16:30:00Z"))
        let usWednesday = try quote("FAKEUS", time: "2026-11-25T21:00:00Z", price: 99, previous: 97,
                                    previousDate: "2026-11-24", fetched: "2026-11-25T21:10:00Z")
        XCTAssertEqual(try baseline("FAKEUS", usWednesday, "2026-11-26T17:00:00Z"), .lastClose(99, session: "2026-11-25"))
        XCTAssertNil(DayChangeBaseline.lastClose(at: try at(now), markets: [ExchangeSessionCalendar.newYork, nil]))
    }

    // MARK: - The surfaces that show a standalone 1D figure

    /// Mon 30 Nov 09:13 UK: a US share in pre-market and a London share trading.
    private func mondayMorningPortfolio() throws -> (us: RealTimeTrade, uk: RealTimeTrade, now: Date) {
        var us = try quote("FAKEUS", time: "2026-11-27T18:00:00Z", price: 100, previous: 98,
                           previousDate: "2026-11-25", fetched: "2026-11-28T10:00:00Z")
        us.marketState = "PRE"
        us.preMarketPrice = 100.5
        let uk = try quote("FAKE.L", time: "2026-11-30T09:12:00Z", price: 205, previous: 200,
                           previousDate: "2026-11-27", fetched: "2026-11-30T09:13:00Z")
        return (RealTimeTrade(trade: Trade(name: "FAKEUS", position: Position(unitSize: "10", positionAvgCost: "90",
                                                                             currency: "USD", costCurrency: "USD")),
                              realTimeInfo: us),
                RealTimeTrade(trade: Trade(name: "FAKE.L", position: Position(unitSize: "100", positionAvgCost: "150",
                                                                             currency: "GBP", costCurrency: "GBP")),
                              realTimeInfo: uk),
                try at("2026-11-30T09:13:00Z"))
    }

    private func service() -> (PortfolioCalculationService, CurrencyConverter) {
        let converter = CurrencyConverter(exchangeRates: ["USD": 1.0, "GBP": 0.8], refreshOnInit: false, loadHistoryOnInit: false)
        return (PortfolioCalculationService(currencyConverter: converter), converter)
    }

    // Good test: guards the fix for yesterday's move shown as today's (2026-11-30).
    /// The menu-bar title, the portfolio popover's Today, the Overview, the
    /// Holdings day columns and Today's movers all come from these figures.
    func testPortfolioAndHoldingDayFiguresUseTheLastClose() throws {
        let (us, uk, now) = try mondayMorningPortfolio()
        let (service, converter) = service()
        let usDay = service.calculatePositionProfitLoss(for: us, now: now)
        XCTAssertEqual(usDay.dayAmount, 5, accuracy: 1e-9, "pre-market 100.5 against Friday's 100, not Wednesday's 98")
        XCTAssertEqual(usDay.dayPercent, 0.5, accuracy: 1e-9)
        let ukDay = service.calculatePositionProfitLoss(for: uk, now: now)
        XCTAssertEqual(ukDay.dayAmount, 500, accuracy: 1e-9)
        XCTAssertEqual(ukDay.dayPercent, 2.5, accuracy: 1e-9)

        let summary = service.calculateDisplayPortfolioSummary(trades: [us, uk], preferredCurrency: "USD", now: now)
        let ukInDollars = converter.convert(amount: 500, from: "GBP", to: "USD")
        let previousInDollars = 1_000 + converter.convert(amount: 20_000, from: "GBP", to: "USD")
        XCTAssertEqual(summary.dayGain, 5 + ukInDollars, accuracy: 1e-6)
        XCTAssertEqual(summary.dayGainPct, (5 + ukInDollars) / previousInDollars * 100, accuracy: 1e-6)

        // Today is the summary's change, whatever the 24-hour graph says, and the
        // dotted line sits at the portfolio's value at the last close.
        let today = PortfolioMenuPerformanceResolver.resolve(
            summary: summary, range: .day, chartChange: PortfolioMenuRangeChange(value: 99, percent: 9))
        XCTAssertEqual(today?.value ?? .nan, summary.dayGain, accuracy: 1e-9)
        XCTAssertEqual(PortfolioMenuFigures.lastClose(summary: summary, range: .day) ?? .nan,
                       summary.totalValue - summary.dayGain, accuracy: 1e-6)
        let movers = PortfolioMenuMovers.movers(from: [us, uk]) { service.calculatePositionProfitLoss(for: $0, now: now).dayPercent }
        XCTAssertEqual(movers.map(\.symbol), ["FAKE.L", "FAKEUS"])
        XCTAssertEqual(movers.map(\.displayedPercent), [2.5, 0.5])
    }

    func testAnUnknownBaselineIsLeftOutAndFolyncFiguresAreUnchanged() throws {
        let (us, uk, now) = try mondayMorningPortfolio()
        uk.realTimeInfo.regularSession = RegularSessionQuote(
            regularMarketTime: try seconds("2026-11-30T09:12:00Z"), regularMarketPrice: 205, previousClose: 200,
            previousCloseDate: "2026-11-26", fetchedAt: try seconds("2026-11-30T09:13:00Z"))
        let (service, _) = service()
        XCTAssertTrue(service.calculatePositionProfitLoss(for: uk, now: now).dayAmount.isNaN)
        let summary = service.calculateDisplayPortfolioSummary(trades: [us, uk], preferredCurrency: "USD", now: now)
        XCTAssertEqual(summary.dayGain, 5, accuracy: 1e-9, "the unknown holding adds nothing to the day")

        // When no held position's baseline is known, the day is unknown, not zero,
        // and the menu-bar title still shows the total with "–".
        let alone = service.calculateDisplayPortfolioSummary(trades: [uk], preferredCurrency: "USD", now: now)
        XCTAssertTrue(alone.dayGain.isNaN)
        XCTAssertTrue(alone.dayGainPct.isNaN)
        XCTAssertGreaterThan(alone.totalValue, 0)
        XCTAssertNil(PortfolioMenuPerformanceResolver.resolve(summary: alone, range: .day, chartChange: nil))
        var settings = PortfolioMenuBarDisplaySettings()
        settings.currencyCode = "USD"
        settings.decimalPlaces = 0
        settings.dayGainFormat = .both
        XCTAssertEqual(PortfolioMenuBarTitleFormatter.title(totalValue: 25_625, dayGain: .nan, dayGainPercent: .nan,
                                                            settings: settings, locale: Locale(identifier: "en_US")),
                       "$25,625 – (–)")

        // A Folync holding carries no session facts: its previous close stands.
        us.realTimeInfo.regularSession = nil
        XCTAssertEqual(service.calculatePositionProfitLoss(for: us, now: now).dayAmount, 25, accuracy: 1e-9)
        XCTAssertEqual(us.dayChangeBaseline(at: now), 98)
    }

    // Good test: guards the fix for yesterday's move shown as today's (2026-11-30).
    func testTickerPopoverAndAlertsUseTheLastClose() throws {
        let (us, uk, now) = try mondayMorningPortfolio()
        let summary = MenuPriceChangeCalculator.rollingDaySummary(
            currentPrice: 100.5, previousClose: us.dayChangeBaseline(at: now), units: 10,
            historicalPrices: [], symbol: "FAKEUS")
        XCTAssertEqual(summary.change, 0.5, accuracy: 1e-9)
        XCTAssertEqual(summary.positionPnL, 5, accuracy: 1e-9)

        let metrics = MenuPopoverMetrics(exchangeName: "US Market", marketValue: 1_005, totalPnL: 105,
                                         totalPnLPercent: 11.7, dayPnL: 5, dayPnLPercent: 0.5,
                                         priceChange: 0.5, priceChangePercent: 0.5, units: 10,
                                         avgCost: 90, currency: "USD", updatedText: "Fixture",
                                         canEditUnits: false, dayFromLastClose: true)
        let page = try XCTUnwrap(PDFDocument(data: try renderPDF(
            MenuPriceChartView(symbol: "FAKEUS", currentPrice: 100.5, currency: "USD", metrics: metrics)))?.string)
        XCTAssertTrue(page.contains("1D P&L"), page)
        XCTAssertFalse(page.contains("24h P&L"), page)
        XCTAssertTrue(page.contains(MenuPopoverFormatter.percent(0.5)), page)

        // A % alert is measured from the same baseline, and waits when it is unknown.
        let check = try XCTUnwrap(PriceAlertService.PriceCheck(trade: us, at: now))
        XCTAssertEqual(check.previousPrice, 100)
        XCTAssertEqual(check.currentPrice, 100.5)
        let alert = PriceAlert(symbol: "FAKE.L", condition: .percentChange, threshold: 2)
        let ukCheck = try XCTUnwrap(PriceAlertService.PriceCheck(trade: uk, at: now))
        XCTAssertTrue(alert.conditionMet(currentPrice: ukCheck.currentPrice, previousPrice: 201, previousClose: ukCheck.previousPrice))
        uk.realTimeInfo.regularSession = nil
        uk.realTimeInfo.exchangeTimezoneName = "Europe/London"
        var unknown = try quote("FAKE.L", time: "2026-11-30T09:12:00Z", price: 205, previous: 200,
                                previousDate: "2026-11-26", fetched: "2026-11-30T09:13:00Z")
        unknown.exchangeTimezoneName = "Europe/London"
        uk.realTimeInfo = unknown
        let waiting = try XCTUnwrap(PriceAlertService.PriceCheck(trade: uk, at: now))
        XCTAssertTrue(waiting.previousPrice.isNaN)
        XCTAssertFalse(alert.conditionMet(currentPrice: waiting.currentPrice, previousPrice: 201, previousClose: waiting.previousPrice))
    }

    private func renderPDF(_ view: some View) throws -> Data {
        let pdf = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: pdf as CFMutableData))
        let renderer = ImageRenderer(content: view)
        renderer.render { size, draw in
            var page = CGRect(origin: .zero, size: size)
            guard let context = CGContext(consumer: consumer, mediaBox: &page, nil) else { return }
            context.beginPDFPage(nil)
            draw(context)
            context.endPDFPage()
            context.closePDF()
        }
        return pdf as Data
    }
}
