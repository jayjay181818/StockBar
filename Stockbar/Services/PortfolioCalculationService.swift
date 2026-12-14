//
//  PortfolioCalculationService.swift
//  Stockbar
//
//  Portfolio calculation service - handles all portfolio math
//  Extracted from DataModel for better separation of concerns
//

import Foundation

struct PortfolioMetrics: Sendable {
    let gains: Double
    let value: Double
    let currency: String
}

struct DisplayPortfolioSummary {
    let totalValue: Double
    let totalGain: Double
    let totalGainPct: Double
    let dayGain: Double
    let dayGainPct: Double
    let totalCost: Double
    let ownedPositionCount: Int
    /// Owned rows omitted from a local valuation because a price or rate is missing.
    let unvaluedPositionCount: Int
    var isIncomplete: Bool { unvaluedPositionCount > 0 || !totalValue.isFinite }
    var chartValue: Double { isIncomplete ? .nan : totalValue }
    var canRecordValue: Bool {
        !isIncomplete && totalValue > 0 && !currency.isEmpty
            && (ownedPositionCount > 0 || valuationSource == .brokerProvided || valuationSource == .folyncProvided)
    }

    var coverageNotice: String? {
        guard isIncomplete else { return nil }
        if unvaluedPositionCount == 0 { return "Portfolio value unavailable. Check prices and exchange rates." }
        let omitted = unvaluedPositionCount == 1 ? "1 holding" : "\(unvaluedPositionCount) holdings"
        return "Missing price or exchange rate for \(omitted). Figures cover only valued holdings. Chart history is paused."
    }
    let currency: String
    let valuationSource: PortfolioValuationSource
    /// Money paid into the account less money taken out, in `currency`, when
    /// the portfolio source reports it. Nil otherwise.
    let netDeposits: Double?

    init(
        totalValue: Double,
        totalGain: Double,
        totalGainPct: Double,
        dayGain: Double,
        dayGainPct: Double,
        totalCost: Double,
        ownedPositionCount: Int,
        currency: String,
        valuationSource: PortfolioValuationSource = .localCalculationFallback,
        netDeposits: Double? = nil,
        unvaluedPositionCount: Int = 0
    ) {
        self.totalValue = totalValue
        self.totalGain = totalGain
        self.totalGainPct = totalGainPct
        self.dayGain = dayGain
        self.dayGainPct = dayGainPct
        self.totalCost = totalCost
        self.ownedPositionCount = ownedPositionCount
        self.unvaluedPositionCount = unvaluedPositionCount
        self.currency = currency
        self.valuationSource = valuationSource
        self.netDeposits = netDeposits
    }

    /// The total P&L to show, measured against `basis` when the source reports
    /// net deposits, otherwise against the cost of the holdings.
    ///
    /// Against net deposits it is the whole account's value, cash included,
    /// less the money paid in: gains on shares already sold, dividends,
    /// interest and fees all count. Against cost it is the unrealised gain on
    /// the shares still held.
    func totalReturn(measuredAgainst basis: PortfolioGainBasis) -> PortfolioTotalReturn {
        if basis == .netDeposits, let netDeposits, netDeposits.isFinite, totalValue.isFinite {
            let gain = totalValue - netDeposits
            return PortfolioTotalReturn(
                gain: gain,
                // No percentage of nothing, or of more taken out than paid in.
                percent: netDeposits > 0 ? gain / netDeposits * 100 : .nan,
                basisAmount: netDeposits,
                isMeasuredAgainstNetDeposits: true
            )
        }
        return PortfolioTotalReturn(
            gain: totalGain,
            percent: totalGainPct,
            basisAmount: totalCost,
            isMeasuredAgainstNetDeposits: false
        )
    }
}

/// What the portfolio's total P&L is measured against (Settings → General).
enum PortfolioGainBasis: String, CaseIterable, Identifiable, Sendable {
    /// Money paid in less money taken out. Used where the portfolio source
    /// reports it (Folync); elsewhere P&L falls back to `holdingsCost`.
    case netDeposits
    /// What was paid for the shares still held.
    case holdingsCost

