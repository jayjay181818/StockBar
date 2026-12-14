//
//  RefreshService.swift
//  Stockbar
//
//  Service responsible for managing stock price refresh operations
//  Handles both batch and staggered refresh strategies
//

import Combine
import Foundation

/// Service managing stock price refresh operations
@MainActor
class RefreshService {
    // MARK: - Dependencies
    private let networkService: NetworkService
    private let cacheCoordinator: CacheCoordinator
    private let isConnected: @MainActor () -> Bool
    private weak var dataModel: DataModel?

    // MARK: - State
    private var refreshTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private var scheduler: RefreshPassScheduler!
    private var lastImmediateFireAt: Date?
    /// When connectivity was last lost; used to forgive failures caused by the outage.
    private var offlineSince: Date?

    /// Failures recorded this long before connectivity was reported lost are still
    /// attributed to the outage (path monitoring lags the first failed fetch).
    private static let outageAttributionGrace: TimeInterval = 120

    /// Floor between the immediate refreshes triggered by timer (re)starts.
    /// `startRefreshTimer` is called from reactive paths — an interval change or
    /// a connectivity flap — and firing on every one of those would hammer the
    /// providers.
    private static let immediateFireCooldown: TimeInterval = 30

    // MARK: - Configuration
    var refreshInterval: TimeInterval {
        didSet {
            if refreshTimer != nil {
                startRefreshTimer()
            }
        }
    }

    // MARK: - Initialization
    init(networkService: NetworkService,
         cacheCoordinator: CacheCoordinator,
         refreshInterval: TimeInterval = 300,
         isConnected: @escaping @MainActor () -> Bool = { ConnectivityMonitor.shared.isConnected }) {
        self.isConnected = isConnected
        self.networkService = networkService
        self.cacheCoordinator = cacheCoordinator
        self.refreshInterval = Self.clampedRefreshInterval(refreshInterval)
        self.scheduler = RefreshPassScheduler { [weak self] request in
            await self?.runRefreshPass(request) ?? .skipped
        }
        
        setupConnectivityMonitoring()
    }
    
