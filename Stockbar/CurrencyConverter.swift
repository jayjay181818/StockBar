import Combine
import Foundation
import Observation

// Structure to store historical rate data
public struct CurrencyRateSnapshot: Codable, Sendable {
    let timestamp: Date
    let rates: [String: Double]
    let baseCurrency: String
}

@Observable
public final class CurrencyConverter: @unchecked Sendable {
    public static let shared = CurrencyConverter()

    public var exchangeRates: [String: Double] = [:] {
        didSet { storeRateState() }
    }
    public var lastRefreshTime: Date = Date.distantPast
    public var lastRefreshSuccess: Bool = false
    private(set) var sourceStatus: FolyncSupplementalSourceStatus = .legacy {
        didSet { storeRateState() }
    }

    /// `convert` runs on background calculation tasks while the main thread
    /// replaces the rates, so it reads this lock-protected copy instead of the
    /// published dictionary (a data race otherwise).
    private let rateStateLock = NSLock()
    @ObservationIgnored private var lockedRates: [String: Double] = [:]
    @ObservationIgnored private var lockedSourceStatus: FolyncSupplementalSourceStatus = .legacy
    @ObservationIgnored private var periodicRefreshTimer: Timer?
    /// One-shot retry after a failed fetch, so rates recover soon after the
    /// network returns instead of waiting for the next hourly refresh.
    @ObservationIgnored private var failedRefreshRetryTimer: Timer?
    /// Just past `refreshCooldown`, so the retry is not throttled.
    static let failedRefreshRetryDelay: TimeInterval = 305
    var hasPendingFailedRefreshRetry: Bool { failedRefreshRetryTimer != nil }

    /// Rates older than this are labelled stale rather than live.
    static let staleRateAge: TimeInterval = 24 * 3_600

    private func storeRateState() {
        rateStateLock.lock()
        lockedRates = exchangeRates
        lockedSourceStatus = sourceStatus
        rateStateLock.unlock()
    }

    private func rateState() -> (rates: [String: Double], status: FolyncSupplementalSourceStatus) {
        rateStateLock.lock()
        defer { rateStateLock.unlock() }
        return (lockedRates, lockedSourceStatus)
    }

    /// True when the last successful fetch is older than `staleRateAge`.
    public func ratesAreStale(now: Date = Date()) -> Bool {
        lastRefreshTime != .distantPast && now.timeIntervalSince(lastRefreshTime) > Self.staleRateAge
    }

    /// True once any conversion has had to fall back to the hard-coded
    /// approximate rates below. Surfaced in the UI so a portfolio total computed
    /// from stale constants is never presented as if it were a live figure.
    public private(set) var isUsingFallbackRates: Bool = false
    private let baseURL = "https://api.exchangerate-api.com/v4/latest/USD"
    private let refreshCooldown: TimeInterval = 300 // 5 minutes minimum between refreshes
    /// Throttle marker for refresh attempts. Kept separate from
    /// `lastRefreshTime`, which must only describe when the rates in use were
    /// actually obtained — a failed attempt must not read as "Just now".
    @ObservationIgnored private var lastRefreshAttemptTime: Date = .distantPast
    private let supplementalRouter: any FolyncSupplementalFXRouting
    private let legacyRefreshObserver: (@Sendable () -> Void)?
    private let defaults: UserDefaults
    private let providerPolicy: StockbarProviderAccessPolicy
    private struct RateBaseline {
        let rates: [String: Double]
        let refreshTime: Date
        let success: Bool
        let outcome: RefreshOutcome
    }

    enum RefreshOutcome: Equatable {
        case pending
        case checked(Date)
        case failed(Date, String)
    }

    private(set) var refreshOutcome: RefreshOutcome = .pending
    private(set) var isRefreshing = false
    @ObservationIgnored private var folyncOverlayBaseline: RateBaseline?
    
    // Currency history tracking (keep last 30 days)
    @ObservationIgnored private var rateHistory: [CurrencyRateSnapshot] = []
    /// Only the newest saved rates are ever read back (as a fallback when a
    /// live fetch fails). Thirty days of them was 145 KB of preferences.
    private let maxHistorySnapshots = 10
    private let significantChangeThreshold: Double = 0.02 // 2% change threshold for alerts
    