    static let userDefaultsKey = "portfolioGainBasis"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .netDeposits: "Net Deposits"
        case .holdingsCost: "Cost of Current Holdings"
        }
    }
}

/// The portfolio's total P&L as shown, and what it is measured against.
struct PortfolioTotalReturn: Equatable {
    let gain: Double
    let percent: Double
    /// The net deposits or the cost basis, whichever `gain` is measured against.
    let basisAmount: Double
    let isMeasuredAgainstNetDeposits: Bool

    var basisLabel: String { isMeasuredAgainstNetDeposits ? "Net Deposits" : "Cost Basis" }
}

/// What a portfolio's total is made of, for the Overview: net deposits,
/// unrealised and realised gains as the portfolio source gives them, and the
/// rest of the total as "Income, interest and fees".
///
/// Built only when the total and the three figures are known and in one
/// currency; nothing is converted. Every figure is held in whole minor units
/// (pennies), rounded as they are displayed, and the remainder takes the
/// rounding difference, so the four parts shown add up to the total shown.
struct PortfolioTotalComposition: Equatable {
    enum Kind: CaseIterable, Equatable {
        case netDeposits, unrealisedGains, realisedGains, incomeInterestAndFees

        var title: String {
            switch self {
            case .netDeposits: "Net deposits"
            case .unrealisedGains: "Unrealised gains"
            case .realisedGains: "Realised gains"
            case .incomeInterestAndFees: "Income, interest and fees"
            }
        }
    }

    struct Part: Equatable {
        let kind: Kind
        /// Whole minor units, as displayed.
        let minorUnits: Int64
        /// The source marks the figure partial; the remainder is partial when
        /// any figure it comes from is.
        var isPartial = false
        var amount: Double { PortfolioTotalComposition.amount(minorUnits) }
    }

    /// A figure and the currency the source gives it in. Either may be unknown.
    struct Figure: Equatable {
        let value: Double?
        let currency: String?
        var isPartial = false

        /// A Folync metric. One Folync marks unavailable is unknown.
        init(_ metric: FolyncFinancialMetric, currency fallbackCurrency: String? = nil) {
            value = metric.quality == .unavailable ? nil : metric.value
            currency = metric.currency ?? fallbackCurrency
            isPartial = metric.quality == .partial
        }

        init(value: Double?, currency: String?, isPartial: Bool = false) {
            self.value = value
            self.currency = currency
            self.isPartial = isPartial
        }
    }

    let currency: String
    let totalMinorUnits: Int64
    /// In `Kind.allCases` order.
    let parts: [Part]

    var total: Double { Self.amount(totalMinorUnits) }

    /// Every amount Stockbar displays has two decimals (`HoldingsCurrencyFormatter`).
    static let minorUnitsPerUnit = 100.0

    /// `value` in whole minor units, rounded exactly as `HoldingsCurrencyFormatter`
    /// rounds it for display: by a number formatter with the same settings, whose
    /// output is read back. (Scaling the double by 100 can round the other way at
    /// a half penny: 1.015 prints as 1.02.) Nil for a value that is not finite or too large.
    static func minorUnits(_ value: Double) -> Int64? {
        guard value.isFinite, abs(value) < 1e13 else { return nil }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        guard let text = formatter.string(from: NSNumber(value: value)),
              let digits = Int64(text.filter(\.isNumber)) else { return nil }
        return text.hasPrefix("-") ? -digits : digits
    }

    static func amount(_ minorUnits: Int64) -> Double {
        Double(minorUnits) / minorUnitsPerUnit
    }

    /// `value` as it is displayed: rounded to whole minor units.
    static func displayed(_ value: Double) -> Double {
        minorUnits(value).map(amount) ?? value
    }

