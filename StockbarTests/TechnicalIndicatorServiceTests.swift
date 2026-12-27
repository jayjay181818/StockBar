import XCTest
@testable import Stockbar

@MainActor
final class TechnicalIndicatorServiceTests: XCTestCase {

    // A property, not async setUp and tearDown: on a main-actor test class
    // those two hops cost about 0.2 s for every test.
    private var service: TechnicalIndicatorService { .shared }

    /// Eight daily closes. The expected values below were worked out separately from the app's code.
    private var bars: [OHLCDataPoint] {
        [100, 102, 101, 105, 103, 106, 108, 107].enumerated().map { makeBar(day: $0.offset, close: $0.element) }
    }

    private func assertSeries(
        _ series: [(Date, Double)], startsAt day: Int, equals expected: [Double],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(series.map(\.0), bars[day...].map(\.timestamp), file: file, line: line)
        guard series.count == expected.count else {
            return XCTFail("\(series.count) values, expected \(expected.count)", file: file, line: line)
        }
        for (value, wanted) in zip(series.map(\.1), expected) {
            XCTAssertEqual(value, wanted, accuracy: 1e-6, file: file, line: line)
        }
    }

    func testMovingAveragesOfKnownCloses() {
        assertSeries(
            service.calculateSMA(data: bars, period: 3), startsAt: 2,
            equals: [101, 102.6666667, 103, 104.6666667, 105.6666667, 107]
        )
        // Starts at the simple average, then moves half way to each new close.
        assertSeries(
            service.calculateEMA(data: bars, period: 3), startsAt: 2,
            equals: [101, 103, 103, 104.5, 106.25, 106.625]
        )
    }

    func testRSIOfKnownCloses() {
        assertSeries(
            service.calculateRSI(data: bars, period: 3), startsAt: 3,
            equals: [85.7142857, 60, 76.1194030, 82.9787234, 68.2713348]
        )
    }

    func testRSI_IsHundredForSteadyGainsWhateverThePriceScale() {
        let rising = (0..<30).map { makeBar(day: $0, close: 0.50 + Double($0) * 0.01) }
        let flat = (0..<30).map { makeBar(day: $0, close: 0.50) }

        XCTAssertEqual(service.calculateRSI(data: rising, period: 14).map(\.1), Array(repeating: 100, count: 16))
        XCTAssertEqual(service.calculateRSI(data: flat, period: 14).last?.1, 50)
    }

    func testMACDOfKnownCloses() {
        let macd = service.calculateMACD(data: bars, fastPeriod: 2, slowPeriod: 4, signalPeriod: 3)
        // The fast and slow averages must be taken from the same bar.
        assertSeries(
            macd.map { ($0.timestamp, $0.macdLine) }, startsAt: 5, equals: [1.2340741, 1.5206914, 0.9058305]
        )
        assertSeries(
            macd.map { ($0.timestamp, $0.signalLine) }, startsAt: 5, equals: [1.2409877, 1.3808395, 1.1433350]
        )
        assertSeries(
            macd.map { ($0.timestamp, $0.histogram) }, startsAt: 5, equals: [-0.0069136, 0.1398519, -0.2375045]
        )
    }

    func testBollingerBandsOfKnownCloses() {
        let bands = service.calculateBollingerBands(data: bars, period: 4, standardDeviations: 2)
        assertSeries(
            bands.map { ($0.timestamp, $0.middle) }, startsAt: 3, equals: [102, 102.75, 103.75, 105.5, 106]
        )
        assertSeries(
            bands.map { ($0.timestamp, $0.upper) }, startsAt: 3,
            equals: [105.7416574, 105.7080399, 107.5905729, 109.1055513, 109.7416574]
        )
        assertSeries(
            bands.map { ($0.timestamp, $0.lower) }, startsAt: 3,
            equals: [98.2583426, 99.7919601, 99.9094271, 101.8944487, 102.2583426]
        )
    }

    /// One bar short of what each indicator needs gives nothing, and does not crash.
    func testTooFewBarsGiveNoValues() {
        XCTAssertTrue(service.calculateSMA(data: bars, period: 9).isEmpty)
        XCTAssertTrue(service.calculateEMA(data: bars, period: 9).isEmpty)
        XCTAssertTrue(service.calculateRSI(data: bars, period: 8).isEmpty)
        XCTAssertTrue(service.calculateMACD(data: bars, fastPeriod: 2, slowPeriod: 6, signalPeriod: 3).isEmpty)
        XCTAssertTrue(service.calculateBollingerBands(data: bars, period: 9).isEmpty)
    }

    func testOBVIsUnavailableWhenEveryVolumeIsMissing() {
        let data = (0..<3).map { index in
            OHLCDataPoint(
                timestamp: Date(timeIntervalSince1970: Double(index)),
                open: 10,
                high: 11,
                low: 9,
                close: 10 + Double(index),
                volume: nil
            )
        }

        XCTAssertTrue(service.calculateOBV(data: data).isEmpty)
        XCTAssertTrue(service.calculateVolumeMA(data: data, period: 2).isEmpty)
    }

    private func makeBar(day: Int, close: Double) -> OHLCDataPoint {
        OHLCDataPoint(
            timestamp: Date(timeIntervalSince1970: 1_700_000_000 + Double(day) * 86_400),
            open: close, high: close, low: close, close: close, volume: 1000
        )
    }
}