    // Alert tracking to prevent spam
    @ObservationIgnored private var lastAlertTimestamps: [String: Date] = [:] // currency pair -> last alert time
    private let alertCooldown: TimeInterval = 3600 // 1 hour between alerts for same pair

    public init(
        exchangeRates: [String: Double] = [:],
        refreshOnInit: Bool = true,
        loadHistoryOnInit: Bool = true,
        defaults: UserDefaults = StockbarRuntimeStorage.userDefaults
    ) {
        self.exchangeRates = exchangeRates
        self.supplementalRouter = FolyncSupplementalCoordinator.shared
        self.legacyRefreshObserver = nil
        self.defaults = defaults
        self.providerPolicy = .current
        finishInitialization(
            exchangeRates: exchangeRates,
            refreshOnInit: refreshOnInit,
            loadHistoryOnInit: loadHistoryOnInit
        )
    }

    init(
        exchangeRates: [String: Double] = [:],
        refreshOnInit: Bool = true,
        loadHistoryOnInit: Bool = true,
        supplementalRouter: any FolyncSupplementalFXRouting,
        legacyRefreshObserver: (@Sendable () -> Void)? = nil,
        defaults: UserDefaults = StockbarRuntimeStorage.userDefaults,
        providerPolicy: StockbarProviderAccessPolicy = .current
    ) {
        self.exchangeRates = exchangeRates
        self.supplementalRouter = supplementalRouter
        self.legacyRefreshObserver = legacyRefreshObserver
        self.defaults = defaults
        self.providerPolicy = providerPolicy
        finishInitialization(
            exchangeRates: exchangeRates,
            refreshOnInit: refreshOnInit,
            loadHistoryOnInit: loadHistoryOnInit
        )
    }

    private func finishInitialization(
        exchangeRates: [String: Double],
        refreshOnInit: Bool,
        loadHistoryOnInit: Bool
    ) {
        if !exchangeRates.isEmpty {
            lastRefreshTime = Date()
            lastRefreshSuccess = true
        }

        storeRateState()
        if loadHistoryOnInit {
            loadRateHistory()
        }
        if refreshOnInit {
            refreshRates()
            // Rates were fetched only at launch, so a long-running menu-bar
            // session kept converting with launch-day rates.
            let timer = Timer(timeInterval: 3_600, repeats: true) { [weak self] _ in
                self?.refreshRates()
            }
            timer.tolerance = 300
            RunLoop.main.add(timer, forMode: .common)
            periodicRefreshTimer = timer
        }
    }

    public struct ExchangeRateInfo: Sendable {
        public let rate: Double
        public let timestamp: Date
        public let isFallback: Bool
    }

    // Get exchange rate with metadata for UI display
    public func getExchangeRateInfo(from: String, to: String) -> ExchangeRateInfo {
        let sourceIsPence = Self.isPenceCurrency(from)
        let targetIsPence = Self.isPenceCurrency(to)
        let sourceCurrency = sourceIsPence ? "GBP" : Self.normalizedCurrencyCode(from)
        let targetCurrency = targetIsPence ? "GBP" : Self.normalizedCurrencyCode(to)

        if sourceIsPence && targetIsPence {
            return ExchangeRateInfo(rate: 1.0, timestamp: lastRefreshTime, isFallback: false)
        }
        if sourceCurrency == targetCurrency {
            let scale = (sourceIsPence ? 0.01 : 1) * (targetIsPence ? 100 : 1)
            return ExchangeRateInfo(rate: scale, timestamp: lastRefreshTime, isFallback: false)
        }

        // Determine if we're using fallback rates
        let usingFallback = exchangeRates.isEmpty || lastRefreshTime == Date.distantPast

        // Calculate rate
        let normalizedRate: Double
        if sourceCurrency == "USD" {
            guard let resolved = exchangeRates[targetCurrency] ?? legacyFallbackRate(to: targetCurrency) else {
                return ExchangeRateInfo(rate: .nan, timestamp: lastRefreshTime, isFallback: false)
            }
            normalizedRate = resolved
        } else if targetCurrency == "USD" {
            guard let sourceRate = exchangeRates[sourceCurrency] ?? legacyFallbackRate(to: sourceCurrency) else {
                return ExchangeRateInfo(rate: .nan, timestamp: lastRefreshTime, isFallback: false)
            }
            normalizedRate = 1.0 / sourceRate
        } else {
            guard let sourceRate = exchangeRates[sourceCurrency] ?? legacyFallbackRate(to: sourceCurrency),
                  let targetRate = exchangeRates[targetCurrency] ?? legacyFallbackRate(to: targetCurrency) else {
                return ExchangeRateInfo(rate: .nan, timestamp: lastRefreshTime, isFallback: false)
            }
            normalizedRate = targetRate / sourceRate
        }

        let rate = normalizedRate * (sourceIsPence ? 0.01 : 1) * (targetIsPence ? 100 : 1)
        return ExchangeRateInfo(rate: rate, timestamp: lastRefreshTime, isFallback: usingFallback)
    }