    /// Nil unless all four figures are known and in `currency`.
    init?(currency: String, total: Figure, netDeposits: Figure, unrealised: Figure, realised: Figure) {
        let expected = currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !expected.isEmpty else { return nil }
        var units: [Int64] = []
        for figure in [total, netDeposits, unrealised, realised] {
            guard let figureCurrency = figure.currency?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                  figureCurrency == expected,
                  let value = figure.value,
                  let minor = Self.minorUnits(value) else { return nil }
            units.append(minor)
        }
        let (remainder, overflow) = units[0].subtractingReportingOverflow(units[1] + units[2] + units[3])
        guard !overflow else { return nil }
        self.currency = expected
        totalMinorUnits = units[0]
        let anyPartial = [total, netDeposits, unrealised, realised].contains { $0.isPartial }
        parts = [
            Part(kind: .netDeposits, minorUnits: units[1], isPartial: netDeposits.isPartial),
            Part(kind: .unrealisedGains, minorUnits: units[2], isPartial: unrealised.isPartial),
            Part(kind: .realisedGains, minorUnits: units[3], isPartial: realised.isPartial),
            Part(kind: .incomeInterestAndFees, minorUnits: remainder, isPartial: anyPartial)
        ]
    }

    /// The Overview's card, for a Folync portfolio only: the other sources give
    /// neither net deposits nor realised gains. `summary.netDeposits` is the
    /// figure "Measure P&L Against" uses; its currency is the history's.
    static func overview(
        summary: DisplayPortfolioSummary,
        snapshot: FolyncPortfolioSnapshot?,
        netDeposits: FolyncNetDeposits?
    ) -> PortfolioTotalComposition? {
        guard summary.valuationSource == .folyncProvided, let snapshot, let netDeposits else { return nil }
        return PortfolioTotalComposition(
            currency: summary.currency,
            // The total's currency falls back to the scope's, as the summary's does.
            total: Figure(snapshot.totalValue, currency: snapshot.scope.currency),
            netDeposits: Figure(value: summary.netDeposits, currency: netDeposits.currency),
            unrealised: Figure(snapshot.profitLoss.unrealized),
            realised: Figure(snapshot.profitLoss.realized)
        )
    }

    /// The share of the bar each part takes. A bar cannot draw a negative
    /// length, so parts that are zero or negative take none and the positive
    /// parts share the bar in proportion to each other.
    var barFractions: [Double] {
        let positive = parts.map { max($0.minorUnits, 0) }
        let sum = positive.reduce(0, +)
        guard sum > 0 else { return parts.map { _ in 0 } }
        return positive.map { Double($0) / Double(sum) }
    }

    /// True when some part has no segment because it is negative.
    var barShowsPositivePartsOnly: Bool { parts.contains { $0.minorUnits < 0 } }

    /// The total less net deposits, from the figures shown, so it matches the parts.
    var gainOnDeposits: Double { Self.amount(totalMinorUnits - parts[0].minorUnits) }
}

struct PositionProfitLossSummary: Equatable {
    let dayAmount: Double
    let dayPercent: Double
    let totalAmount: Double
    let totalPercent: Double
    let currency: String
}

/// Service responsible for portfolio value and gains calculations
@MainActor
class PortfolioCalculationService {
    private let currencyConverter: CurrencyConverter
    private let logger = Logger.shared
    
    init(currencyConverter: CurrencyConverter) {
        self.currencyConverter = currencyConverter
    }
    
    // MARK: - Portfolio Calculations
    
    /// Calculates the total net gains across all trades in the preferred currency
    func calculateNetGains(
        trades: [RealTimeTrade],
        preferredCurrency: String,
        brokerValuationSnapshot: Trading212BrokerValuationSnapshot? = nil
    ) -> (amount: Double, currency: String) {
        if let brokerValuationSnapshot,
           let brokerGain = brokerValuationSnapshot.totalUnrealizedProfitLoss,
           brokerGain.isFinite {
            let convertedGain = convertBrokerAmount(
                brokerGain,
                from: brokerValuationSnapshot.currency,
                to: preferredCurrency
            )
            logger.post(.debug, "Using Trading 212 broker-provided net gains in \(preferredCurrency)")
            return (convertedGain, preferredCurrency)
        }

        let summary = localSummary(trades: trades, preferredCurrency: preferredCurrency, dayAt: nil)
        return (summary.totalGain, preferredCurrency)
    }

