import SwiftUI

/// Only a preview made with the current connection and portfolio can be saved.
/// The draft never writes to the saved connection or to Keychain.
struct FolyncSetupDraft {
    var endpoint = "" {
        didSet {
            guard endpoint != oldValue else { return }
            // A pasted token must never follow an edit to a different server.
            token = ""
            resetTest()
        }
    }
    var token = "" {
        didSet { if token != oldValue { resetTest() } }
    }
    var selectedScope = "all" {
        didSet {
            if selectedScope != oldValue { clearPreview() }
        }
    }
    private(set) var portfolios: [FolyncPortfolio] = []
    private(set) var preview: FolyncPortfolioSnapshot?
    var error: String?

    var canPreview: Bool { portfolios.contains { $0.id == selectedScope } }
    var canActivate: Bool { canPreview && preview?.scope.id == selectedScope }

    mutating func resetTest() {
        portfolios = []
        clearPreview()
    }

    mutating func tested(_ choices: [FolyncPortfolio]) {
        resetTest()
        portfolios = choices
        if !canPreview { selectedScope = choices.first?.id ?? "all" }
        if choices.isEmpty { error = "Folync returned no portfolios. Check access on the server." }
    }

    mutating func clearPreview() {
        preview = nil
        error = nil
    }

    mutating func acceptPreview(_ snapshot: FolyncPortfolioSnapshot) {
        clearPreview()
        guard canPreview, snapshot.scope.id == selectedScope else { return }
        preview = snapshot
    }
}

@MainActor
struct FolyncDataSourceSection: View {
    let dataModel: DataModel
    @State private var draft = FolyncSetupDraft()
    @State private var hasStoredToken = false
    @State private var isCheckingStoredToken = false
    @State private var didLoadStoredSettings = false
    @State private var supplemental = FolyncSupplementalSettings.disabled
    @State private var isWorking = false
    @State private var confirmingDisable = false
    @State private var confirmingTokenRemoval = false
    /// Per-holding menu-bar choices, read once. Decoding the stored JSON
    /// inside each row's binding ran it for every holding on every render.
    @State private var overlays: [String: FolyncHoldingOverlay] = [:]
    @State private var manualRefreshInProgress = false
    @State private var announcementPolicy = FolyncStatusAnnouncementPolicy()
    private let accessibilityAnnouncer = FolyncStatusAccessibilityAnnouncer.live