    /// `amount` converted with rates from the loaded rate table only, or nil. Unlike
    /// `convert(amount:from:to:)` and `getExchangeRateInfo(from:to:)`, a currency missing
    /// from the table has no rate here, and before any table has loaded nothing converts
    /// except a currency into itself. No hard-coded rate is ever used. Minor units (pence
    /// and the like) convert through their major currency at 1/100, as `convert` does.
    public func convertWithLoadedRates(amount: Double, from: String, to: String) -> Double? {
        guard amount.isFinite else { return nil }
        let sourceMinor = Self.minorUnitMajorCurrency(from)
        let targetMinor = Self.minorUnitMajorCurrency(to)
        let source = sourceMinor ?? Self.normalizedCurrencyCode(from)
        let target = targetMinor ?? Self.normalizedCurrencyCode(to)
        guard !source.isEmpty, !target.isEmpty else { return nil }
        let scale = (sourceMinor == nil ? 1 : 0.01) * (targetMinor == nil ? 1 : 100)
        guard source != target else { return amount * scale }

        let rates = rateState().rates
        guard !rates.isEmpty, lastRefreshTime != .distantPast else { return nil }
        // The table is US dollar based: each entry is units of that currency per dollar.
        func perDollar(_ currency: String) -> Double? {
            let rate = currency == "USD" ? (rates["USD"] ?? 1) : rates[currency]
            guard let rate, rate.isFinite, rate > 0 else { return nil }
            return rate
        }
        guard let sourceRate = perDollar(source), let targetRate = perDollar(target) else { return nil }
        let result = amount * scale * targetRate / sourceRate
        return result.isFinite ? result : nil
    }

    // Get formatted time since last refresh
    public func getTimeSinceRefresh() -> String {
        let now = Date()
        let interval = now.timeIntervalSince(lastRefreshTime)

        if lastRefreshTime == Date.distantPast {
            return "Never"
        }

        if interval < 60 {
            return "Just now"
        } else if interval < 3600 {
            let minutes = Int(interval / 60)
            return "\(minutes)m ago"
        } else if interval < 86400 {
            let hours = Int(interval / 3600)
            return "\(hours)h ago"
        } else {
            let days = Int(interval / 86400)
            return "\(days)d ago"
        }
    }

    public func refreshRates(force: Bool = false) {
        Task { [weak self] in
            await self?.refreshRatesFromConfiguredSource(force: force)
        }
    }

    @MainActor @ObservationIgnored private var refreshGeneration = UUID()

