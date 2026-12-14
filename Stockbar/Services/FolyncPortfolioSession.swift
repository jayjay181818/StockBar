import Foundation

enum FolyncConnectionState: Equatable {
    case notConfigured
    case waitingForKeychain
    case connecting
    case current(asOf: String?)
    case stale(asOf: String?, reasons: [String])
    case rebuilding(asOf: String?, reasons: [String])
    case offlineCached(message: String)
    case unauthorized
    case rateLimited(retryAfter: TimeInterval?)
    case unavailable(message: String)
    case incompatible

    var message: String {
        switch self {
        case .notConfigured: return "Folync is not configured."
        case .waitingForKeychain:
            return "Waiting for Keychain access. If macOS asks to let Stockbar use its saved credentials, choose Always Allow."
        case .connecting: return "Connecting to Folync…"
        case .current(let asOf): return asOf.map { "Current as of \(Self.readable(asOf: $0))" } ?? "Current"
        case .stale(let asOf, let reasons):
            return "Stale\(asOf.map { " as of \(Self.readable(asOf: $0))" } ?? ""): \(Self.readable(reasons: reasons))"
        case .rebuilding(_, let reasons): return "Folync is rebuilding: \(Self.readable(reasons: reasons))"
        case .offlineCached(let message): return "Showing the last Folync data. \(message)"
        case .unauthorized: return "Folync access token was rejected."
        case .rateLimited(let retryAfter):
            return FolyncPortfolioSourceError.rateLimited(retryAfter: retryAfter).errorDescription
                ?? "Folync is rate limiting requests."
        case .unavailable(let message):
            return message.isEmpty ? "Folync is unavailable." : message
        case .incompatible: return "Folync API version is incompatible."
        }
    }

    /// Folync sends `asOf` as a calendar day ("2026-11-11") or an instant. A day is
    /// shown as that day in every time zone; anything unrecognised is shown as sent.
    static func readable(asOf: String) -> String {
        if let day = FolyncSupplementalDateParser.day(asOf) {
            var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
            style.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
            return day.formatted(style)
        }
        if let instant = FolyncSupplementalDateParser.instant(asOf) {
            return instant.formatted(date: .abbreviated, time: .shortened)
        }
        return asOf
    }

    /// Reason codes arrive as identifiers such as `prices_stale`.
    static func readable(reasons: [String]) -> String {
        reasons.map { $0.replacingOccurrences(of: "_", with: " ") }.joined(separator: ", ")
    }
}

struct FolyncSessionDependencies {
    var settingsStore: FolyncSettingsStore
    var snapshotCache: FolyncSnapshotCache
    var overlayStore: FolyncOverlayStore
    var supplementalCoordinator: FolyncSupplementalCoordinator
    var urlSession: URLSession
    var providerPolicy: StockbarProviderAccessPolicy
    /// Every read is bound to the endpoint captured before the Keychain can suspend.
    var loadToken: @Sendable (_ baseURL: String) async throws -> String?
    /// Stores a token for the server at the given base URL.
    var saveToken: @Sendable (_ token: String, _ baseURL: String) throws -> Void
    var hasToken: @Sendable () async -> Bool
    var deleteToken: @Sendable () async throws -> Void = {}
    /// How long the first token read may take before the status says Stockbar
    /// is waiting for Keychain access.
    var keychainWaitNoticeDelay: TimeInterval = 2

    /// Keep failures typed across suspension so callers can check their session
    /// before displaying them. Never surface arbitrary credential-provider text.
    func storedToken(for endpoint: String) async -> Result<String, FolyncCredentialStoreError> {
        do {
            guard let token = try await loadToken(endpoint)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !token.isEmpty else { return .failure(.missingToken) }
            return .success(token)
        } catch let error as FolyncCredentialStoreError {
            return .failure(error)
        } catch {
            return .failure(.unreadable)
        }
    }

    static let live = FolyncSessionDependencies(
        settingsStore: .shared,
        snapshotCache: .shared,
        overlayStore: .shared,
        supplementalCoordinator: .shared,
        urlSession: .shared,
        providerPolicy: .current,
        loadToken: { baseURL in
            try await Task.detached(priority: .userInitiated) {
                FolyncCredentialStore.shared.recordServerIfMissing(baseURL)
                return try FolyncCredentialStore.shared.load(for: baseURL)
            }.value
        },
        saveToken: { token, baseURL in
            try FolyncCredentialStore.shared.save(token: token, for: baseURL)
        },
        hasToken: {
            await Task.detached(priority: .userInitiated) {
                FolyncCredentialStore.shared.hasToken()
            }.value
        },
        deleteToken: {
            try await Task.detached(priority: .userInitiated) {
                try FolyncCredentialStore.shared.delete()
            }.value
        }
    )
}

@MainActor private var folyncSessionDependenciesByModel: [ObjectIdentifier: FolyncSessionDependencies] = [:]
@MainActor private var folyncSupplementalGenerationsByModel: [ObjectIdentifier: UUID] = [:]

extension DataModel {
    var folyncSessionDependencies: FolyncSessionDependencies {
        get { folyncSessionDependenciesByModel[ObjectIdentifier(self)] ?? .live }
        set { folyncSessionDependenciesByModel[ObjectIdentifier(self)] = newValue }
    }