    var body: some View {
        StockbarSettingsSection(
            "Folync Portfolio Source",
            subtitle: "Use Folync’s read-only figures and keep your local holdings and broker links.",
            separatesRows: false
        ) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("HTTPS URL:")
                        .foregroundStyle(.secondary)
                    TextField("https://folync.example.com", text: $draft.endpoint)
                        .textFieldStyle(.roundedBorder)
                        // Otherwise VoiceOver reads the example address as the field's name.
                        .accessibilityLabel("Folync HTTPS URL")
                }
                GridRow {
                    Text("Client token:")
                        .foregroundStyle(.secondary)
                    SecureField(tokenPlaceholder, text: $draft.token)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Folync client token")
                }
                if !draft.portfolios.isEmpty {
                    GridRow {
                        Text("Portfolio:")
                            .foregroundStyle(.secondary)
                        Picker("Portfolio", selection: $draft.selectedScope) {
                            ForEach(draft.portfolios) { portfolio in
                                Text(portfolio.name).tag(portfolio.id)
                            }
                        }
                        .labelsHidden()
                    }
                }
            }
            .disabled(isWorking)

            setupActions
            setupFeedback

            if dataModel.isFolyncEnabled || hasStoredToken {
                Divider()
                savedConnection
            }

            if dataModel.isFolyncEnabled {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("What Stockbar reads from Folync").font(.subheadline).fontWeight(.semibold)
                        Text("Portfolio pages load when opened. Dividend reminders also check dates daily.")
                            .fixedSize(horizontal: false, vertical: true)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text("Switch off charts, benchmarks or exchange rates to use local data again.")
                        .fixedSize(horizontal: false, vertical: true)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    supplementalToggle(
                        "Historical line charts",
                        route: .historicalLineCharts,
                        value: supplementalBinding(\.historicalLineCharts)
                    )
                    supplementalToggle(
                        "Candlestick / OHLCV charts",
                        route: .candlestickCharts,
                        value: supplementalBinding(\.candlestickCharts)
                    )
                    supplementalToggle(
                        "Benchmark market data",
                        route: .benchmarkMarketData,
                        value: supplementalBinding(\.benchmarkMarketData)
                    )
                    supplementalToggle(
                        "Exchange rates",
                        route: .exchangeRates,
                        value: supplementalBinding(\.exchangeRates)
                    )
                    ForEach(FolyncLedgerRoute.allCases, id: \.self) { route in
                        ledgerToggle(route)
                    }
                    Toggle("Allow legacy local-provider fallback", isOn: supplementalBinding(\.allowLegacyFallback))
                        .toggleStyle(.checkbox)
                        .padding(.top, 6)

                    Text("Your local watchlist keeps its own provider. Folync’s cache stays separate from local chart history.")
                        .fixedSize(horizontal: false, vertical: true)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let capabilities = dataModel.folyncCapabilities {
                        Text("Capabilities revision \(capabilities.sourceRevision.prefix(10)) · checked \(FolyncConnectionState.readable(asOf: capabilities.generatedAt))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let snapshot = dataModel.folyncPortfolioSnapshot, !snapshot.displayHoldings.isEmpty {
                Divider()
                Text("Folync menu-bar visibility").font(.subheadline).fontWeight(.semibold)
                ForEach(snapshot.displayHoldings, id: \.holdingIdentity) { holding in
                    Toggle(
                        "\(holding.resolvedDisplayTicker) · \(holding.portfolioName ?? holding.portfolioId)",
                        isOn: visibilityBinding(holding)
                    )
                        .toggleStyle(.checkbox)
                }
            }
        } accessory: {
            statusPill.font(.callout.weight(.semibold)).fixedSize()
        }
        .onAppear(perform: loadStoredSettings)
        .onAppear { overlays = dataModel.folyncSessionDependencies.overlayStore.load() }
        .onChange(of: dataModel.folyncConnectionState) { _, newState in
            // Background checks only; a manual refresh announces its own result.
            guard !manualRefreshInProgress,
                  dataModel.isFolyncEnabled,
                  let message = announcementPolicy.announcement(for: newState) else { return }
            accessibilityAnnouncer.announce(message)
        }
    }

    /// Where a checkbox's title starts, so a detail line sits under the name.
    private static let checkboxLabelInset: CGFloat = 20

    private var setupActions: some View {
        StockbarWrappingRow(spacing: 8) {
            Button("Test Connection") { testConnection() }
                .disabled(!canSubmitConnectionRequest)
            Button("Preview") { loadPreview() }
                .disabled(!canSubmitConnectionRequest || !draft.canPreview)
            Button("Save & Activate") { activate() }
                .buttonStyle(.borderedProminent)
                .disabled(!canSubmitConnectionRequest || !draft.canActivate)
                .help(draft.canActivate ? "Save this connection and use the previewed portfolio" : "Preview the selected portfolio first")
            if isWorking {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Folync request in progress")
            }
        }
        .disabled(isWorking)
    }

    private var setupFeedback: some View {
        VStack(alignment: .leading, spacing: 6) {
            if draft.canPreview {
                Label {
                    Text("Connection tested")
                } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                .fontWeight(.medium)
            }
            if let preview = draft.preview {
                let count = preview.displayHoldings.count
                Text("Preview · \(preview.scope.name)").fontWeight(.semibold)
                Text("\(count) \(count == 1 ? "holding" : "holdings") · \(formatted(preview.totalValue)) · \(preview.freshness.status)")
            }
            if let error = draft.error {
                Label {
                    Text(error)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            Text(setupGuidance)
                .foregroundStyle(.secondary)
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("folync-setup-status")
    }

    private var setupGuidance: String {
        if let setupHint { return setupHint }
        if draft.canActivate { return "Review these figures, then choose Save & Activate to use this portfolio." }
        if draft.canPreview { return "Choose a portfolio, then click Preview to enable Save & Activate." }
        if dataModel.isFolyncPortfolioActive, draft.token.isEmpty,
           draft.endpoint == dataModel.folyncSessionDependencies.settingsStore.load().baseURL {
            return "To switch portfolios, choose Test Connection and preview another portfolio."
        }
        return "Choose Test Connection to load the available portfolios."
    }

    private var savedConnection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if dataModel.isFolyncEnabled {
                Text(dataModel.folyncPortfolioSnapshot.map { "Saved connection · " + $0.scope.name } ?? "Saved connection")
                    .font(.subheadline.weight(.semibold))
                Text(dataModel.folyncConnectionState.message)
                    .accessibilityLabel("Folync status")
                    .accessibilityValue(Text(dataModel.folyncConnectionState.message))
                    .accessibilityAddTraits(.updatesFrequently)
                    .accessibilityIdentifier("folync-connection-status")
                if let schedule = FolyncScheduleText.line(lastChecked: dataModel.folyncLastCheckedAt,
                                                          next: dataModel.folyncNextCheckAt) {
                    Text(schedule).monospacedDigit().foregroundStyle(.secondary)
                }
                Text("Refresh Now checks the saved connection. It won’t save changes above.")
                    .foregroundStyle(.secondary)
            }
            StockbarWrappingRow(spacing: 6) {
                if dataModel.isFolyncEnabled {
                    Button("Refresh Now") { refreshNow() }
                        .disabled(isWorking)
                    Button(dataModel.isFolyncPortfolioActive ? "Use Local Portfolio…" : "Disable Folync…") {
                        confirmingDisable = true
                    }
                    .disabled(isWorking)
                    .confirmationDialog(
                        dataModel.isFolyncPortfolioActive ? "Switch back to the local portfolio?" : "Disable Folync?",
                        isPresented: $confirmingDisable,
                        titleVisibility: .visible
                    ) {
                        Button(dataModel.isFolyncPortfolioActive ? "Use Local Portfolio" : "Disable Folync", role: .destructive) {
                            dataModel.deactivateFolyncPortfolio()
                            draft.resetTest()
                            accessibilityAnnouncer.announce("Folync has been disabled.")
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Stockbar stops showing Folync's holdings and figures and goes back to the holdings entered here. The saved address and token are kept, so you can activate it again.")
                    }
                }
                if hasStoredToken {
                    Button("Remove Token…") { confirmingTokenRemoval = true }
                        .disabled(isWorking)
                        .confirmationDialog(
                            "Remove the Folync token?",
                            isPresented: $confirmingTokenRemoval,
                            titleVisibility: .visible
                        ) {
                            Button("Remove Token", role: .destructive) { removeToken() }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Stockbar stops using Folync and deletes the token from the Keychain. The saved address is kept." + CredentialVault.shared.removalNotice)
                        }
                }
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var statusPill: some View {
        if dataModel.isFolyncPortfolioActive {
            Label("Portfolio active", systemImage: "checkmark")
                .foregroundStyle(.green)
                .stockbarPill(tint: .green)
        } else if dataModel.isFolyncEnabled {
            Label("Portfolio inactive", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .stockbarPill(tint: .orange)
        } else {
            Text("Off").foregroundStyle(.secondary).stockbarPill(tint: .secondary)
        }
    }

    private var endpointURL: URL? {
        let trimmed = draft.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
        return url
    }

    private var hasUsableToken: Bool {
        !draft.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || storedTokenAppliesToEndpoint
    }

    /// The stored token is only reused for the server it was saved for.
    private var storedTokenAppliesToEndpoint: Bool {
        hasStoredToken && dataModel.storedFolyncTokenApplies(to: endpointURL)
    }

    private var canSubmitConnectionRequest: Bool {
        guard let endpointURL else { return false }
        guard (try? FolyncEndpointPolicy.validate(endpointURL)) != nil else { return false }
        return hasUsableToken
    }

    private var setupHint: String? {
        let trimmedEndpoint = draft.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedEndpoint.isEmpty {
            return "Enter a Folync HTTPS URL and client token to test the connection."
        }
        guard let endpointURL else {
            return FolyncPortfolioSourceError.invalidEndpoint.errorDescription
        }
        do {
            try FolyncEndpointPolicy.validate(endpointURL)
        } catch {
            return error.localizedDescription
        }
        if !hasUsableToken {
            if isCheckingStoredToken { return "Checking Keychain…" }
            if hasStoredToken { return "Check the server address, then enter the client token for this server." }
            return "Enter a Folync client token to test the connection."
        }
        return nil
    }

    private func loadStoredSettings() {
        guard !didLoadStoredSettings else { return }
        didLoadStoredSettings = true
        let settings = dataModel.folyncSessionDependencies.settingsStore.load()
        draft.endpoint = settings.baseURL
        draft.selectedScope = settings.scopeID
        supplemental = settings.supplemental
        isCheckingStoredToken = true
        Task {
            // A new Mac can suggest the synced server without switching on
            // Folync, selecting a portfolio or making a network request.
            let store = dataModel.folyncSessionDependencies.settingsStore
            if store === FolyncSettingsStore.shared, !settings.isEnabled, settings.baseURL.isEmpty,
               let address = await Task.detached(operation: { try? CredentialVault.shared.syncedFolyncAddress() }).value,
               !Task.isCancelled, draft.endpoint.isEmpty, draft.token.isEmpty, store.load() == settings {
                var inactive = settings
                inactive.baseURL = address
                store.save(inactive)
                draft.endpoint = address
            }
            hasStoredToken = await dataModel.hasStoredFolyncToken()
            isCheckingStoredToken = false
        }
    }

    /// The Keychain check can wait on a macOS access prompt; don't claim the
    /// token is missing until it has answered.
    private var tokenPlaceholder: String {
        if storedTokenAppliesToEndpoint { return "Stored in Keychain" }
        if hasStoredToken { return "Enter the token for this server" }
        return isCheckingStoredToken ? "Checking Keychain…" : "Required"
    }

    private func reportSetupError(_ error: Error) {
        let message = LogRedactor.redact(error.localizedDescription)
        draft.error = message
        accessibilityAnnouncer.announce(message)
    }

    private func refreshNow() {
        isWorking = true
        manualRefreshInProgress = true
        Task {
            defer {
                manualRefreshInProgress = false
                isWorking = false
            }
            await dataModel.refreshFolyncPortfolio()
            let message = announcementPolicy.manualRefreshAnnouncement(for: dataModel.folyncConnectionState)
            accessibilityAnnouncer.announce(message)
        }
    }

    private func testConnection() {
        guard !isWorking, canSubmitConnectionRequest, let endpointURL else { return }
        draft.resetTest()
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                let choices = try await dataModel.testFolyncConnection(baseURL: endpointURL, token: draft.token)
                draft.tested(choices)
                accessibilityAnnouncer.announce(draft.error ?? "Connection tested. \(setupGuidance)")
            } catch {
                reportSetupError(error)
            }
        }
    }

    private func loadPreview() {
        guard !isWorking, draft.canPreview, canSubmitConnectionRequest, let endpointURL else { return }
        draft.clearPreview()
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                let snapshot = try await dataModel.previewFolyncPortfolio(
                    baseURL: endpointURL, token: draft.token, scopeID: draft.selectedScope
                )
                draft.acceptPreview(snapshot)
                accessibilityAnnouncer.announce("Preview loaded. \(setupGuidance)")
            } catch {
                reportSetupError(error)
            }
        }
    }

    private func activate() {
        guard !isWorking, draft.canActivate, canSubmitConnectionRequest, let endpointURL else { return }
        draft.error = nil
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                try await dataModel.activateFolyncPortfolio(
                    baseURL: endpointURL, token: draft.token, scopeID: draft.selectedScope
                )
                supplemental = dataModel.folyncSessionDependencies.settingsStore.load().supplemental
                hasStoredToken = true
                draft.token = ""
                draft.resetTest()
                accessibilityAnnouncer.announce("Connection saved. Folync is active.")
            } catch {
                reportSetupError(error)
            }
        }
    }

    private func removeToken() {
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                try await dataModel.removeStoredFolyncToken()
                hasStoredToken = false
                draft.token = ""
                draft.resetTest()
                accessibilityAnnouncer.announce("The Folync token has been removed.")
            } catch {
                reportSetupError(error)
            }
        }
    }

    private func supplementalBinding(_ keyPath: WritableKeyPath<FolyncSupplementalSettings, Bool>) -> Binding<Bool> {
        Binding(
            get: { supplemental[keyPath: keyPath] },
            set: { newValue in
                guard supplemental[keyPath: keyPath] != newValue else { return }
                supplemental[keyPath: keyPath] = newValue
                saveSupplementalSettings()
            }
        )
    }

    @ViewBuilder
    private func supplementalToggle(
        _ title: String,
        route: FolyncSupplementalRoute,
        value: Binding<Bool>
    ) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline) {
                Toggle(title, isOn: value)
                    .toggleStyle(.checkbox)
                    // A lost capability must not trap an already-enabled route.
                    .disabled(!FolyncRouteSettingsStatus.canChange(isOn: value.wrappedValue, capability: capability(for: route)))
                Spacer(minLength: 8)
                Text(capabilityLabel(for: route))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let coverage = capabilityCoverageLabel(for: route) {
                // Under the name, past the checkbox.
                Text(coverage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, Self.checkboxLabelInset)
            }
        }
    }

    private func capability(for route: FolyncSupplementalRoute) -> FolyncCapability? {
        guard let resources = dataModel.folyncCapabilities?.resources else { return nil }
        return switch route {
        case .historicalLineCharts: dataModel.folyncCapabilities?.lineAvailability
        case .candlestickCharts: resources.candlesticks
        case .benchmarkMarketData: resources.benchmarks
        case .exchangeRates: resources.exchangeRates
        }
    }

    private func capabilityLabel(for route: FolyncSupplementalRoute) -> String {
        guard let capabilities = dataModel.folyncCapabilities else { return "Availability unknown" }
        if route == .historicalLineCharts, !capabilities.resources.lineHistory.ready, capabilities.lineAvailability.isUsable {
            return "Ready for some symbols"
        }
        return FolyncRouteSettingsStatus.label(
            for: capability(for: route),
            readyLabel: dataModel.folyncSupplementalStatuses[route]?.label ?? "Ready"
        )
    }

    /// The Income, Trades and Activity pages' routes. They have no coverage
    /// line and no route status: they are fetched only when a page opens.
    private func ledgerToggle(_ route: FolyncLedgerRoute) -> some View {
        let capability = FolyncRouteSettingsStatus.capability(for: route, in: dataModel.folyncCapabilities)
        let value = supplementalBinding(ledgerKeyPath(route))
        return HStack(alignment: .firstTextBaseline) {
            Toggle(isOn: value) {
                HStack(spacing: 6) {
                    Text(route.settingsTitle)
                    // The sidebar's badge, drawn the same way.
                    Text("New")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .stockbarPill(tint: .accentColor)
                        .accessibilityHidden(true)
                }
            }
            .toggleStyle(.checkbox)
            .disabled(!FolyncRouteSettingsStatus.canChange(isOn: value.wrappedValue, capability: capability))
            .accessibilityLabel(route.settingsAccessibilityLabel)
            Spacer(minLength: 8)
            Text(dataModel.folyncCapabilities == nil ? "Availability unknown" : FolyncRouteSettingsStatus.label(for: capability))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func ledgerKeyPath(_ route: FolyncLedgerRoute) -> WritableKeyPath<FolyncSupplementalSettings, Bool> {
        switch route {
        case .dividends: \.dividends
        case .tradeAnalysis: \.tradeAnalysis
        case .transactions: \.transactions
        }
    }

    private func capabilityCoverageLabel(for route: FolyncSupplementalRoute) -> String? {
        guard let capabilities = dataModel.folyncCapabilities else { return nil }
        switch route {
        case .historicalLineCharts, .candlestickCharts:
            let identities = capabilities.marketIdentities ?? []
            guard !identities.isEmpty else { return "Per-identity coverage was not reported by this Folync server." }
            let readyCount = identities.filter { identity in
                route == .historicalLineCharts
                    ? capabilities.hasLinePrices(identity)
                    : identity.resources.candlesticks.isUsable
            }.count
            let intervals = Set(identities.flatMap { $0.intervals.keys }).sorted().joined(separator: ", ")
            return "\(readyCount)/\(identities.count) identities ready · cached intervals: \(intervals.isEmpty ? "none" : intervals)"
        case .benchmarkMarketData:
            return "\(capabilities.benchmarks.count) configured benchmark identities"
        case .exchangeRates:
            return "\(capabilities.fx.base) base · \(capabilities.fx.quotes.joined(separator: ", "))"
        }
    }

    private func saveSupplementalSettings() {
        let current = supplemental
        Task { await dataModel.updateFolyncSupplementalSettings(current) }
    }

    private func visibilityBinding(_ holding: FolyncHolding) -> Binding<Bool> {
        Binding(
            get: {
                let key = holding.overlayKey(scopeID: dataModel.folyncPortfolioSnapshot?.scope.id ?? draft.selectedScope)
                return overlays[key]?.showInMenuBar ?? true
            },
            set: {
                dataModel.setFolyncHoldingVisibleInMenuBar($0, holding: holding)
                overlays = dataModel.folyncSessionDependencies.overlayStore.load()
            }
        )
    }

    private func formatted(_ metric: FolyncFinancialMetric) -> String {
        guard let value = metric.value else { return "Unavailable" }
        return "\(metric.currency ?? "") \(value.formatted(.number.precision(.fractionLength(2))))"
    }
}

/// The Folync schedule in one line: "Last checked 15:42, next 15:43".
enum FolyncScheduleText {
    static func line(lastChecked: Date?, next: Date?, locale: Locale = .current,
                     timeZone: TimeZone = .current) -> String? {
        let style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone)
        switch (lastChecked, next) {
        case let (last?, next?): return "Last checked \(last.formatted(style)), next \(next.formatted(style))"
        case let (last?, nil): return "Last checked \(last.formatted(style))"
        case let (nil, next?): return "Next check \(next.formatted(style))"
        case (nil, nil): return nil
        }
    }
}