    @MainActor
    func refreshRatesFromConfiguredSource(force: Bool = false) async {
        // Throttle refresh requests to prevent excessive API calls
        let now = Date()
        let timeSinceLastRefresh = now.timeIntervalSince(max(lastRefreshTime, lastRefreshAttemptTime))

        guard force || timeSinceLastRefresh >= refreshCooldown else {
            Task { await Logger.shared.debug("💱 [CurrencyConverter] Skipping refresh - last refresh was \(Int(timeSinceLastRefresh))s ago") }
            return
        }

        let preRouteBaseline = RateBaseline(
            rates: exchangeRates,
            refreshTime: lastRefreshTime,
            success: lastRefreshSuccess,
            outcome: refreshOutcome
        )
        setRateRefreshInFlight(true)
        lastRefreshAttemptTime = now
        let generation = UUID()
        refreshGeneration = generation
        let result = await supplementalRouter.routeFX()
        guard generation == refreshGeneration else { return }
        switch result {
        case .folync(let rates, let asOf, let status):
            if self.folyncOverlayBaseline == nil {
                self.folyncOverlayBaseline = preRouteBaseline
            } else {
                self.checkForSignificantChanges(newRates: rates)
            }
            self.exchangeRates = rates
            self.lastRefreshTime = asOf ?? now
            self.lastRefreshSuccess = true
            self.sourceStatus = status
            self.clearFallbackUsage()
            refreshOutcome = .checked(Date())
            setRateRefreshInFlight(false)
            await Logger.shared.info("💱 [CurrencyConverter] Using Folync USD-base rates (\(status.label))")
        case .legacy:
            restoreLegacyBaseline()
            refreshLegacyRates()
        case .unavailable(let credential):
            if self.folyncOverlayBaseline == nil {
                self.folyncOverlayBaseline = preRouteBaseline
            }
            self.exchangeRates = [:]
            self.lastRefreshSuccess = false
            self.sourceStatus = .unavailable
            refreshOutcome = .failed(Date(), Self.folyncFailureMessage(credential))
            setRateRefreshInFlight(false)
            await Logger.shared.warning(
                "💱 [CurrencyConverter] Folync FX is unavailable and legacy fallback is disabled"
            )
        }
    }

    private static func folyncFailureMessage(_ credential: FolyncCredentialStoreError?) -> String {
        if credential == .savedForAnotherServer {
            return "The saved token is not linked to this server. Check the server address in Settings → Connections → Folync."
        }
        let detail = credential?.errorDescription ?? "Folync couldn’t provide a usable set of exchange rates."
        return detail + " Check Settings → Connections → Folync."
    }

    @MainActor
    func deactivateFolyncOverlay() {
        refreshGeneration = UUID()
        isRefreshing = false
        fallbackNoticeLock.withLock { rateRefreshInFlight = false }
        restoreLegacyBaseline()
    }

    @MainActor
    private func restoreLegacyBaseline() {
        guard let baseline = folyncOverlayBaseline else {
            sourceStatus = .legacy
            return
        }
        exchangeRates = baseline.rates
        lastRefreshTime = baseline.refreshTime
        lastRefreshSuccess = baseline.success
        refreshOutcome = baseline.outcome
        sourceStatus = .legacy
        folyncOverlayBaseline = nil
    }

    /// Ends a legacy refresh attempt that produced no rates. The attempt is recorded as
    /// completed even though it failed, so a fresh install that has never been online
    /// (`lastRefreshTime` still `.distantPast`) can warn that values use hard-coded rates.
    @MainActor
    func finishFailedLegacyRefresh() {
        _ = activateLatestHistoricalRatesIfAvailable()
        lastRefreshSuccess = false
        refreshOutcome = .failed(Date(), "The local provider couldn’t update rates. Check your connection and try again.")
        sourceStatus = .legacy
        setRateRefreshInFlight(false)
        if exchangeRates.isEmpty {
            noteFallbackUsage("initial exchange-rate refresh failed")
        }
        scheduleFailedRefreshRetry()
    }

    @MainActor
    private func scheduleFailedRefreshRetry() {
        // Only converters that refresh on their own (the app's) retry; tests
        // and previews that never start the hourly timer stay inert.
        guard periodicRefreshTimer != nil else { return }
        failedRefreshRetryTimer?.invalidate()
        let timer = Timer(timeInterval: Self.failedRefreshRetryDelay, repeats: false) { [weak self] _ in
            self?.failedRefreshRetryTimer = nil
            self?.refreshRates()
        }
        timer.tolerance = 30
        RunLoop.main.add(timer, forMode: .common)
        failedRefreshRetryTimer = timer
    }