    /// Calculates the total portfolio value (market value) in the preferred currency
    func calculateNetValue(
        trades: [RealTimeTrade],
        preferredCurrency: String,
        brokerValuationSnapshot: Trading212BrokerValuationSnapshot? = nil
    ) -> (amount: Double, currency: String) {
        if let brokerValuationSnapshot {
            let convertedValue = convertBrokerAmount(
                brokerValuationSnapshot.accountValue,
                from: brokerValuationSnapshot.currency,
                to: preferredCurrency
            )
            logger.post(.debug, "Using Trading 212 broker-provided account value in \(preferredCurrency)")
            return (convertedValue, preferredCurrency)
        }

        let summary = localSummary(trades: trades, preferredCurrency: preferredCurrency, dayAt: nil)
        return (summary.totalValue, preferredCurrency)
    }

    /// Calculates the menu bar portfolio summary using the same display-price semantics as symbol rows.
    /// The day figures are measured from each holding's last official close (`DayChangeBaseline`).
    func calculateDisplayPortfolioSummary(
        trades: [RealTimeTrade],
        preferredCurrency: String,
        brokerValuationSnapshot: Trading212BrokerValuationSnapshot? = nil,
        now: Date = Date()
    ) -> DisplayPortfolioSummary {
        if let brokerValuationSnapshot {
            return calculateBrokerProvidedPortfolioSummary(
                trades: trades,
                preferredCurrency: preferredCurrency,
                brokerValuationSnapshot: brokerValuationSnapshot,
                now: now
            )
        }

        return localSummary(trades: trades, preferredCurrency: preferredCurrency, dayAt: now)
    }

