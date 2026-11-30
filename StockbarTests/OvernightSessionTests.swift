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