    var folyncSupplementalGeneration: UUID {
        get { folyncSupplementalGenerationsByModel[ObjectIdentifier(self)] ?? folyncRefreshGeneration }
        set { folyncSupplementalGenerationsByModel[ObjectIdentifier(self)] = newValue }
    }

    var isFolyncEnabled: Bool {
        isFolyncPortfolioActive || folyncSessionDependencies.settingsStore.load().isEnabled
    }

    func hasStoredFolyncToken() async -> Bool {
        await folyncSessionDependencies.hasToken()
    }

    /// Whether the stored token belongs to the server at `baseURL`. The token is
    /// kept for the server in the saved settings.
    func storedFolyncTokenApplies(to baseURL: URL?) -> Bool {
        guard let baseURL, let requested = FolyncCredentialStore.server(of: baseURL.absoluteString) else {
            return false
        }
        let savedBaseURL = folyncSessionDependencies.settingsStore.load().baseURL
        return requested == FolyncCredentialStore.server(of: savedBaseURL)
    }

    /// Stops using Folync and deletes the token from the Keychain.
    func removeStoredFolyncToken() async throws {
        deactivateFolyncPortfolio()
        try await folyncSessionDependencies.deleteToken()
    }

    /// A typed token is always used. The stored one is only reused for the
    /// server it was saved for, so pointing Stockbar at a new server with the
    /// token field left blank never sends the existing token there.
    private func resolveFolyncToken(
        _ candidate: String,
        baseURL: URL
    ) async throws -> (token: String, isNewToken: Bool) {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return (trimmed, true)
        }
        guard storedFolyncTokenApplies(to: baseURL) else {
            throw FolyncPortfolioSourceError.missingToken
        }
        let deps = folyncSessionDependencies
        let settings = deps.settingsStore.load()
        let generation = folyncRefreshGeneration
        let stored = await deps.storedToken(for: baseURL.absoluteString)
        guard !Task.isCancelled, generation == folyncRefreshGeneration,
              deps.settingsStore.load() == settings, storedFolyncTokenApplies(to: baseURL) else {
            throw CancellationError()
        }
        return (try stored.get(), false)
    }

    func testFolyncConnection(baseURL: URL, token: String) async throws -> [FolyncPortfolio] {
        // This read-only request must not restore old state over a newer active session.
        let resolved = try await resolveFolyncToken(token, baseURL: baseURL)
        let deps = folyncSessionDependencies
        let source = try FolyncPortfolioSource(
            baseURL: baseURL,
            token: resolved.token,
            session: deps.urlSession,
            providerPolicy: deps.providerPolicy
        )
        return try await source.listPortfolios()
    }

    func previewFolyncPortfolio(baseURL: URL, token: String, scopeID: String) async throws -> FolyncPortfolioSnapshot {
        // This read-only request must not restore old state over a newer active session.
        let resolved = try await resolveFolyncToken(token, baseURL: baseURL)
        let deps = folyncSessionDependencies
        let source = try FolyncPortfolioSource(
            baseURL: baseURL,
            token: resolved.token,
            session: deps.urlSession,
            providerPolicy: deps.providerPolicy
        )
        let result = try await source.fetchSnapshot(scopeID: scopeID, etag: nil)
        guard case .changed(let snapshot, _) = result else { throw FolyncPortfolioSourceError.invalidResponse }
        return snapshot
    }

    func activateFolyncPortfolio(baseURL: URL, token: String, scopeID: String) async throws {
        let previousState = folyncConnectionState
        var didCommit = false
        folyncConnectionState = .connecting
        defer {
            if !didCommit {
                folyncConnectionState = previousState
            }
        }
        let resolved = try await resolveFolyncToken(token, baseURL: baseURL)
        let deps = folyncSessionDependencies
        let source = try FolyncPortfolioSource(
            baseURL: baseURL,
            token: resolved.token,
            session: deps.urlSession,
            providerPolicy: deps.providerPolicy
        )
        let portfolios = try await source.listPortfolios()
        guard portfolios.contains(where: { $0.id == scopeID }) else {
            throw FolyncPortfolioSourceError.invalidScope("Selected portfolio scope is unavailable")
        }
        let result = try await source.fetchSnapshot(scopeID: scopeID, etag: nil)
        guard case .changed(let snapshot, let etag) = result else {
            throw FolyncPortfolioSourceError.invalidResponse
        }
        let capabilities = try? await source.fetchCapabilities()
        if resolved.isNewToken {
            try deps.saveToken(resolved.token, baseURL.absoluteString)
        }
        // A successful hot reconfiguration establishes a new cache/overlay
        // identity. Remove only in-memory overlays from the previous endpoint
        // or scope; local history and the separate Folync disk caches remain.
        restoreFolyncBenchmarkOverlays()
        currencyConverter.deactivateFolyncOverlay()
        HistoricalDataManager.shared.clearFolyncSupplementalOverlays()
        folyncSupplementalStatuses = [:]
        folyncNetDeposits = nil
        folyncNetDepositsCheckedAt = nil
        folyncNetDepositsReadAt = nil
        await deps.supplementalCoordinator.clearInMemoryState()
        // Invalidate any timer refresh started while the old settings were still visible.
        currencyConverter.deactivateFolyncOverlay()
        deps.settingsStore.save(FolyncStoredSettings(
            isEnabled: true,
            baseURL: baseURL.absoluteString,
            scopeID: scopeID,
            pollingIntervalSeconds: 60,
            supplemental: .newConnectionDefaults(capabilities: capabilities)
        ))
        HistoricalDataManager.shared.noteFolyncSupplementalConfigurationChanged()
        folyncCapabilities = capabilities
        folyncETag = etag
        applyFolyncSnapshot(snapshot)
        didCommit = true
        do {
            try await deps.snapshotCache.save(FolyncCachedSnapshot(
                endpoint: baseURL.absoluteString,
                scopeID: scopeID,
                etag: etag,
                snapshot: snapshot
            ))
        } catch {
            await Logger.shared.warning("Failed to save Folync snapshot cache during activation: \(LogRedactor.redact(error.localizedDescription))")
        }
        await restartFolyncPortfolioScheduler(runImmediately: false)
    }

    private func isFolyncSessionCurrent(generation: UUID, settings: FolyncStoredSettings? = nil) -> Bool {
        guard !Task.isCancelled, !isBackgroundWorkPausedForImport,
              generation == folyncRefreshGeneration else { return false }
        let current = folyncSessionDependencies.settingsStore.load()
        guard current.isEnabled else { return false }
        if let settings {
            return current.baseURL == settings.baseURL && current.scopeID == settings.scopeID
        }
        return true
    }

    func restartFolyncPortfolioScheduler(runImmediately: Bool) async {
        folyncRefreshGeneration = UUID()
        folyncSupplementalGeneration = UUID()
        let generation = folyncRefreshGeneration
        folyncRefreshTimer?.invalidate()
        folyncRefreshTimer = nil
        folyncNextCheckAt = nil
        folyncRefreshTask?.cancel()
        folyncRefreshTask = nil
        folyncRefreshRequestID = nil
        // A restart follows a new URL, token or scope, so earlier backoff no longer applies.
        folyncBackoffUntil = nil
        let deps = folyncSessionDependencies
        // Before touching the supplemental coordinator: its Keychain read is
        // synchronous, so while macOS shows the access prompt the actor (and
        // clearBackoff below) waits too.
        if isFolyncSessionCurrent(generation: generation, settings: deps.settingsStore.load()) {
            await waitForStoredFolyncCredentials(generation: generation)
        }
        await deps.supplementalCoordinator.clearBackoff()
        let settings = deps.settingsStore.load()
        guard isFolyncSessionCurrent(generation: generation, settings: settings) else { return }

        let capabilities = await deps.supplementalCoordinator.capabilitiesForCurrentSettings(refresh: true)
        guard isFolyncSessionCurrent(generation: generation, settings: settings) else { return }
        folyncCapabilities = capabilities
        if runImmediately {
            await refreshFolyncPortfolio(allowCatchUp: false)
        } else {
            scheduleFolyncCheck(at: FolyncRefreshSchedule.nextRegularCheck(after: Date()), isCatchUp: false)
        }
        guard isFolyncSessionCurrent(generation: generation, settings: settings) else { return }
        await restartFolyncSupplementalScheduler(runImmediately: runImmediately)
    }

    /// Reads the stored token before the session starts. macOS blocks that read
    /// while it shows its Keychain access prompt (for example after a rebuild
    /// changes the app's signature), and every Folync request waits behind it.
    /// A slow read is reported as waiting for Keychain access rather than
    /// leaving the status at "not configured".
    func waitForStoredFolyncCredentials(generation: UUID) async {
        let deps = folyncSessionDependencies
        let delayNanoseconds = UInt64(max(0, deps.keychainWaitNoticeDelay) * 1_000_000_000)
        let notice = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard !Task.isCancelled, let self,
                  generation == self.folyncRefreshGeneration,
                  self.folyncConnectionState == .notConfigured else { return }
            self.folyncConnectionState = .waitingForKeychain
        }
        _ = await deps.storedToken(for: deps.settingsStore.load().baseURL)
        notice.cancel()
        if generation == folyncRefreshGeneration, folyncConnectionState == .waitingForKeychain {
            folyncConnectionState = .connecting
        }
    }

    private func scheduleFolyncCheck(at date: Date, isCatchUp: Bool) {
        folyncRefreshTimer?.invalidate()
        guard folyncSessionDependencies.settingsStore.load().isEnabled else {
            folyncNextCheckAt = nil
            return
        }
        folyncNextCheckAt = date
        let generation = folyncRefreshGeneration
        let timer = Timer(fire: date, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isFolyncSessionCurrent(generation: generation) else { return }
                if let backoff = await self.folyncSessionDependencies.supplementalCoordinator.backoffUntil(),
                   backoff > Date() {
                    guard self.isFolyncSessionCurrent(generation: generation) else { return }
                    self.folyncBackoffUntil = backoff
                    self.scheduleFolyncCheck(at: backoff, isCatchUp: false)
                    return
                }
                // No network at all: a poll can only fail, so wait for the
                // next minute instead. A Folync on this Mac is still asked.
                if !ConnectivityMonitor.shared.isConnected,
                   let url = URL(string: self.folyncSessionDependencies.settingsStore.load().baseURL),
                   !FolyncRefreshSchedule.isLoopback(url) {
                    self.scheduleFolyncCheck(
                        at: FolyncRefreshSchedule.nextRegularCheck(after: Date()), isCatchUp: false
                    )
                    return
                }
                await self.refreshFolyncPortfolio(allowCatchUp: !isCatchUp)
            }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        folyncRefreshTimer = timer
    }

    func refreshFolyncPortfolio() async {
        folyncBackoffUntil = nil
        await folyncSessionDependencies.supplementalCoordinator.clearBackoff()
        // Don't ask for credentials again or bypass a failed snapshot's backoff.
        guard await refreshFolyncPortfolio(allowCatchUp: false) else { return }
        // A manual refresh also picks up a deposit made since the last read.
        await refreshFolyncNetDeposits(force: true)
    }

    var isFolyncBackingOff: Bool {
        guard let folyncBackoffUntil else { return false }
        return folyncBackoffUntil > Date()
    }

    /// The general refresh control respects the provider's retry interval. Only the
    /// dedicated connection control explicitly resets a backoff.
    func checkFolyncForManualRefresh() async -> String {
        let settings = folyncSessionDependencies.settingsStore.load()
        guard settings.isEnabled, let url = URL(string: settings.baseURL) else {
            return "Folync is not configured."
        }
        guard ConnectivityMonitor.shared.isConnected || FolyncRefreshSchedule.isLoopback(url) else {
            return "Folync is offline."
        }
        let generation = folyncRefreshGeneration
        let paused = await folyncSessionDependencies.supplementalCoordinator.isBackingOff()
        guard isFolyncSessionCurrent(generation: generation, settings: settings) else {
            return "Folync refresh cancelled."
        }
        guard !isFolyncBackingOff, !paused else { return "Folync is waiting for the retry interval." }
        let succeeded = await refreshFolyncPortfolio(allowCatchUp: false)
        guard isFolyncSessionCurrent(generation: generation, settings: settings) else {
            return "Folync refresh cancelled."
        }
        if succeeded { return "Folync portfolio checked." }
        return folyncPortfolioSnapshot == nil ? "Folync refresh failed." : "Folync refresh failed. Showing saved values."
    }

    @discardableResult
    private func refreshFolyncPortfolio(allowCatchUp: Bool) async -> Bool {
        // Manual and scheduled refreshes share both the request and its outcome.
        if let task = folyncRefreshTask { return await task.value }
        let deps = folyncSessionDependencies
        let settings = deps.settingsStore.load()
        guard settings.isEnabled, let baseURL = URL(string: settings.baseURL) else { return false }
        let generation = folyncRefreshGeneration
        let requestID = UUID()
        folyncRefreshRequestID = requestID
        let task = Task { @MainActor [weak self] in
            guard let self else { return false }
            defer {
                if folyncRefreshRequestID == requestID {
                    folyncRefreshTask = nil
                    folyncRefreshRequestID = nil
                }
            }
            let startedAt = Date()
            let token = await deps.storedToken(for: settings.baseURL)
            guard isFolyncSessionCurrent(generation: generation, settings: settings) else { return false }
            var succeeded = false
            switch token {
            case .success(let token):
                succeeded = await refreshFolyncPortfolio(
                    baseURL: baseURL,
                    token: token,
                    settings: settings,
                    generation: generation
                )
            case .failure(let error):
                markFolyncRefreshFailure(error)
                noteFolyncPollFailure(error)
            }
            guard isFolyncSessionCurrent(generation: generation, settings: settings) else { return false }
            let completedAt = Date()
            if succeeded { folyncLastCheckedAt = completedAt }
            let providerSyncAt = folyncPortfolioSnapshot?.freshness.sources.provider.lastSuccessfulSyncAt
                .flatMap(FolyncSupplementalDateParser.instant)
            let catchUp = succeeded && allowCatchUp && FolyncRefreshSchedule.needsCatchUp(
                providerSyncAt: providerSyncAt, checkStartedAt: startedAt, completedAt: completedAt
            )
            let regular = FolyncRefreshSchedule.nextRegularCheck(after: completedAt)
            let next = catchUp ? completedAt.addingTimeInterval(FolyncRefreshSchedule.catchUpDelay)
                : max(regular, folyncBackoffUntil ?? regular)
            scheduleFolyncCheck(at: next, isCatchUp: catchUp)
            await logFolyncPollOutcome(succeeded: succeeded, next: next)
            await Logger.shared.debug("Folync poll: success=\(succeeded), providerSync=\(providerSyncAt?.ISO8601Format() ?? "unknown"), next=\(next.ISO8601Format()), catchUp=\(catchUp), backoff=\(isFolyncBackingOff)")
            return succeeded
        }
        folyncRefreshTask = task
        return await task.value
    }

    private func noteFolyncPollFailure(_ error: Error) {
        folyncConsecutivePollFailures += 1
        folyncLastPollFailureCategory = FolyncRefreshSchedule.failureCategory(error)
    }

    /// One line when polling starts to fail and one when it works again. A
    /// pair of lines for every poll was more than half of the log.
    private func logFolyncPollOutcome(succeeded: Bool, next: Date) async {
        if succeeded {
            let failures = folyncConsecutivePollFailures
            folyncConsecutivePollFailures = 0
            folyncLastPollFailureCategory = nil
            if failures > 0 {
                await Logger.shared.info("Folync poll recovered after \(failures) failed poll\(failures == 1 ? "" : "s")")
            }
            return
        }
        let category = folyncLastPollFailureCategory ?? "other"
        if folyncConsecutivePollFailures == 1 {
            await Logger.shared.warning("Folync poll failed (\(category)); next try \(next.ISO8601Format())")
        } else {
            await Logger.shared.debug("Folync poll failed again (\(category)), \(folyncConsecutivePollFailures) in a row; next try \(next.ISO8601Format())")
        }
    }

    private func refreshFolyncPortfolio(
        baseURL: URL,
        token: String,
        settings: FolyncStoredSettings,
        generation: UUID
    ) async -> Bool {
        let deps = folyncSessionDependencies
        // With data on screen the status keeps saying how fresh it is; showing
        // "Connecting…" for a moment every minute only made it flicker.
        if folyncPortfolioSnapshot == nil {
            folyncConnectionState = .connecting
        }
        if folyncETag == nil {
            guard await restoreFolyncSnapshot(from: deps.snapshotCache, settings: settings, generation: generation) else {
                return false
            }
        }
        do {
            let source = try FolyncPortfolioSource(
                baseURL: baseURL,
                token: token,
                session: deps.urlSession,
                providerPolicy: deps.providerPolicy
            )
            let result = try await source.fetchSnapshot(scopeID: settings.scopeID, etag: folyncETag)
            guard isFolyncSessionCurrent(generation: generation, settings: settings) else { return false }
            switch result {
            case .unchanged:
                if let snapshot = folyncPortfolioSnapshot {
                    folyncConnectionState = connectionState(for: snapshot)
                }
            case .changed(let snapshot, let etag):
                folyncETag = etag
                applyFolyncSnapshot(snapshot)
                do {
                    try await deps.snapshotCache.save(FolyncCachedSnapshot(
                        endpoint: settings.baseURL,
                        scopeID: settings.scopeID,
                        etag: etag,
                        snapshot: snapshot
                    ))
                } catch {
                    await Logger.shared.warning("Failed to save Folync snapshot cache: \(LogRedactor.redact(error.localizedDescription))")
                }
                guard isFolyncSessionCurrent(generation: generation, settings: settings) else { return false }
            }
            folyncBackoffUntil = nil
            await deps.supplementalCoordinator.clearBackoff()
            return isFolyncSessionCurrent(generation: generation, settings: settings)
        } catch {
            await handleFolyncRefreshFailure(error, deps: deps, settings: settings, generation: generation)
            return false
        }
    }

    /// A cache miss is fine. A session change while reading it ends the refresh.
    private func restoreFolyncSnapshot(
        from cache: FolyncSnapshotCache, settings: FolyncStoredSettings, generation: UUID
    ) async -> Bool {
        let cached = try? await cache.load(endpoint: settings.baseURL, scopeID: settings.scopeID)
        guard isFolyncSessionCurrent(generation: generation, settings: settings) else { return false }
        if let cached {
            folyncETag = cached.etag
            applyFolyncSnapshot(cached.snapshot, evaluatingAlerts: false)
        }
        return true
    }

    private func handleFolyncRefreshFailure(
        _ error: Error, deps: FolyncSessionDependencies, settings: FolyncStoredSettings, generation: UUID
    ) async {
        guard isFolyncSessionCurrent(generation: generation, settings: settings) else { return }
        if folyncPortfolioSnapshot == nil {
            guard await restoreFolyncSnapshot(from: deps.snapshotCache, settings: settings, generation: generation) else {
                return
            }
        } else {
            guard isFolyncSessionCurrent(generation: generation, settings: settings) else { return }
        }
        markFolyncRefreshFailure(error)
        noteFolyncPollFailure(error)
        let now = Date()
        let backoff = await deps.supplementalCoordinator.recordBackoff(after: error, at: now)
            ?? FolyncRefreshSchedule.backoff(after: error, at: now)
            ?? FolyncRefreshSchedule.repeatedFailureBackoff(
                consecutiveFailures: folyncConsecutivePollFailures, at: now
            )
        guard isFolyncSessionCurrent(generation: generation, settings: settings) else { return }
        folyncBackoffUntil = backoff
    }

    /// `evaluatingAlerts` is false for a snapshot read back from disk: its
    /// prices are as old as the last run, and an alert on them would announce
    /// a crossing that may no longer hold.
    func applyFolyncSnapshot(_ snapshot: FolyncPortfolioSnapshot, evaluatingAlerts: Bool = true) {
        if legacyPortfolioTrades == nil {
            legacyPortfolioTrades = realTimeTrades
        }
        folyncPortfolioSnapshot = snapshot
        folyncConnectionState = connectionState(for: snapshot)
        let identityStore = InstrumentAliasStore()
        identityStore.merge(snapshot.preferredAliasMap)
        for holding in snapshot.holdings {
            identityStore.mergeISIN(holding.isin, displaySymbol: holding.resolvedDisplayTicker)
        }
        suspendTrading212LinkedSyncScheduler()
        realTimeTrades = makeFolyncPortfolioTrades(
            snapshot: snapshot,
            preserving: legacyPortfolioTrades ?? [],
            overlays: folyncSessionDependencies.overlayStore.load()
        )
        if evaluatingAlerts {
            evaluatePriceAlerts(for: realTimeTrades.filter { $0.sourceIdentity != nil })
        }
    }

    func updateFolyncSupplementalSettings(_ supplemental: FolyncSupplementalSettings) async {
        let settingsStore = folyncSessionDependencies.settingsStore
        let previous = settingsStore.load().supplemental
        guard previous != supplemental else { return }
        settingsStore.setSupplemental(supplemental)
        // The Income, Trades and Activity switches only gate their pages,
        // which ask Folync when opened; flipping one makes no request.
        guard !previous.hasSameMarketDataRoutes(as: supplemental) else { return }
        if previous.historicalLineCharts && !supplemental.historicalLineCharts {
            HistoricalDataManager.shared.clearFolyncSupplementalOverlays()
        } else if previous.historicalLineCharts != supplemental.historicalLineCharts ||
                    previous.candlestickCharts != supplemental.candlestickCharts {
            HistoricalDataManager.shared.noteFolyncSupplementalConfigurationChanged()
        }
        if previous.benchmarkMarketData && !supplemental.benchmarkMarketData {
            restoreFolyncBenchmarkOverlays()
            folyncSupplementalStatuses.removeValue(forKey: .benchmarkMarketData)
        }
        if previous.exchangeRates != supplemental.exchangeRates ||
            (supplemental.exchangeRates && previous.allowLegacyFallback != supplemental.allowLegacyFallback) {
            currencyConverter.deactivateFolyncOverlay()
            folyncSupplementalStatuses.removeValue(forKey: .exchangeRates)
        }
        await restartFolyncSupplementalScheduler(runImmediately: true)
    }

    func restartFolyncSupplementalScheduler(runImmediately: Bool) async {
        let refreshGeneration = folyncRefreshGeneration
        let supplementalGeneration = UUID()
        folyncSupplementalGeneration = supplementalGeneration
        folyncSupplementalRefreshTimer?.invalidate()
        folyncSupplementalRefreshTimer = nil
        folyncSupplementalRefreshTask?.cancel()
        folyncSupplementalRefreshTask = nil
        let deps = folyncSessionDependencies
        let settings = deps.settingsStore.load()
        guard isFolyncSessionCurrent(generation: refreshGeneration, settings: settings),
              supplementalGeneration == folyncSupplementalGeneration else { return }

        // Capabilities readiness can change after bounded Folync backfills even
        // when only on-demand chart routes are enabled. Keep this conditional
        // ETag poll active for every configured Folync connection.
        let coordinatorBackingOff = await deps.supplementalCoordinator.isBackingOff()
        guard isFolyncSessionCurrent(generation: refreshGeneration, settings: settings),
              supplementalGeneration == folyncSupplementalGeneration else { return }
        if runImmediately, !isFolyncBackingOff, !coordinatorBackingOff {
            await refreshFolyncSupplementalMarketData()
            guard isFolyncSessionCurrent(generation: refreshGeneration, settings: settings),
                  supplementalGeneration == folyncSupplementalGeneration else { return }
        }
        folyncSupplementalRefreshTimer?.invalidate()
        let timer = Timer(fire: FolyncRefreshSchedule.nextRegularCheck(after: Date()),
                          interval: FolyncRefreshSchedule.interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                // Supplemental routes use the same token, so they wait out the same backoff.
                guard let self,
                      self.isFolyncSessionCurrent(generation: refreshGeneration),
                      supplementalGeneration == self.folyncSupplementalGeneration,
                      self.folyncSupplementalRefreshTask == nil,
                      !self.isFolyncBackingOff else { return }
                self.folyncSupplementalRefreshTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer { self.folyncSupplementalRefreshTask = nil }
                    await self.refreshFolyncSupplementalMarketData()
                }
            }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        folyncSupplementalRefreshTimer = timer
    }

    func refreshFolyncSupplementalMarketData() async {
        let refreshGeneration = folyncRefreshGeneration
        let supplementalGeneration = folyncSupplementalGeneration
        let deps = folyncSessionDependencies
        let settings = deps.settingsStore.load()
        guard isFolyncSessionCurrent(generation: refreshGeneration, settings: settings),
              supplementalGeneration == folyncSupplementalGeneration else { return }

        if let backoff = await deps.supplementalCoordinator.backoffUntil(), backoff > Date() {
            guard isFolyncSessionCurrent(generation: refreshGeneration, settings: settings),
                  supplementalGeneration == folyncSupplementalGeneration else { return }
            folyncBackoffUntil = backoff
            return
        }
        guard isFolyncSessionCurrent(generation: refreshGeneration, settings: settings),
              supplementalGeneration == folyncSupplementalGeneration,
              !isFolyncBackingOff else { return }

        let capabilities = await deps.supplementalCoordinator.capabilitiesForCurrentSettings(refresh: true)
        guard isFolyncSessionCurrent(generation: refreshGeneration, settings: settings),
              supplementalGeneration == folyncSupplementalGeneration else { return }
        folyncCapabilities = capabilities

        guard await refreshFolyncSupplementalRoutes(
            deps: deps, settings: settings,
            refreshGeneration: refreshGeneration, supplementalGeneration: supplementalGeneration
        ) else { return }

        await refreshFolyncNetDeposits()
        guard isFolyncSessionCurrent(generation: refreshGeneration, settings: settings),
              supplementalGeneration == folyncSupplementalGeneration else { return }

        if let backoff = await deps.supplementalCoordinator.backoffUntil(), backoff > Date() {
            guard isFolyncSessionCurrent(generation: refreshGeneration, settings: settings),
                  supplementalGeneration == folyncSupplementalGeneration else { return }
            folyncBackoffUntil = backoff
        }
    }

    private func refreshFolyncSupplementalRoutes(
        deps: FolyncSessionDependencies, settings: FolyncStoredSettings,
        refreshGeneration: UUID, supplementalGeneration: UUID
    ) async -> Bool {
        if deps.settingsStore.load().isSupplementalRouteActive(.benchmarkMarketData) {
            let benchmarkResult = await deps.supplementalCoordinator.routeBenchmarks()
            guard isFolyncSessionCurrent(generation: refreshGeneration, settings: settings),
                  supplementalGeneration == folyncSupplementalGeneration,
                  deps.settingsStore.load().isSupplementalRouteActive(.benchmarkMarketData) else { return false }
            switch benchmarkResult {
            case .folync(let benchmarks, let status):
                applyFolyncBenchmarkOverlays(benchmarks)
                folyncSupplementalStatuses[.benchmarkMarketData] = status
            case .legacy:
                restoreFolyncBenchmarkOverlays()
                folyncSupplementalStatuses[.benchmarkMarketData] = .legacy
            case .unavailable:
                markFolyncBenchmarksUnavailable()
                folyncSupplementalStatuses[.benchmarkMarketData] = .unavailable
            }
        }

        if deps.settingsStore.load().isSupplementalRouteActive(.exchangeRates) {
            await currencyConverter.refreshRatesFromConfiguredSource(force: true)
            guard isFolyncSessionCurrent(generation: refreshGeneration, settings: settings),
                  supplementalGeneration == folyncSupplementalGeneration,
                  deps.settingsStore.load().isSupplementalRouteActive(.exchangeRates) else { return false }
            folyncSupplementalStatuses[.exchangeRates] = currencyConverter.sourceStatus
        }
        return true
    }

    /// Reads net deposits from the scope's portfolio history, at most every
    /// `FolyncNetDeposits.refreshInterval` unless `force`d. Portfolio history
    /// belongs to the portfolio source, so no supplemental route gates it. A
    /// history that cannot give a figure clears it, so P&L falls back to the
    /// cost of the holdings.
    ///
    /// When Folync does not answer, the route serves the last history it
    /// cached, marked stale. That can be from an earlier day, and deposits
    /// since would count as gain, so it is not used: the figure already read
    /// is kept for up to `FolyncNetDeposits.maximumAge`, and the next refresh
    /// tries again.
    func refreshFolyncNetDeposits(force: Bool = false, now: Date = Date()) async {
        let refreshGeneration = folyncRefreshGeneration
        let deps = folyncSessionDependencies
        let settings = deps.settingsStore.load()
        guard isFolyncSessionCurrent(generation: refreshGeneration, settings: settings) else { return }
        if !force, let checked = folyncNetDepositsCheckedAt,
           now.timeIntervalSince(checked) < FolyncNetDeposits.refreshInterval {
            return
        }
        folyncNetDepositsCheckedAt = now
        let result = await deps.supplementalCoordinator.routePortfolioHistory(range: FolyncNetDeposits.historyRange)
        guard isFolyncSessionCurrent(generation: refreshGeneration, settings: settings) else { return }
        if case .folync(let history, let status) = result, status != .stale {
            folyncNetDeposits = FolyncNetDeposits(history: history)
            folyncNetDepositsReadAt = now
            return
        }
        folyncNetDepositsCheckedAt = nil
        if let readAt = folyncNetDepositsReadAt,
           now.timeIntervalSince(readAt) <= FolyncNetDeposits.maximumAge {
            return
        }
        folyncNetDeposits = nil
    }

    func applyFolyncBenchmarkOverlays(_ benchmarks: [FolyncBenchmark]) {
        for benchmark in benchmarks {
            guard let trade = realTimeTrades.first(where: {
                $0.trade.name.uppercased() == benchmark.symbol.uppercased()
            }) else { continue }
            let key = benchmark.symbol.uppercased()
            if folyncBenchmarkBaselines[key] == nil {
                folyncBenchmarkBaselines[key] = trade.realTimeInfo
            }
            var info = trade.realTimeInfo
            info.currency = benchmark.currency
            info.shortName = benchmark.name
            info.lastUpdateTime = benchmark.current.asOf
                .flatMap(FolyncSupplementalDateParser.instant)
                .map { Int($0.timeIntervalSince1970) }
            if benchmark.quality != .unavailable,
               let last = benchmark.current.last,
               last.isFinite {
                info.currentPrice = last
                info.previousClose = benchmark.current.previousClose
                info.prevClosePrice = benchmark.current.previousClose ?? .nan
                info.errorMessage = nil
            } else {
                info.currentPrice = .nan
                info.previousClose = nil
                info.prevClosePrice = .nan
                let reasons = benchmark.reasonCodes.joined(separator: ", ")
                info.errorMessage = reasons.isEmpty
                    ? "Folync benchmark data is unavailable."
                    : "Folync benchmark unavailable: \(reasons)"
            }
            trade.realTimeInfo = info
        }
    }

    private func restoreFolyncBenchmarkOverlays() {
        restoreFolyncBenchmarkValues(
            &folyncBenchmarkBaselines,
            in: legacyPortfolioTrades ?? realTimeTrades
        )
    }

    private func markFolyncBenchmarksUnavailable() {
        for trade in realTimeTrades where SymbolMetadata.benchmarkSymbols.contains(trade.trade.name.uppercased()) {
            let key = trade.trade.name.uppercased()
            if folyncBenchmarkBaselines[key] == nil {
                folyncBenchmarkBaselines[key] = trade.realTimeInfo
            }
            var info = trade.realTimeInfo
            info.currentPrice = .nan
            info.previousClose = nil
            info.prevClosePrice = .nan
            info.errorMessage = "Folync benchmark data is unavailable."
            trade.realTimeInfo = info
        }
    }

    func markFolyncRefreshFailure(_ error: Error) {
        if folyncPortfolioSnapshot != nil {
            folyncConnectionState = .offlineCached(message: LogRedactor.redact(error.localizedDescription))
            return
        }
        if let sourceError = error as? FolyncPortfolioSourceError {
            switch sourceError {
            case .unauthorized:
                folyncConnectionState = .unauthorized
            case .rateLimited(let retryAfter):
                folyncConnectionState = .rateLimited(retryAfter: retryAfter)
            case .unsupportedSchema:
                folyncConnectionState = .incompatible
            case .unavailable, .invalidPayload, .invalidResponse, .insecureTransport, .invalidEndpoint, .missingToken, .invalidScope:
                folyncConnectionState = .unavailable(message: LogRedactor.redact(sourceError.localizedDescription))
            }
        } else {
            folyncConnectionState = .unavailable(message: LogRedactor.redact(error.localizedDescription))
        }
    }

    func deactivateFolyncPortfolio(persistSetting: Bool = true) {
        let deps = folyncSessionDependencies
        folyncRefreshGeneration = UUID()
        folyncSupplementalGeneration = UUID()
        folyncRefreshRequestID = nil
        folyncLastCheckedAt = nil
        folyncNextCheckAt = nil
        folyncBackoffUntil = nil
        folyncConsecutivePollFailures = 0
        folyncLastPollFailureCategory = nil
        restoreFolyncBenchmarkOverlays()
        currencyConverter.deactivateFolyncOverlay()
        folyncRefreshTimer?.invalidate()
        folyncRefreshTimer = nil
        folyncRefreshTask?.cancel()
        folyncRefreshTask = nil
        folyncSupplementalRefreshTimer?.invalidate()
        folyncSupplementalRefreshTimer = nil
        folyncSupplementalRefreshTask?.cancel()
        folyncSupplementalRefreshTask = nil
        folyncETag = nil
        folyncPortfolioSnapshot = nil
        folyncNetDeposits = nil
        folyncNetDepositsCheckedAt = nil
        folyncNetDepositsReadAt = nil
        folyncCapabilities = nil
        folyncSupplementalStatuses = [:]
        folyncConnectionState = .notConfigured
        if let legacyPortfolioTrades {
            realTimeTrades = legacyPortfolioTrades
        }
        legacyPortfolioTrades = nil
        if persistSetting {
            deps.settingsStore.setEnabled(false)
        }
        HistoricalDataManager.shared.clearFolyncSupplementalOverlays()
        Task { await deps.supplementalCoordinator.clearInMemoryState() }
        if persistSetting {
            restartTrading212LinkedSyncScheduler(keepBackoff: true)
        }
    }

    func setFolyncHoldingVisibleInMenuBar(_ visible: Bool, holding: FolyncHolding) {
        guard let snapshot = folyncPortfolioSnapshot else { return }
        let overlayStore = folyncSessionDependencies.overlayStore
        overlayStore.set(
            FolyncHoldingOverlay(showInMenuBar: visible),
            for: holding.overlayKey(scopeID: snapshot.scope.id)
        )
        realTimeTrades = makeFolyncPortfolioTrades(
            snapshot: snapshot,
            preserving: legacyPortfolioTrades ?? [],
            overlays: overlayStore.load()
        )
    }

    private func connectionState(for snapshot: FolyncPortfolioSnapshot) -> FolyncConnectionState {
        switch snapshot.freshness.status {
        case "current": return .current(asOf: snapshot.freshness.asOf)
        case "dirty", "rebuilding": return .rebuilding(asOf: snapshot.freshness.asOf, reasons: snapshot.freshness.reasonCodes)
        default: return .stale(asOf: snapshot.freshness.asOf, reasons: snapshot.freshness.reasonCodes)
        }
    }
}

func restoreFolyncBenchmarkValues(
    _ baselines: inout [String: TradingInfo],
    in trades: [RealTimeTrade]
) {
    guard !baselines.isEmpty else { return }
    for trade in trades {
        let key = trade.trade.name.uppercased()
        if let baseline = baselines[key] {
            trade.realTimeInfo = baseline
        }
    }
    baselines.removeAll()
}

func makeFolyncPortfolioTrades(
    snapshot: FolyncPortfolioSnapshot,
    preserving legacyTrades: [RealTimeTrade],
    overlays: [String: FolyncHoldingOverlay]
) -> [RealTimeTrade] {
    snapshot.makeDisplayTrades(overlays: overlays) + legacyTrades.filter(\.trade.isWatchlistOnly)
}