    /// Value and gain must use the same covered rows. Day baselines are only
    /// needed by display summaries, never by callers asking for a net amount.
    private func localSummary(
        trades: [RealTimeTrade], preferredCurrency: String, dayAt now: Date?
    ) -> DisplayPortfolioSummary {
        var value = 0.0
        var previous = 0.0
        var gain = 0.0
        var cost = 0.0
        var day = 0.0
        var valued = 0
        var missing = 0
        var missingCostRate = false

        for row in trades {
            let symbol = row.trade.name
            let units = row.trade.position.unitSize
            guard !row.trade.isWatchlistOnly, !SymbolMetadata.isBenchmarkSymbol(symbol),
                  units > 0, !symbol.isEmpty else { continue }
            let info = row.realTimeInfo
            let price = info.getCurrentDisplayPrice()
            guard units.isFinite, price.isFinite, price > 0, let currency = info.currency,
                  !currency.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                missing += 1
                continue
            }
            let rate = currencyConverter.convert(amount: 1, from: currency, to: preferredCurrency)
            let current = price * units * rate
            guard rate.isFinite, rate > 0, current.isFinite else {
                missing += 1
                continue
            }
            value += current
            valued += 1

            if let now {
                let close = row.dayChangeBaseline(at: now) * units * rate
                if close.isFinite, close > 0 {
                    previous += close
                    day += current - close
                }
            }
            let averageCost = row.trade.position.averageCost(
                for: symbol, inQuoteCurrency: currency, converter: currencyConverter
            )
            let basis = averageCost * units * rate
            if basis.isFinite, basis > 0 {
                cost += basis
                gain += current - basis
            } else if row.trade.position.positionAvgCost > 0 {
                missingCostRate = true
            }
        }
        let noValue = missing > 0 && valued == 0
        let noGain = noValue || missingCostRate
        let noDay = noValue || (valued > 0 && previous == 0)
        return DisplayPortfolioSummary(
            totalValue: noValue ? .nan : value,
            totalGain: noGain ? .nan : gain,
            totalGainPct: noGain ? .nan : cost > 0 ? gain / cost * 100 : 0,
            dayGain: noDay ? .nan : day,
            dayGainPct: noDay ? .nan : previous > 0 ? day / previous * 100 : 0,
            totalCost: noGain ? .nan : cost,
            ownedPositionCount: valued,
            currency: preferredCurrency,
            valuationSource: .localCalculationFallback,
            unvaluedPositionCount: missing
        )
    }

    /// Calculates per-position day and total P/L in the position display currency.
    func calculatePositionProfitLoss(
        for realTimeTrade: RealTimeTrade,
        brokerValuation: Trading212BrokerPositionValuation? = nil,
        now: Date = Date()
    ) -> PositionProfitLossSummary {
        let info = realTimeTrade.realTimeInfo
        let displayPrice = info.getCurrentDisplayPrice()
        let previousClose = realTimeTrade.dayChangeBaseline(at: now)
        let units = realTimeTrade.trade.position.unitSize
        let symbol = realTimeTrade.trade.name
        let averageCost = realTimeTrade.trade.position.averageCost(
            for: symbol, inQuoteCurrency: info.currency, converter: currencyConverter
        )
        // Amounts here are already in pounds for a pence-quoted holding, so a
        // cost entered in pence must not label them "GBX" before a quote arrives.
        let statedCurrency = info.currency
            ?? realTimeTrade.trade.position.currency
            ?? realTimeTrade.trade.position.costCurrency
            ?? ""
        let currency = CurrencyConverter.isPenceCurrency(statedCurrency) ? "GBP" : statedCurrency

        let dayAmount: Double
        let dayPercent: Double
        if displayPrice.isFinite,
           previousClose.isFinite,
           previousClose > 0,
           units > 0 {
            let dayDelta = displayPrice - previousClose
            dayAmount = dayDelta * units
            dayPercent = (dayDelta / previousClose) * 100.0
        } else {
            dayAmount = .nan
            dayPercent = .nan
        }

        let totalAmount: Double
        let totalPercent: Double
        if displayPrice.isFinite,
           averageCost.isFinite,
           averageCost > 0,
           units > 0 {
            let totalDelta = displayPrice - averageCost
            totalAmount = totalDelta * units
            totalPercent = (totalDelta / averageCost) * 100.0
        } else if let brokerValuation,
                  let brokerAmount = brokerValuation.brokerUnrealizedProfitLoss,
                  brokerAmount.isFinite {
            totalAmount = brokerAmount
            totalPercent = brokerValuation.totalGainPercent
        } else {
            totalAmount = .nan
            totalPercent = .nan
        }

        if let brokerValuation,
           let brokerAmount = brokerValuation.brokerUnrealizedProfitLoss,
           brokerAmount.isFinite {
            // The row carries one currency label, the broker's. The day amount
            // was worked out in the quote currency, so it is converted to match.
            let brokerCurrency = brokerValuation.currency
            let dayInBrokerCurrency = dayAmount.isFinite && !currency.isEmpty
                && currency.uppercased() != brokerCurrency.uppercased()
                ? currencyConverter.convert(amount: dayAmount, from: currency, to: brokerCurrency)
                : dayAmount
            return PositionProfitLossSummary(
                dayAmount: dayInBrokerCurrency,
                dayPercent: dayPercent,
                totalAmount: brokerAmount,
                totalPercent: brokerValuation.totalGainPercent,
                currency: brokerCurrency
            )
        }

        return PositionProfitLossSummary(
            dayAmount: dayAmount,
            dayPercent: dayPercent,
            totalAmount: totalAmount,
            totalPercent: totalPercent,
            currency: currency
        )
    }

    private func calculateBrokerProvidedPortfolioSummary(
        trades: [RealTimeTrade],
        preferredCurrency: String,
        brokerValuationSnapshot: Trading212BrokerValuationSnapshot,
        now: Date
    ) -> DisplayPortfolioSummary {
        let localSummary = calculateDisplayPortfolioSummary(
            trades: trades,
            preferredCurrency: preferredCurrency,
            brokerValuationSnapshot: nil,
            now: now
        )
        let totalValue = convertBrokerAmount(
            brokerValuationSnapshot.accountValue,
            from: brokerValuationSnapshot.currency,
            to: preferredCurrency
        )
        // An account valued from its summary alone has no holdings of Stockbar's to fall back
        // on: what the summary does not give (its investments' cost and gain) is not known,
        // never the local sum over no holdings or the account's value less a gain, which
        // would pass its cash off as a cost.
        let isAccountOnly = brokerValuationSnapshot.isAccountOnly
        let totalGainSource = brokerValuationSnapshot.totalUnrealizedProfitLoss
            ?? (isAccountOnly ? .nan : localSummary.totalGain)
        let totalGain = convertBrokerAmount(
            totalGainSource,
            from: brokerValuationSnapshot.totalUnrealizedProfitLoss == nil ? preferredCurrency : brokerValuationSnapshot.currency,
            to: preferredCurrency
        )
        let totalCostSource = brokerValuationSnapshot.totalCost
            ?? (brokerValuationSnapshot.investmentsValue.flatMap { investmentsValue in
                brokerValuationSnapshot.totalUnrealizedProfitLoss.map { investmentsValue - $0 }
            })
        let totalCost = totalCostSource.map {
            convertBrokerAmount($0, from: brokerValuationSnapshot.currency, to: preferredCurrency)
        } ?? (isAccountOnly ? .nan : max(totalValue - totalGain, 0))
        let totalGainPct: Double
        if let totalCostSource, totalCostSource > 0,
           let unrealized = brokerValuationSnapshot.totalUnrealizedProfitLoss {
            totalGainPct = (unrealized / totalCostSource) * 100.0
        } else if isAccountOnly, totalCostSource == nil || brokerValuationSnapshot.totalUnrealizedProfitLoss == nil {
            totalGainPct = .nan
        } else {
            totalGainPct = localSummary.totalGainPct
        }

        return DisplayPortfolioSummary(
            totalValue: totalValue,
            totalGain: totalGain,
            totalGainPct: totalGainPct,
            dayGain: localSummary.dayGain,
            dayGainPct: localSummary.dayGainPct,
            totalCost: totalCost,
            ownedPositionCount: localSummary.ownedPositionCount,
            currency: preferredCurrency,
            valuationSource: .brokerProvided
        )
    }
    
    /// Memory-efficient calculation of portfolio metrics
    func calculatePortfolioMetricsEfficiently(
        trades: [RealTimeTrade],
        preferredCurrency: String,
        memoryOptimizer: MemoryOptimizedDataModel?
    ) -> PortfolioMetrics {
        // The same single pass handles mixed quote currencies even in low-memory mode.
        let summary = localSummary(trades: trades, preferredCurrency: preferredCurrency, dayAt: nil)
        return PortfolioMetrics(gains: summary.totalGain, value: summary.totalValue, currency: preferredCurrency)
    }

    private func convertBrokerAmount(_ amount: Double, from sourceCurrency: String, to targetCurrency: String) -> Double {
        let normalizedSource = CurrencyConverter.isPenceCurrency(sourceCurrency) ? "GBP" : sourceCurrency.uppercased()
        let normalizedTarget = CurrencyConverter.isPenceCurrency(targetCurrency) ? "GBP" : targetCurrency.uppercased()
        // A pence amount is divided once here; relabelling it as pounds would overstate it 100 times.
        let sourceAmount = CurrencyConverter.isPenceCurrency(sourceCurrency) ? amount / 100.0 : amount
        let converted = normalizedSource == normalizedTarget
            ? sourceAmount
            : currencyConverter.convert(amount: sourceAmount, from: normalizedSource, to: normalizedTarget)
        return CurrencyConverter.isPenceCurrency(targetCurrency) ? converted * 100.0 : converted
    }
}