    private func setupConnectivityMonitoring() {
        ObservationPublisher.values(ConnectivityMonitor.shared, \.isConnected)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] isConnected in
                guard let self = self else { return }
                if isConnected {
                    let outageStart = self.offlineSince
                    self.offlineSince = nil
                    Task { @MainActor in
                        // Failures caused by the outage must not keep symbols
                        // suspended for the full circuit-breaker timeout.
                        if let outageStart {
                            await self.clearNetworkCausedSuspensions(since: outageStart)
                        }
                        // If network returns, restart the timer (which also refreshes immediately)
                        if self.refreshTimer == nil {
                            self.startRefreshTimer()
                        }
                        await Logger.shared.info("🌐 Network restored: Resuming refresh operations")
                    }
                } else {
                    // Pause refresh timer when offline to save resources
                    if self.offlineSince == nil { self.offlineSince = Date() }
                    self.stopRefreshTimer()
                    Task { await Logger.shared.info("🌐 Network lost: Pausing refresh operations") }
                }
            }
            .store(in: &cancellables)
    }

    /// Un-suspends symbols whose recent failures happened during (or just before) an
    /// outage, and resets their backoff so the post-reconnect refresh retries them.
    private func clearNetworkCausedSuspensions(since outageStart: Date) async {
        guard let dataModel else { return }
        let cutoff = outageStart.addingTimeInterval(-Self.outageAttributionGrace)
        for symbol in Set(dataModel.realTimeTrades.map { $0.trade.name }.filter { !$0.isEmpty }) {
            guard let lastFailed = await cacheCoordinator.getLastFailedFetch(for: symbol),
                  lastFailed >= cutoff else { continue }
            await cacheCoordinator.clearSuspension(for: symbol)
            await Logger.shared.debug("Cleared outage-caused failures for \(symbol) after reconnect")
        }
    }

    func setDataModel(_ dataModel: DataModel) {
        self.dataModel = dataModel
    }

    // MARK: - Batch Refresh

    /// Performs a refresh of trades. When `limitedTo` is provided, only those
    /// symbols are evaluated and fetched. Otherwise the entire portfolio is
    /// considered.
    ///
    /// A request that arrives while a refresh is running is not dropped: it is
    /// queued and a follow-up pass runs once the current one finishes.
    ///
    /// - Parameters:
    ///   - limitedTo: Optional list of symbols to refresh immediately.
    ///   - force: User-initiated refresh. Skips the freshness check and retry
    ///     backoff (suspended symbols are still skipped unless explicitly targeted).
    @discardableResult
    func performRefreshAllTrades(limitedTo targetSymbols: [String]? = nil, force: Bool = false) async -> QuoteRefreshOutcome {
        let symbols = targetSymbols.flatMap { $0.isEmpty ? nil : Set($0.map { $0.uppercased() }) }
        return await scheduler.schedule(RefreshRequest(symbols: symbols, force: force))
    }

    /// Rebuild this index after any network wait. A symbol identifies a quote,
    /// never the account or local row that is allowed to receive it.
    private func eligibleRows(in model: DataModel, request: RefreshRequest) async -> [RealTimeTrade] {
        let skip: Set<String>
        if request.symbols == nil && !model.isFolyncPortfolioActive {
            skip = await model.trading212LinkedMarketRefreshPlan().skipSymbols
        } else {
            skip = []
        }
        let folync = model.isFolyncPortfolioActive
        let routeActive = FolyncSettingsStore.shared.load().isSupplementalRouteActive(.benchmarkMarketData)
        let sourceStatus = model.folyncSupplementalStatuses[.benchmarkMarketData]
        return model.realTimeTrades.filter { row in
            let symbol = DataModel.symbolKey(row.trade.name)
            guard !symbol.isEmpty, request.symbols?.contains(symbol) != false,
                  folync || !skip.contains(symbol) else { return false }
            return Self.canApplyMarketQuote(
                to: row, folyncActive: folync, benchmarkRouteActive: routeActive, benchmarkStatus: sourceStatus
            )
        }
    }

    // A local watchlist can share its symbol with a read-only Folync holding.
    static func canApplyMarketQuote(
        to row: RealTimeTrade, folyncActive: Bool, benchmarkRouteActive: Bool,
        benchmarkStatus: FolyncSupplementalSourceStatus?
    ) -> Bool {
        guard row.sourceIdentity == nil, !folyncActive || row.trade.isWatchlistOnly else { return false }
        return !benchmarkRouteActive || benchmarkStatus == .legacy
            || !SymbolMetadata.isBenchmarkSymbol(DataModel.symbolKey(row.trade.name))
    }

    private func runRefreshPass(_ request: RefreshRequest) async -> QuoteRefreshOutcome {
        guard let dataModel, !dataModel.isBackgroundWorkPausedForImport else { return .skipped }
        guard isConnected() else { return .offline }
        let now = Date()
        if !request.force, await cacheCoordinator.providerBackoffRemaining(at: now) != nil {
            return .cooldown
        }
        let candidates = await eligibleRows(in: dataModel, request: request)
        let candidateSymbols = Array(Set(candidates.map { DataModel.symbolKey($0.trade.name) }))
        guard !candidateSymbols.isEmpty else { return .skipped }

        await cacheCoordinator.setFreshnessInterval(Self.freshnessInterval(forRefreshInterval: refreshInterval))
        let due = await symbolsDue(among: candidateSymbols, rows: candidates, request: request, at: now)
        let finalSymbolsToRefresh = due.symbols
        guard !finalSymbolsToRefresh.isEmpty else { return due.cooldown ? .cooldown : .cached }
        guard !Task.isCancelled, !dataModel.isBackgroundWorkPausedForImport else { return .skipped }

        await Logger.shared.debug(
            "About to refresh \(finalSymbolsToRefresh.count) of \(candidateSymbols.count) targeted trades: \(finalSymbolsToRefresh)"
        )

        return await fetchAndApplyQuotes(finalSymbolsToRefresh, in: dataModel, request: request, startedAt: now)
    }

    private func fetchAndApplyQuotes(
        _ finalSymbolsToRefresh: [String],
        in dataModel: DataModel,
        request: RefreshRequest,
        startedAt now: Date
    ) async -> QuoteRefreshOutcome {
        do {
            let results = try await networkService.fetchBatchQuotes(for: finalSymbolsToRefresh)

            let rows = await eligibleRows(in: dataModel, request: request)
            let targets = Set(finalSymbolsToRefresh)
            let eligible = rows.filter { targets.contains(DataModel.symbolKey($0.trade.name)) }
            guard !eligible.isEmpty, !Task.isCancelled, !dataModel.isBackgroundWorkPausedForImport else {
                return .skipped
            }

            // Apply the entire pass before suspending, so views never see a half-updated list.
            let resultDict = Dictionary(firstValuesFor: results.map { ($0.symbol.uppercased(), $0) })
            let applied = applyQuotes(resultDict, to: eligible, in: dataModel, startedAt: now)
            dataModel.quoteRefreshStatus.record(
                attempted: applied.refreshed.count + applied.failures.count,
                failures: applied.failures.map(\.failure),
                at: now
            )
            let outcome = applied.outcome

            if applied.anySucceeded {
                dataModel.saveTradingInfo()
                let summary = dataModel.calculateDisplayPortfolioSummary(
                    preferredCurrency: dataModel.portfolioMenuBarDisplaySettings.currencyCode
                )
                if dataModel.canRecordPortfolioSample(summary) {
                    dataModel.historicalDataManager.recordLivePortfolioSample(
                        totalValue: summary.totalValue,
                        totalGains: summary.totalGain,
                        currency: summary.currency,
                        timestamp: now
                    )
                }
                dataModel.historicalDataManager.recordSnapshot(from: dataModel, observations: applied.observations)
            }

            await recordPassOutcome(applied, at: now)

            return outcome
        } catch is ProviderAccessError {
            return .skipped
        } catch is CancellationError {
            return .skipped
        } catch NetworkError.pythonInterpreterNotFound(let path) {
            // Nothing to retry and nobody to back off from: say so once and wait
            // for the environment to be set up.
            let isNew = dataModel.quoteRefreshStatus.recordSetupProblem(
                "Prices cannot be fetched: Python is not set up (Settings > Advanced > Python)",
                attempted: finalSymbolsToRefresh.count,
                at: now
            )
            if isNew {
                await Logger.shared.error("Quote refresh needs Python, which is missing at \(path)")
            }
            return .failed("Python is not set up. See Settings → Advanced → Python.")
        } catch {
            await Logger.shared.error("Batch refresh failed: \(error.localizedDescription)")
            dataModel.quoteRefreshStatus.record(
                attempted: finalSymbolsToRefresh.count,
                failures: Array(repeating: .network, count: finalSymbolsToRefresh.count),
                at: now
            )
            // The whole batch failed, so no symbol is to blame.
            if isConnected() {
                let wait = await cacheCoordinator.recordProviderFailure(at: now)
                await Logger.shared.warning("Quote provider back-off: next automatic refresh in \(Int(wait))s")
            }
            return .failed("The quote request failed.")
        }
    }

    /// What applying one pass's results to the holdings produced.
    private struct AppliedQuotes {
        /// Symbols whose quote was applied, in holdings order.
        var refreshed: [String] = []
        var observations: [PriceSnapshot] = []
        var failures: [(symbol: String, failure: QuoteFailure)] = []
        /// Failure messages, logged once the holdings are updated.
        var failureLog: [(isWarning: Bool, message: String)] = []

        var cachedCount = 0
        var anySucceeded: Bool { !refreshed.isEmpty }
        var outcome: QuoteRefreshOutcome {
            guard anySucceeded else {
                return .failed(failures.first?.failure.userDescription ?? "No prices were returned.")
            }
            if failures.isEmpty && cachedCount == refreshed.count { return .cached }
            return .completed(updated: refreshed.count - cachedCount, cached: cachedCount, failed: failures.count)
        }
    }

    /// Applies every result, with the price sample and alert check each one
    /// needs, without suspending. Each suspension lets SwiftUI redraw the views
    /// that observe the holdings, so waiting on the cache and the log between
    /// symbols redrew the main window once per symbol. The work that waits on
    /// other actors is in `recordPassOutcome`.
    private func applyQuotes(
        _ results: [String: StockFetchResult],
        to rows: [RealTimeTrade],
        in dataModel: DataModel,
        startedAt: Date
    ) -> AppliedQuotes {
        var applied = AppliedQuotes()
        var alertChecks: [PriceAlertService.PriceCheck] = []
        // Taken now: the pass's start time is before the script fetched anything.
        let receivedAt = Date()
        var seen: Set<String> = []
        for holding in rows {
            let symbol = DataModel.symbolKey(holding.trade.name)
            let first = seen.insert(symbol).inserted
            guard let result = results[symbol] else {
                guard first else { continue }
                applied.failures.append((symbol, .noData))
                applied.failureLog.append((true, "No result returned for symbol \(symbol), treating as failure."))
                continue
            }
            guard holding.updateWithResult(result, retainOnFailure: true) else {
                guard first else { continue }
                let failure = result.failure ?? .noData
                applied.failures.append((symbol, failure))
                applied.failureLog.append((false, "Quote for \(symbol) failed (\(failure.rawValue)), retaining old data"))
                continue
            }

            // All eligible rows get the price. History, alerts and breaker state are per ticker.
            guard first else { continue }
            applied.refreshed.append(symbol)
            if let fetched = result.fetchedAt, fetched > 0, fetched < startedAt.timeIntervalSince1970 {
                applied.cachedCount += 1
            }
            let info = holding.realTimeInfo
            let price = info.getCurrentDisplayPrice()
            if let sampleTime = result.historySampleDate(now: receivedAt) {
                applied.observations.append(PriceSnapshot(
                    timestamp: sampleTime, price: price, previousClose: info.prevClosePrice, volume: nil, symbol: symbol
                ))
                dataModel.historicalDataManager.recordLivePriceSample(
                    symbol: symbol, price: price, previousClose: info.prevClosePrice, timestamp: sampleTime
                )
            }
            if let check = PriceAlertService.PriceCheck(trade: holding, at: receivedAt) {
                alertChecks.append(check)
            }
        }
        // One batch, so the alert service saves its last checked prices once
        // per pass rather than once per alerted symbol.
        PriceAlertService.shared.checkAlerts(alertChecks)
        return applied
    }

    /// The pass's cache bookkeeping and log lines, once the holdings are updated.
    private func recordPassOutcome(_ applied: AppliedQuotes, at now: Date) async {
        let classification = Self.classifyFailures(applied.failures.map(\.failure), anySucceeded: applied.anySucceeded)
        let online = isConnected()
        let failures = online && classification.countsAgainstSymbols
            ? applied.failures.filter { applied.anySucceeded || !$0.failure.isProviderWide }.map(\.symbol) : []
        await cacheCoordinator.recordBatch(successful: applied.refreshed, failed: failures, at: now)
        if applied.anySucceeded {
            await cacheCoordinator.recordProviderSuccess()
        } else if online && classification.providerFailed {
            let wait = await cacheCoordinator.recordProviderFailure(at: now)
            await Logger.shared.warning("Quote provider back-off: next automatic refresh in \(Int(wait))s")
        }
        for entry in applied.failureLog {
            if entry.isWarning {
                await Logger.shared.warning(entry.message)
            } else {
                await Logger.shared.debug(entry.message)
            }
        }
    }

    /// The candidates this pass should fetch: quotes older than the user's "Main
    /// Refresh Interval" (longer while the exchange is shut), plus failed symbols whose
    /// back-off has run out. A forced pass takes everything except suspended symbols
    /// the user did not name.
    private func symbolsDue(among candidates: [String], rows: [RealTimeTrade], request: RefreshRequest,
                            at now: Date) async -> (symbols: [String], cooldown: Bool) {
        var due: [String] = []
        var cooldown = false
        let quotes = Dictionary(firstValuesFor: rows.map { (DataModel.symbolKey($0.trade.name), $0.realTimeInfo) })
        for symbol in candidates {
            if request.force {
                let explicitlyTargeted = request.symbols?.contains(symbol.uppercased()) ?? false
                let suspended = await cacheCoordinator.isSuspended(symbol: symbol, at: now)
                if explicitlyTargeted || !suspended { due.append(symbol) } else { cooldown = true }
                continue
            }
            let info = quotes[symbol]
            let listing = info?.regularSession?.providerSymbol ?? symbol
            let freshness = Self.freshnessInterval(forRefreshInterval: refreshInterval, symbol: listing, at: now,
                                                   overnight: info?.overnight)
            let refresh = await cacheCoordinator.shouldRefresh(symbol: symbol, at: now, freshnessInterval: freshness)
            let retry = await cacheCoordinator.shouldRetry(symbol: symbol, at: now)
            if refresh || retry {
                due.append(symbol)
            } else if await cacheCoordinator.getLastFailedFetch(for: symbol) != nil {
                cooldown = true
            }
        }
        return (due, cooldown)
    }

    /// Whole-pass failures share a provider pause rather than suspending every symbol.
    nonisolated static func classifyFailures(
        _ failures: [QuoteFailure],
        anySucceeded: Bool
    ) -> (providerFailed: Bool, countsAgainstSymbols: Bool) {
        guard !failures.isEmpty else { return (false, false) }
        if anySucceeded { return (false, true) }
        let wholePassFailed = failures.count > 1
        let providerFailed = wholePassFailed || failures.contains(where: \.isProviderWide)
        return (providerFailed, !wholePassFailed)
    }

    /// The supported range of the "Main Refresh Interval". A stored or imported value
    /// outside it (zero, negative, a boolean) would otherwise reach `Timer` directly
    /// and refresh many times a second.
    nonisolated static let refreshIntervalRange: ClosedRange<TimeInterval> = 60...3_600
    nonisolated static let defaultRefreshInterval: TimeInterval = 300

    nonisolated static func clampedRefreshInterval(_ interval: TimeInterval?) -> TimeInterval {
        guard let interval, interval.isFinite, interval > 1 else { return defaultRefreshInterval }
        return min(max(interval, refreshIntervalRange.lowerBound), refreshIntervalRange.upperBound)
    }

    nonisolated static func freshnessInterval(forRefreshInterval interval: TimeInterval) -> TimeInterval {
        guard interval.isFinite, interval > 0 else { return 300 }
        return max(30, interval * 0.9)
    }

    /// How long a quote stays fresh while its exchange is shut.
    nonisolated static let closedMarketFreshness: TimeInterval = 1_800

    /// A current, timestamped observation establishes overnight coverage for this symbol.
    nonisolated static func freshnessInterval(
        forRefreshInterval interval: TimeInterval,
        symbol: String,
        at now: Date,
        overnight: OvernightEvidence? = nil
    ) -> TimeInterval {
        let base = freshnessInterval(forRefreshInterval: interval)
        if let overnight, USOvernightSession.isUSEquityCandidate(symbol.uppercased()),
           overnight.hasRecentObservation(at: now) { return base }
        guard let closed = isExchangeClosed(for: symbol, at: now), closed else { return base }
        return max(base, closedMarketFreshness)
    }

    /// Whether the symbol's exchange is outside its extended trading day, or nil when
    /// the exchange is not one whose hours are known (other suffixes, crypto, FX, futures).
    nonisolated static func isExchangeClosed(for symbol: String, at now: Date) -> Bool? {
        let upper = symbol.uppercased()
        let isUK = SymbolMetadata.isUKSymbol(upper)
        if USOvernightSession.isUSEquityCandidate(upper), let state = USOvernightSession.ordinaryState(at: now) {
            return state == "CLOSED"
        }
        let isPlainUSTicker = !upper.contains(".") && !upper.contains("-") && !upper.contains("=")
        guard isUK || isPlainUSTicker,
              let timeZone = TimeZone(identifier: SymbolMetadata.defaultTimezone(for: upper)) else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        if calendar.isDateInWeekend(now) { return true }

        let parts = calendar.dateComponents([.hour, .minute], from: now)
        let minutes = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        // London 07:00–18:00 covers the auctions; New York 04:00–20:00 covers pre- and post-market.
        let open = isUK ? 7 * 60 : 4 * 60
        let close = isUK ? 18 * 60 : 20 * 60
        return minutes < open || minutes >= close
    }

    // MARK: - Refresh Timer

    /// Starts the refresh timer (Batch Refresh)
    func startRefreshTimer() {
        stopRefreshTimer()
        // A settings import pauses refresh until Stockbar relaunches.
        guard dataModel?.isBackgroundWorkPausedForImport != true else { return }

        let interval = Self.clampedRefreshInterval(refreshInterval)
        refreshTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            Task { @MainActor in
                await self.performRefreshAllTrades()
            }
        }

        refreshTimer?.tolerance = 5.0

        // Fire immediately to start, but not if we just did — see cooldown note.
        let now = Date()
        if let last = lastImmediateFireAt,
           now.timeIntervalSince(last) < Self.immediateFireCooldown {
            Task {
                await Logger.shared.debug(
                    "Refresh timer restarted within cooldown, skipping immediate fire"
                )
            }
            return
        }
        lastImmediateFireAt = now
        refreshTimer?.fire()
    }

    /// Stops the refresh timer
    func stopRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }
    
    // Legacy support / Staggered refresh placeholders if needed
    // For now, we unify on batch refresh per the optimization plan
}

