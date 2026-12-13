import Foundation

struct TradingSessionCoverage: Equatable, Sendable {
    let observedSessions: Int
    let expectedSessions: Int

    var percentage: Double? {
        guard expectedSessions > 0 else { return nil }
        return Double(observedSessions) / Double(expectedSessions) * 100
    }
}

struct TradingSessionAnalysis: Equatable, Sendable {
    /// One entry for each adjacent pair of observed trading sessions.
    let consecutiveIntervals: [Bool]
    let coverage: TradingSessionCoverage
}

enum TradingSessionStatistics {
    /// True when at least one of the bundled portfolio markets is open. Outside
    /// their published years, weekday continuity is the explicit fallback.
    static func isPortfolioSession(
        _ date: Date,
        calendar: Calendar,
        marketCalendars: [ExchangeSessionCalendar?] = [.newYork, .london]
    ) -> Bool {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let sessionDateKey = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
        let calendars = marketCalendars.compactMap { $0 }
        let knownSessions: [Bool] = calendars.compactMap { market -> Bool? in
            market.isTradingDay(sessionDateKey)
        }
        if !knownSessions.isEmpty { return knownSessions.contains(true) }
        return isWeekdaySession(date, calendar: calendar)
    }

    static func isWeekdaySession(_ date: Date, calendar: Calendar) -> Bool {
        !calendar.isDateInWeekend(date)
    }

    /// Reports observed closes against expected sessions and marks intervals
    /// usable as one-day returns only when no expected session is missing.
    static func analyze(
        dates: [Date],
        calendar: Calendar,
        isTradingDay: (Date) -> Bool
    ) -> TradingSessionAnalysis {
        let uniqueDays = Array(Set(dates.map(calendar.startOfDay))).sorted()
        let sessions = uniqueDays.map(isTradingDay)
        let observedCount = sessions.filter { $0 }.count
        var expectedCount = observedCount
        var consecutiveIntervals: [Bool] = []
        for index in uniqueDays.indices.dropFirst() {
            let previous = uniqueDays[index - 1]
            let current = uniqueDays[index]
            var consecutive = sessions[index - 1] && sessions[index]
            var day = previous
            while let next = calendar.date(byAdding: .day, value: 1, to: day), next > day, next < current {
                if isTradingDay(next) {
                    expectedCount += 1
                    consecutive = false
                }
                day = next
            }
            consecutiveIntervals.append(consecutive)
        }

        return TradingSessionAnalysis(
            consecutiveIntervals: consecutiveIntervals,
            coverage: TradingSessionCoverage(observedSessions: observedCount, expectedSessions: expectedCount)
        )
    }
}

/// Statistics of a series of daily returns (decimals: 0.01 is 1%).
/// The one place the chart's portfolio and per-holding figures are worked out,
/// so the two cannot drift apart.
struct ReturnStatistics: Equatable, Sendable {
    static let tradingDaysPerYear = 252.0

    /// Standard deviation of the daily returns, in percent (population form).
    let volatility: Double
    /// Annualised, over the same risk-free rate as the Risk page. Nil when the returns do not vary.
    let sharpeRatio: Double?
    /// In percent. Nil with fewer than two returns.
    let annualizedVolatility: Double?
    /// The loss, in percent, that 95% of days stayed within. Nil with no returns.
    let valueAtRisk: Double?
    /// Share of days with a gain, in percent. Nil with no returns.
    let winRate: Double?

    /// Historical VaR as a nonnegative loss fraction. Positive lower-tail returns
    /// are gains, so they contribute zero loss, matching the Risk page.
    static func historicalLossPercentile(returns: [Double], confidenceLevel: Double) -> Double? {
        let finiteReturns = returns.filter(\.isFinite)
        guard !finiteReturns.isEmpty, confidenceLevel > 0, confidenceLevel < 1 else { return nil }
        let sortedReturns = finiteReturns.sorted()
        let index = min(max(Int(Double(sortedReturns.count) * (1 - confidenceLevel)), 0), sortedReturns.count - 1)
        return max(0, -sortedReturns[index])
    }

    init(dailyReturns: [Double], annualRiskFreeRate: Double = RiskMetricsService.annualRiskFreeRate) {
        let count = Double(dailyReturns.count)
        let mean = dailyReturns.isEmpty ? 0 : dailyReturns.reduce(0, +) / count
        let variance = dailyReturns.isEmpty ? 0 : dailyReturns.map { pow($0 - mean, 2) }.reduce(0, +) / count
        volatility = sqrt(variance) * 100

        let dailyRiskFreeRate = annualRiskFreeRate / Self.tradingDaysPerYear
        sharpeRatio = variance > 0
            ? (mean - dailyRiskFreeRate) / sqrt(variance) * sqrt(Self.tradingDaysPerYear)
            : nil
        annualizedVolatility = dailyReturns.count >= 2 ? volatility * sqrt(Self.tradingDaysPerYear) : nil

        valueAtRisk = Self.historicalLossPercentile(returns: dailyReturns, confidenceLevel: 0.95).map { $0 * 100 }
        winRate = dailyReturns.isEmpty ? nil : Double(dailyReturns.filter { $0 > 0 }.count) / count * 100
    }
}