    @MainActor
    func finishSuccessfulLegacyRefresh(rates: [String: Double]) {
        failedRefreshRetryTimer?.invalidate()
        failedRefreshRetryTimer = nil
        checkForSignificantChanges(newRates: rates)
        exchangeRates = rates
        lastRefreshTime = Date()
        lastRefreshSuccess = true
        refreshOutcome = .checked(lastRefreshTime)
        sourceStatus = .legacy
        setRateRefreshInFlight(false)
        clearFallbackUsage()
        addToHistory(rates: rates)
    }

    @MainActor
    func legacyRefreshCompletion() -> @MainActor @Sendable ([String: Double]?) -> Void {
        let generation = refreshGeneration
        return { [weak self] rates in
            guard let self, self.refreshGeneration == generation else { return }
            if let rates {
                self.finishSuccessfulLegacyRefresh(rates: rates)
                Task { await Logger.shared.info("💱 [CurrencyConverter] Successfully fetched legacy exchange rates") }
            } else {
                self.finishFailedLegacyRefresh()
            }
        }
    }

    @MainActor
    private func refreshLegacyRates() {
        do {
            try providerPolicy.authorize(.directFX)
        } catch {
            Task { await Logger.shared.warning("💱 [CurrencyConverter] Direct FX request blocked: \(error.localizedDescription)") }
            lastRefreshSuccess = false
            sourceStatus = .unavailable
            refreshOutcome = .failed(Date(), "Direct exchange-rate requests are disabled.")
            setRateRefreshInFlight(false)
            return
        }
        legacyRefreshObserver?()
        guard let url = URL(string: baseURL) else {
            finishFailedLegacyRefresh()
            return
        }
        Task { await Logger.shared.info("💱 [CurrencyConverter] Fetching exchange rates from legacy API...") }

        let complete = legacyRefreshCompletion()
        URLSession.shared.dataTask(with: url) { data, urlResponse, _ in
            // An error page can be valid JSON, and a zero or negative rate would
            // turn every converted value into nonsense or infinity.
            let succeeded = (urlResponse as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
            guard succeeded, let data = data,
                  let decoded = try? JSONDecoder().decode(ExchangeRateResponse.self, from: data),
                  case let usable = decoded.rates.filter({ $0.value.isFinite && $0.value > 0 }),
                  !usable.isEmpty else {
                Task { await Logger.shared.warning("💱 [CurrencyConverter] ❌ Failed to fetch exchange rates, using fallback rates") }
                Task { @MainActor in complete(nil) }
                return
            }
            Task { @MainActor in complete(usable) }
        }.resume()
    }
    
    // MARK: - Currency History Management
    
    private func addToHistory(rates: [String: Double]) {
        let snapshot = CurrencyRateSnapshot(timestamp: Date(), rates: rates, baseCurrency: "USD")
        rateHistory.append(snapshot)
        
        rateHistory = Array(rateHistory.sorted { $0.timestamp < $1.timestamp }.suffix(maxHistorySnapshots))
        
        saveRateHistory()
        let snapshotCount = rateHistory.count
        Task { await Logger.shared.debug("💱 [CurrencyConverter] Saved rate history. Total snapshots: \(snapshotCount)") }
    }
    
    private func saveRateHistory() {
        if let encoded = try? JSONEncoder().encode(rateHistory) {
            defaults.set(encoded, forKey: "currencyRateHistory")
        }
    }
    
    private func loadRateHistory() {
        if let data = defaults.data(forKey: "currencyRateHistory"),
           let history = try? JSONDecoder().decode([CurrencyRateSnapshot].self, from: data) {
            rateHistory = history
            let snapshotCount = history.count
            Task { await Logger.shared.info("💱 [CurrencyConverter] Loaded \(snapshotCount) historical rate snapshots") }
        }
    }

    @discardableResult
    func activateLatestHistoricalRatesIfAvailable() -> Bool {
        guard exchangeRates.isEmpty || lastRefreshTime == Date.distantPast else {
            return false
        }
        guard let latest = rateHistory
            .filter({ $0.baseCurrency.uppercased() == "USD" && !$0.rates.isEmpty })
            .max(by: { $0.timestamp < $1.timestamp }) else {
            return false
        }

        exchangeRates = latest.rates
        lastRefreshTime = latest.timestamp
        Task {
            await Logger.shared.warning("💱 [CurrencyConverter] Using latest saved historical exchange rates after live fetch failed.")
        }
        return true
    }
    
    // MARK: - Significant Change Detection
    
    private func checkForSignificantChanges(newRates: [String: Double]) {
        guard !exchangeRates.isEmpty else { return } // Skip on first fetch
        
        let now = Date()
        let majorCurrencies = ["GBP", "EUR", "JPY", "CAD", "AUD", "CHF"]
        
        for currency in majorCurrencies {
            guard let oldRate = exchangeRates[currency],
                  let newRate = newRates[currency] else { continue }
            
            let changePercent = abs((newRate - oldRate) / oldRate)
            
            if changePercent >= significantChangeThreshold {
                let pairKey = "USD-\(currency)"
                
                // Check alert cooldown
                if let lastAlert = lastAlertTimestamps[pairKey],
                   now.timeIntervalSince(lastAlert) < alertCooldown {
                    continue // Skip if alerted recently
                }
                
                // Send notification
                sendCurrencyChangeNotification(currency: currency, oldRate: oldRate, newRate: newRate, changePercent: changePercent)
                lastAlertTimestamps[pairKey] = now
            }
        }
    }
    
    private func sendCurrencyChangeNotification(currency: String, oldRate: Double, newRate: Double, changePercent: Double) {
        let direction = newRate > oldRate ? "increased" : "decreased"
        let changePercentFormatted = String(format: "%.2f%%", changePercent * 100)
        
        Task {
            await Logger.shared.info("💱🔔 [CurrencyConverter] Significant change detected: USD/\(currency) \(direction) by \(changePercentFormatted)")
            
            await StockbarNotificationPoster.post(
                title: "Significant Exchange Rate Change",
                body: "USD/\(currency) has \(direction) by \(changePercentFormatted) (\(String(format: "%.4f", oldRate)) → \(String(format: "%.4f", newRate)))"
            )
        }
    }

    public func convert(amount: Double, from: String, to: String) -> Double {
        // Minor units (pence GBp/GBX, South African cents ZAc, Israeli agorot ILA)
        // convert through their major currency at 1/100.
        let sourceMinor = Self.minorUnitMajorCurrency(from)
        let targetMinor = Self.minorUnitMajorCurrency(to)
        if let sourceMinor, sourceMinor == targetMinor {
            return amount
        }
        if let sourceMinor {
            return convert(amount: amount / 100, from: sourceMinor, to: to)
        }
        if let targetMinor {
            return convert(amount: amount, from: from, to: targetMinor) * 100
        }
        let sourceCurrency = Self.normalizedCurrencyCode(from)
        let targetCurrency = Self.normalizedCurrencyCode(to)
        guard !sourceCurrency.isEmpty, !targetCurrency.isEmpty else { return .nan }
        if sourceCurrency == targetCurrency { return amount }

        let (rates, status) = rateState()
        func perDollar(_ code: String) -> Double? {
            if code == "USD" { return 1 }
            guard let rate = rates[code], rate.isFinite, rate > 0 else { return nil }
            return rate
        }
        if let source = perDollar(sourceCurrency), let target = perDollar(targetCurrency) {
            return amount / source * target
        }
        // Never mix an incomplete Folync rate table with estimates, or use
        // an implicit 1:1 conversion when even the legacy table has no rate.
        guard status == .legacy, let source = getFallbackRate(to: sourceCurrency),
              let target = getFallbackRate(to: targetCurrency) else { return .nan }
        noteFallbackUsage("\(sourceCurrency)→\(targetCurrency)")
        return amount / source * target
    }

    private static func normalizedCurrencyCode(_ currency: String) -> String {
        currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    /// The major currency for a 1/100 minor-unit code, or nil.
    static func minorUnitMajorCurrency(_ currency: String) -> String? {
        if isPenceCurrency(currency) { return "GBP" }
        switch currency.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "ZAc", "ZAC": return "ZAR"
        case "ILA": return "ILS"
        default: return nil
        }
    }

    static func isPenceCurrency(_ currency: String) -> Bool {
        let trimmed = currency.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "GBp" || trimmed.uppercased() == "GBX"
    }
    
    /// Last-resort approximate USD-base rates, used only when a live fetch has
    /// failed **and** no saved rate history exists (i.e. a fresh install that has
    /// never been online). These are order-of-magnitude anchors, not accurate
    /// quotes — any conversion that uses them sets `isUsingFallbackRates`, and
    /// the UI must show that the figure is approximate.
    ///
    /// Prefer `activateLatestHistoricalRatesIfAvailable()`, which replays real
    /// previously-fetched rates, over these constants.
    ///
    /// Returns nil for unrecognised currencies: converting at an invented 1:1
    /// rate silently produces a wrong portfolio value, which is worse than
    /// refusing to display a number at all.
    static let fallbackRateReferenceDate = "2026-07"

    private func getFallbackRate(to currency: String) -> Double? {
        switch currency {
        case "USD": return 1.0
        case "GBP": return 0.74   // approx. 1 USD = 0.74 GBP
        case "EUR": return 0.86   // approx. 1 USD = 0.86 EUR
        case "JPY": return 148.0  // approx. 1 USD = 148 JPY
        case "CAD": return 1.37   // approx. 1 USD = 1.37 CAD
        case "AUD": return 1.52   // approx. 1 USD = 1.52 AUD
        default: return nil
        }
    }

    private let fallbackNoticeLock = NSLock()
    @ObservationIgnored private var hasNotedFallback = false
    @ObservationIgnored private var rateRefreshInFlight = false
    /// True once any refresh attempt has finished, whether or not it obtained rates.
    /// Distinct from `lastRefreshTime`, which only moves on success.
    @ObservationIgnored private var firstRefreshAttemptCompleted = false

    @MainActor
    private func setRateRefreshInFlight(_ inFlight: Bool) {
        isRefreshing = inFlight
        fallbackNoticeLock.lock()
        rateRefreshInFlight = inFlight
        if !inFlight { firstRefreshAttemptCompleted = true }
        fallbackNoticeLock.unlock()
    }

    /// Records that a conversion could not use a live rate. `convert` runs on
    /// every render, so this latches on the first occurrence rather than
    /// dispatching a task per call.
    private func noteFallbackUsage(_ detail: String) {
        // Conversions run during startup before the first rate fetch has
        // finished. That is an unfinished state, not a degraded one, so don't
        // flash the "rates unavailable" banner while a refresh is still in
        // flight or has not been attempted at all.
        //
        // A failed first attempt leaves `lastRefreshTime` at `.distantPast`, so
        // "no success yet" alone must not suppress the warning once an attempt
        // has finished.
        fallbackNoticeLock.lock()
        let attempted = firstRefreshAttemptCompleted
        guard lastRefreshTime != Date.distantPast || attempted else {
            fallbackNoticeLock.unlock()
            return
        }
        let inFlight = rateRefreshInFlight
        let alreadyNoted = hasNotedFallback
        if !inFlight { hasNotedFallback = true }
        fallbackNoticeLock.unlock()
        guard !inFlight, !alreadyNoted else { return }

        Task { @MainActor [weak self] in
            self?.isUsingFallbackRates = true
            await Logger.shared.warning(
                "💱 [CurrencyConverter] Live exchange rates unavailable (\(detail)). " +
                "Displayed values are estimates until a refresh succeeds."
            )
        }
    }

    /// Clears the fallback flag once real rates are in hand again.
    private func clearFallbackUsage() {
        fallbackNoticeLock.lock()
        hasNotedFallback = false
        fallbackNoticeLock.unlock()

        if isUsingFallbackRates {
            isUsingFallbackRates = false
        }
    }

    private func legacyFallbackRate(to currency: String) -> Double? {
        sourceStatus == .legacy ? getFallbackRate(to: currency) : nil
    }
}

// Response model for the API
private struct ExchangeRateResponse: Codable {
    let rates: [String: Double]
}