/// The result of this request, independent of the last global diagnostic.
enum QuoteRefreshOutcome: Equatable, Sendable {
    case offline, queued, cached, cooldown, skipped
    case completed(updated: Int, cached: Int, failed: Int)
    case failed(String)

    var message: String {
        switch self {
        case .offline: "Offline. Prices were not refreshed."
        case .queued: "A price refresh is queued."
        case .cached: "Using cached prices."
        case .cooldown: "Price updates are waiting for the retry interval."
        case .skipped: "No eligible prices to refresh."
        case let .completed(updated, cached, failed):
            "Prices updated \(updated) · cached \(cached) · failed \(failed)."
        case let .failed(reason): "Price refresh failed. \(reason)"
        }
    }
}

/// One requested refresh pass. `symbols == nil` means the whole portfolio.
struct RefreshRequest: Equatable, Sendable {
    var symbols: Set<String>?
    var force: Bool
}

/// Pending refresh requests that arrived while a pass was running. Requests with
/// the same `force` merge (a whole-portfolio request absorbs targeted ones);
/// forced requests are served first.
struct RefreshRequestQueue: Sendable {
    private(set) var pending: [RefreshRequest] = []

    var isEmpty: Bool { pending.isEmpty }

    mutating func enqueue(_ request: RefreshRequest) {
        guard let index = pending.firstIndex(where: { $0.force == request.force }) else {
            pending.append(request)
            return
        }
        if let existing = pending[index].symbols, let incoming = request.symbols {
            pending[index].symbols = existing.union(incoming)
        } else {
            pending[index].symbols = nil
        }
    }

    mutating func dequeue() -> RefreshRequest? {
        guard !pending.isEmpty else { return nil }
        let index = pending.firstIndex(where: \.force) ?? 0
        return pending.remove(at: index)
    }
}

/// Serialises refresh passes. A request made during a running pass is queued and
/// served by a follow-up pass instead of being dropped.
@MainActor
final class RefreshPassScheduler {
    private var queue = RefreshRequestQueue()
    private(set) var isRunning = false
    private let runPass: (RefreshRequest) async -> QuoteRefreshOutcome

    init(runPass: @escaping (RefreshRequest) async -> QuoteRefreshOutcome) {
        self.runPass = runPass
    }

    @discardableResult
    func schedule(_ request: RefreshRequest) async -> QuoteRefreshOutcome {
        if isRunning {
            queue.enqueue(request)
            return .queued
        }
        isRunning = true
        defer { isRunning = false }
        let outcome = await runPass(request)
        while let next = queue.dequeue() { _ = await runPass(next) }
        return outcome
    }
}

struct BrokerLinkedMarketRefreshPlan {
    let skipSymbols: Set<String>
    let extendedSessionSymbols: Set<String>

    static let empty = BrokerLinkedMarketRefreshPlan(skipSymbols: [], extendedSessionSymbols: [])
}

enum BrokerLinkedMarketDataRefreshPolicy {
    static func shouldSkipMarketRefresh(
        symbol: String,
        tradingInfo: TradingInfo?,
        now: Date = Date()
    ) -> Bool {
        if USOvernightSession.isUSEquityCandidate(symbol.uppercased()),
           USOvernightSession.ordinaryState(at: now) == "CLOSED" {
            return tradingInfo?.overnight?.hasRecentObservation(at: now) != true
        }
        let knownState = normalizedState(tradingInfo?.marketState)
        let inferredState = normalizedState(inferredMarketState(for: symbol, at: now))
        return !isExtendedMarketState(knownState) && !isExtendedMarketState(inferredState)
    }

    static func inferredMarketState(for symbol: String, at date: Date = Date()) -> String? {
        if USOvernightSession.isUSEquityCandidate(symbol.uppercased()), let state = USOvernightSession.ordinaryState(at: date) {
            return state
        }
        let timeZone = TimeZone(identifier: SymbolMetadata.defaultTimezone(for: symbol)) ?? TimeZone.current
        let components = Calendar(identifier: .gregorian).dateComponents(in: timeZone, from: date)
        let hour = components.hour ?? 12
        let minute = components.minute ?? 0
        let weekday = components.weekday ?? 1

        guard weekday != 1, weekday != 7 else {
            return "CLOSED"
        }

        if SymbolMetadata.isUKSymbol(symbol) {
            if hour >= 7 && hour < 8 {
                return "PRE"
            }
            if hour >= 8 && (hour < 16 || (hour == 16 && minute < 30)) {
                return "REGULAR"
            }
            if (hour == 16 && minute >= 30) || (hour == 17 && minute < 30) {
                return "POST"
            }
            return "CLOSED"
        }

        if hour >= 4 && (hour < 9 || (hour == 9 && minute < 30)) {
            return "PRE"
        }
        if (hour == 9 && minute >= 30) || (hour >= 10 && hour < 16) {
            return "REGULAR"
        }
        if hour >= 16 && hour < 20 {
            return "POST"
        }
        return "CLOSED"
    }

    private static func normalizedState(_ state: String?) -> String? {
        state?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    private static func isExtendedMarketState(_ state: String?) -> Bool {
        state == "PRE" || state == "POST"
    }
}
