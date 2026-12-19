import SwiftUI

@MainActor
struct Trading212DataSourceSection: View {
    let dataModel: DataModel
    /// Why the card is inactive, shown as a pill at its top right; nil while
    /// Trading 212 can be used.
    var inactiveNote: String?

    @State private var settings = Trading212StoredSettings.defaults
    @State private var apiKey = ""
    @State private var apiSecret = ""
    @State private var showAPIKey = false
    @State private var showAPISecret = false
    @State private var keychainStatus = "Not stored"
    @State private var hasStoredCredentials = false
    @State private var isTesting = false
    @State private var isPreviewing = false
    @State private var isLinking = false
    @State private var isImportingBrokerOnly = false
    @State private var isSyncing = false
    @State private var isReconcilingHoldings = false
    @State private var showingLinkConfirmation = false
    @State private var confirmingClearCredentials = false
    @State private var confirmingDeleteMissing = false
    @State private var showingBrokerOnlyImportConfirmation = false
    @State private var statusMessage = "Trading 212 preview has not been tested."
    @State private var preview: Trading212ImportPreview?
    @State private var previewConfigurationGeneration: Int?
    @State private var previewRequestGeneration = 0

    private let settingsStore = Trading212SettingsStore.shared
    private let credentialStore = Trading212CredentialStore.shared
    private let coordinator = Trading212PreviewCoordinator()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            accountConfiguration
            syncConfiguration
            credentialFields
            permissionMatrix
            actionRow
            statusBlock
            previewBlock
        }
        .stockbarCard()
        .onAppear(perform: loadSettings)
        .onChange(of: dataModel.trading212PreviewConfigurationGeneration()) { _, generation in
            guard preview != nil, previewConfigurationGeneration != generation else { return }
            invalidatePreview(statusMessage: "Trading 212 account settings changed. Run Preview Import again before linking or importing.")
        }
        .alert("Link matched holdings?", isPresented: $showingLinkConfirmation) {
            Button("Cancel", role: .cancel) {}
            if let preview {
                let selection = Trading212LinkSelection(preview: preview)
                if selection.exactMatches.isEmpty == false {
                    Button(selection.mismatches.isEmpty ? "Link" : "Link Exact Matches Only") {
                        linkMatchedHoldings(includeQuantityMismatches: false)
                    }
                }
                if selection.mismatches.isEmpty == false {
                    Button("Link Including Differing Quantities", role: .destructive) {
                        linkMatchedHoldings(includeQuantityMismatches: true)
                    }
                }
            }
        } message: {
            Text(linkConfirmationMessage)
        }
        .alert("Import broker-only holdings?", isPresented: $showingBrokerOnlyImportConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Import") {
                importBrokerOnlyHoldings()
            }
        } message: {
            Text("Stockbar will create new holdings only for clean broker-only Trading 212 rows and save broker links so future syncs update them. Existing manual holdings, backups, historical data, and market caches are not deleted or migrated.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Broker / Portfolio Provider")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let inactiveNote {
                    Text(inactiveNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .stockbarPill()
                }
                Toggle("Enable Trading 212", isOn: binding(\.isEnabled))
                    .toggleStyle(.switch)
            }
            Text("Trading 212 can test, preview, link, and sync matched broker holdings without using order permissions.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    private var accountConfiguration: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
            GridRow {
                Text("Environment:")
                Picker("Environment", selection: binding(\.environment)) {
                    ForEach(Trading212Environment.allCases, id: \.self) { environment in
                        Text(environment.displayName).tag(environment)
                    }
                }
                .labelsHidden()
                .frame(width: 220)
            }
            GridRow {
                Text("Account Type:")
                Picker("Account Type", selection: binding(\.accountType)) {
                    ForEach(Trading212AccountType.allCases, id: \.self) { accountType in
                        Text(accountType.displayName).tag(accountType)
                    }
                }
                .labelsHidden()
                .frame(width: 220)
            }
            GridRow {
                Text("Account Label:")
                TextField("Trading 212 ISA", text: binding(\.accountLabel))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 300)
            }
        }
        .disabled(!settings.isEnabled)
    }

    private var syncConfiguration: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Linked Holding Sync")
                .font(.subheadline)
                .fontWeight(.semibold)

            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow {
                    Text("Auto-sync:")
                    Toggle("Refresh linked holdings periodically", isOn: binding(\.autoSyncEnabled))
                        .toggleStyle(.checkbox)
                }
                GridRow {
                    Text("Interval:")
                    Picker("Interval", selection: binding(\.syncIntervalSeconds)) {
                        ForEach(Trading212SyncPolicy.intervalOptionsSeconds, id: \.self) { seconds in
                            Text(Trading212SyncPolicy.displayName(for: seconds)).tag(seconds)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 120)
                }
                GridRow {
                    Text("Removed holdings:")
                    Toggle("Delete linked manual holdings missing from Trading 212", isOn: deleteMissingBinding)
                        .toggleStyle(.checkbox)
                        .confirmationDialog(
                            "Delete holdings that disappear from Trading 212?",
                            isPresented: $confirmingDeleteMissing,
                            titleVisibility: .visible
                        ) {
                            Button("Delete Missing Holdings", role: .destructive) {
                                binding(\.deleteMissingLinkedHoldings).wrappedValue = true
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("From the next sync, a linked holding that Trading 212 no longer reports is deleted from Stockbar along with its broker link. This cannot be undone.")
                        }
                }
                GridRow {
                    Text("Portfolio changes:")
                    Toggle("Check hourly and automatically apply Trading 212 holding changes", isOn: binding(\.autoReconcileHoldingsEnabled))
                        .toggleStyle(.checkbox)
                }
                GridRow {
                    Text("New holdings:")
                    Toggle("Automatically import clean broker-only holdings during hourly checks", isOn: binding(\.autoImportBrokerOnlyHoldings))
                        .toggleStyle(.checkbox)
                        .disabled(!settings.autoReconcileHoldingsEnabled)
                }
            }

            Text(settings.deleteMissingLinkedHoldings
                 ? "Enabled: if a linked position disappears from Trading 212, Stockbar deletes the matched manual holding and removes its broker link."
                 : "Disabled: removed Trading 212 positions are reported as missing and manual holdings stay in Stockbar.")
                .font(.caption)
                .foregroundColor(settings.deleteMissingLinkedHoldings ? .orange : .secondary)
            Text(settings.autoReconcileHoldingsEnabled
                 ? "Hourly reconciliation uses one Trading 212 account preview to sync linked holdings and, if enabled, import clean new positions. Failed or empty broker responses never delete the whole portfolio."
                 : "Hourly reconciliation is disabled. Use Preview Import or Sync Linked Holdings manually to apply structural changes.")
                .font(.caption)
                .foregroundColor(.secondary)
            Text("Linked holdings sync through one Trading 212 positions request per cycle; Stockbar does not poll each ticker separately.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .disabled(!settings.isEnabled)
    }

    private var credentialFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Credentials")
                .font(.subheadline)
                .fontWeight(.semibold)

            secretField(
                label: "API Key:",
                text: apiKeyBinding,
                isVisible: $showAPIKey,
                placeholder: credentialPlaceholder("API key")
            )
            secretField(
                label: "API Secret:",
                text: apiSecretBinding,
                isVisible: $showAPISecret,
                placeholder: credentialPlaceholder("API secret")
            )

            HStack(spacing: 12) {
                Label("Keychain: \(keychainStatus)", systemImage: hasStoredCredentials ? "lock.fill" : "lock.open")
                    .font(.caption)
                    .foregroundColor(hasStoredCredentials ? .green : .secondary)
                Button(hasStoredCredentials ? "Update Credentials" : "Save Credentials") {
                    saveCredentials()
                }
                .disabled(!canSaveCredentials)
                Button("Clear Credentials…", role: .destructive) {
                    confirmingClearCredentials = true
                }
                .disabled(!settings.isEnabled || !hasStoredCredentials)
                .confirmationDialog(
                    "Remove the Trading 212 credentials from Keychain?",
                    isPresented: $confirmingClearCredentials,
                    titleVisibility: .visible
                ) {
                    Button("Clear Credentials", role: .destructive) { clearCredentials() }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Syncing stops until you enter the API key and secret again. Your holdings stay as they are." + CredentialVault.shared.removalNotice)
                }
            }

            Text(credentialHelpText)
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .disabled(!settings.isEnabled)
    }

    private var permissionMatrix: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Permissions")
                .font(.subheadline)
                .fontWeight(.semibold)

            ForEach(Trading212PermissionPolicy.mvpRows) { row in
                HStack(alignment: .top, spacing: 10) {
                    Text(row.area.displayName)
                        .frame(width: 150, alignment: .leading)
                    Text(row.requirement.displayName)
                        .frame(width: 110, alignment: .leading)
                        .foregroundColor(permissionColor(row.requirement))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.stockBarUse)
                        Text(row.notes)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                .font(.caption)
            }
        }
    }

    private var actionRow: some View {
        // Wraps rather than truncating at Settings' shared width.
        StockbarWrappingRow(spacing: 12) {
            Button {
                testConnection()
            } label: {
                if isTesting {
                    ProgressView().scaleEffect(0.6).frame(width: 90)
                } else {
                    Text("Test Connection")
                }
            }
            .disabled(!canRunBrokerAction || isTesting || isPreviewing)

            Button {
                previewImport()
            } label: {
                if isPreviewing {
                    ProgressView().scaleEffect(0.6).frame(width: 90)
                } else {
                    Text("Preview Import")
                }
            }
            .disabled(!canRunBrokerAction || isTesting || isPreviewing)

            Button("Clear Preview") {
                invalidatePreview()
                statusMessage = "Preview cleared. No holdings were changed."
            }
            .disabled(preview == nil)

            Button {
                syncLinkedHoldings()
            } label: {
                if isSyncing {
                    ProgressView().scaleEffect(0.6).frame(width: 120)
                } else {
                    Text("Sync Linked Holdings")
                }
            }
            .disabled(!canRunBrokerAction || isTesting || isPreviewing || isSyncing)

            Button {
                reconcileHoldings()
            } label: {
                if isReconcilingHoldings {
                    ProgressView().scaleEffect(0.6).frame(width: 130)
                } else {
                    Text("Reconcile Holdings Now")
                }
            }
            .disabled(!canRunBrokerAction || isTesting || isPreviewing || isSyncing || isReconcilingHoldings)
        }
    }

    private var statusBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(statusMessage)
                .font(.caption)
                .foregroundColor(.secondary)
            if let syncError = dataModel.trading212ScheduledSyncError {
                Label("Automatic sync is failing: \(syncError)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if settings.accountType == .cfdUnsupported {
                Text("Trading 212's current public API docs list Invest and Stocks ISA only; CFD is not supported.")
                    .font(.caption)
                    .foregroundColor(.orange)
            }
        }
    }

    @ViewBuilder
    private var previewBlock: some View {
        if let preview {
            VStack(alignment: .leading, spacing: 8) {
                Text("Read-Only Import Preview")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Text("No holdings, backups, historical data, market caches, or Core Data rows are changed by this preview.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("Matched \(preview.manualMatchCount) manual holdings, \(preview.brokerOnlyCount) broker-only rows, \(preview.quantityMismatchCount) quantity differences, \(preview.needsReviewCount) rows needing review.")
                    .font(.caption)
                    .foregroundColor(preview.needsReviewCount == 0 ? .green : .orange)
                HStack(spacing: 10) {
                    Button {
                        showingLinkConfirmation = true
                    } label: {
                        if isLinking {
                            ProgressView().scaleEffect(0.6).frame(width: 120)
                        } else {
                            Text("Link Matched Holdings")
                        }
                    }
                    .disabled(!canLinkPreview(preview) || isLinking)
                    Button {
                        showingBrokerOnlyImportConfirmation = true
                    } label: {
                        if isImportingBrokerOnly {
                            ProgressView().scaleEffect(0.6).frame(width: 150)
                        } else {
                            Text("Import Broker-Only Holdings")
                        }
                    }
                    .disabled(!canImportBrokerOnly(preview) || isImportingBrokerOnly)
                    Text("Linking saves broker links; importing creates new holdings only for broker-only rows.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                ScrollView(.horizontal) {
                    VStack(alignment: .leading, spacing: 6) {
                        previewHeader
                        ForEach(preview.rows) { row in
                            previewRow(row)
                        }
                    }
                    .font(.caption)
                }
            }
        }
    }

    private var previewHeader: some View {
        HStack(spacing: 12) {
            Text("Ticker").frame(width: 90, alignment: .leading)
            Text("Instrument").frame(width: 100, alignment: .leading)
            Text("Manual").frame(width: 100, alignment: .leading)
            Text("Account").frame(width: 140, alignment: .leading)
            Text("Qty").frame(width: 70, alignment: .trailing)
            Text("Qty Delta").frame(width: 70, alignment: .trailing)
            Text("Avg").frame(width: 70, alignment: .trailing)
            Text("Broker Price").frame(width: 90, alignment: .trailing)
            Text("Value").frame(width: 90, alignment: .trailing)
            Text("P/L").frame(width: 90, alignment: .trailing)
            Text("Match").frame(width: 150, alignment: .leading)
        }
        .fontWeight(.semibold)
    }

    private func previewRow(_ row: Trading212ImportPreviewRow) -> some View {
        HStack(spacing: 12) {
            Text(row.providerTicker).frame(width: 90, alignment: .leading)
            Text(row.instrumentId ?? "Needs review").frame(width: 100, alignment: .leading)
            Text(row.manualMatch?.symbol ?? "-").frame(width: 100, alignment: .leading)
            Text(row.account.accountLabel).frame(width: 140, alignment: .leading)
            Text(format(row.quantity)).frame(width: 70, alignment: .trailing)
            Text(formatSigned(row.quantityDelta)).frame(width: 70, alignment: .trailing)
            Text(format(row.averagePrice)).frame(width: 70, alignment: .trailing)
            Text(format(row.brokerProvidedPrice)).frame(width: 90, alignment: .trailing)
            Text(format(row.currentValue)).frame(width: 90, alignment: .trailing)
            Text(format(row.unrealizedProfitLoss)).frame(width: 90, alignment: .trailing)
            Text(matchLabel(row)).frame(width: 150, alignment: .leading)
        }
        .foregroundColor(matchColor(row.conflictStatus))
    }

    private var canRunBrokerAction: Bool {
        settings.isEnabled && settings.accountType.isSupportedByPublicAPI
    }

    private var canSaveCredentials: Bool {
        settings.isEnabled &&
            !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !apiSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func canLinkPreview(_ preview: Trading212ImportPreview) -> Bool {
        guard let previewConfigurationGeneration,
              dataModel.isTrading212PreviewCurrent(preview, generation: previewConfigurationGeneration) else {
            return false
        }
        let selection = Trading212LinkSelection(preview: preview)
        return !selection.exactMatches.isEmpty || !selection.mismatches.isEmpty
    }

    private var linkConfirmationMessage: String {
        guard let preview else { return "Run Preview Import before linking broker holdings." }
        let selection = Trading212LinkSelection(preview: preview)
        var message = "Stockbar will save broker links for \(selection.exactMatches.count) exact manual match(es). Broker-only rows will not be imported by this action."
        if !selection.mismatches.isEmpty {
            let listed = selection.mismatches.prefix(6).map { row in
                "\(row.manualMatch?.symbol ?? row.displaySymbol): manual \(format(row.manualMatch?.quantity)) vs Trading 212 \(format(row.quantity))"
            }
            let more = selection.mismatches.count > listed.count ? "\n…and \(selection.mismatches.count - listed.count) more" : ""
            message += "\n\n\(selection.mismatches.count) holding(s) have a different quantity and are NOT linked unless you choose to include them. Once linked, the Trading 212 quantity replaces the manual one on the next sync:\n"
                + listed.joined(separator: "\n") + more
        }
        return message
    }

    private func canImportBrokerOnly(_ preview: Trading212ImportPreview) -> Bool {
        guard let previewConfigurationGeneration,
              dataModel.isTrading212PreviewCurrent(preview, generation: previewConfigurationGeneration) else {
            return false
        }
        return preview.rows.contains { row in
            row.conflictStatus == .none &&
                row.instrumentId != nil &&
                (row.quantity ?? 0) > 0
        }
    }

    private var credentialHelpText: String {
        if hasStoredCredentials {
            return "Credentials are stored in Keychain. Fields stay empty for security; paste both values to replace them."
        }
        return "Trading 212 credentials can expose sensitive account data. Stockbar stores them in Keychain only."
    }

    private func credentialPlaceholder(_ label: String) -> String {
        if hasStoredCredentials {
            return "Stored in Keychain - paste new \(label) to replace"
        }
        return "Paste Trading 212 \(label)"
    }

    private var apiKeyBinding: Binding<String> {
        Binding(
            get: { apiKey },
            set: { value in
                guard value != apiKey else { return }
                apiKey = value
                invalidatePreview(statusMessage: "Credentials changed. Run Preview Import again before linking or importing.")
            }
        )
    }

    private var apiSecretBinding: Binding<String> {
        Binding(
            get: { apiSecret },
            set: { value in
                guard value != apiSecret else { return }
                apiSecret = value
                invalidatePreview(statusMessage: "Credentials changed. Run Preview Import again before linking or importing.")
            }
        )
    }

    private func invalidatePreview(statusMessage message: String? = nil) {
        let hadPreview = preview != nil || isPreviewing
        previewRequestGeneration &+= 1
        preview = nil
        previewConfigurationGeneration = nil
        if hadPreview, let message {
            statusMessage = message
        }
    }

    private func secretField(
        label: String,
        text: Binding<String>,
        isVisible: Binding<Bool>,
        placeholder: String
    ) -> some View {
        HStack {
            Text(label)
                .frame(width: 120, alignment: .leading)
            Group {
                if isVisible.wrappedValue {
                    TextField(placeholder, text: text)
                } else {
                    SecureField(placeholder, text: text)
                }
            }
            .textFieldStyle(.roundedBorder)
            // The visible text beside the field, not the placeholder, names it.
            .accessibilityLabel(label)
            Button {
                isVisible.wrappedValue.toggle()
            } label: {
                Image(systemName: isVisible.wrappedValue ? "eye.slash" : "eye")
            }
            .buttonStyle(.borderless)
            .help(isVisible.wrappedValue ? "Hide \(label)" : "Show \(label)")
            .accessibilityLabel(isVisible.wrappedValue ? "Hide \(label)" : "Show \(label)")
        }
    }

    private func loadSettings() {
        settings = settingsStore.load()
        refreshKeychainStatus()
    }

    private func saveSettings(
        _ settingsToSave: Trading212StoredSettings? = nil,
        restartScheduler: Bool = true,
        runImmediately: Bool = false
    ) {
        // What was stored, not the view's copy: a binding has already put the new value there.
        let previous = settingsStore.load()
        let saved = settingsToSave ?? settings
        let accountConfigurationChanged = previous.isEnabled != saved.isEnabled
            || previous.environment != saved.environment
            || previous.accountType != saved.accountType
            || previous.accountLabel != saved.accountLabel
        settingsStore.save(saved)
        if accountConfigurationChanged {
            invalidatePreview(statusMessage: "Trading 212 account settings changed. Run Preview Import again before linking or importing.")
        }
        dataModel.trading212SettingsDidChange(from: previous, to: saved)
        if restartScheduler {
            dataModel.restartTrading212LinkedSyncScheduler(runImmediately: runImmediately)
        }
        refreshKeychainStatus()
    }

    private func saveCredentials() {
        do {
            try credentialStore.save(Trading212AuthConfiguration(apiKey: apiKey, apiSecret: apiSecret), environment: settings.environment)
            apiKey = ""
            apiSecret = ""
            refreshKeychainStatus()
            dataModel.trading212AccountDidChange()
            invalidatePreview(statusMessage: "Trading 212 credentials changed. Run Preview Import again before linking or importing.")
            dataModel.restartTrading212LinkedSyncScheduler(runImmediately: false)
            statusMessage = "Trading 212 credentials saved to Keychain. The fields were cleared intentionally."
        } catch {
            statusMessage = LogRedactor.redact(error.localizedDescription)
        }
    }

    private func clearCredentials() {
        do {
            try credentialStore.delete(environment: settings.environment)
            apiKey = ""
            apiSecret = ""
            refreshKeychainStatus()
            dataModel.trading212AccountDidChange()
            invalidatePreview(statusMessage: "Trading 212 credentials changed. Run Preview Import again before linking or importing.")
            dataModel.restartTrading212LinkedSyncScheduler(runImmediately: false)
            statusMessage = "Trading 212 credentials cleared from Keychain."
        } catch {
            statusMessage = LogRedactor.redact(error.localizedDescription)
        }
    }

    /// Credentials for a test or preview. Typed values are used from memory and are NOT saved
    /// until the request succeeds (or the user presses Save), so a typo never replaces the
    /// working credentials in Keychain.
    private func credentialsForAction() throws -> Trading212ActionCredentials {
        let environment = settings.environment
        return try Trading212ActionCredentials.resolve(apiKey: apiKey, apiSecret: apiSecret) {
            try credentialStore.load(environment: environment)
        }
    }

    /// Saves typed credentials after the broker accepted them.
    @discardableResult
    private func persistValidatedCredentials(_ credentials: Trading212AuthConfiguration, environment: Trading212Environment) -> Bool {
        do {
            try credentialStore.save(credentials, environment: environment)
            apiKey = ""
            apiSecret = ""
            refreshKeychainStatus()
            dataModel.trading212AccountDidChange()
            invalidatePreview(statusMessage: "Trading 212 credentials changed. Run Preview Import again before linking or importing.")
            return true
        } catch {
            statusMessage = LogRedactor.redact(error.localizedDescription)
            return false
        }
    }

    func testConnection() {
        do {
            let action = try credentialsForAction()
            let requestSettings = settings
            saveSettings(restartScheduler: false)
            let requestID = previewRequestGeneration
            let generation = dataModel.trading212PreviewConfigurationGeneration()
            dataModel.suspendTrading212LinkedSyncScheduler()
            isTesting = true
            Task {
                defer {
                    isTesting = false
                    refreshKeychainStatus()
                    dataModel.restartTrading212LinkedSyncScheduler(runImmediately: false)
                }
                let result = await coordinator.testConnection(settings: requestSettings, credentials: action.credentials)
                guard requestID == previewRequestGeneration,
                      generation == dataModel.trading212PreviewConfigurationGeneration() else {
                    statusMessage = "Trading 212 settings or credentials changed during the test. Run Test Connection again."
                    return
                }
                let save = result.accountDataAvailable && action.isUnsaved
                if save, !persistValidatedCredentials(action.credentials, environment: requestSettings.environment) {
                    return
                }
                let savedNote = save ? " Credentials saved to Keychain." : ""
                statusMessage = "\(result.environment.displayName): \(result.safeMessage) Positions: \(result.positionCount).\(savedNote)"
            }
        } catch {
            statusMessage = LogRedactor.redact(error.localizedDescription)
        }
    }

    private func previewImport() {
        do {
            let action = try credentialsForAction()
            let requestSettings = settings
            saveSettings(restartScheduler: false)
            invalidatePreview()
            let requestID = previewRequestGeneration
            let requestConfigurationGeneration = dataModel.trading212PreviewConfigurationGeneration()
            dataModel.suspendTrading212LinkedSyncScheduler()
            let existingManualHoldings = dataModel.realTimeTrades.map { manualHoldingSnapshot(from: $0) }
            isPreviewing = true
            Task {
                defer {
                    isPreviewing = false
                    refreshKeychainStatus()
                    dataModel.restartTrading212LinkedSyncScheduler(runImmediately: false)
                }
                do {
                    let result = try await coordinator.preview(
                        settings: requestSettings,
                        credentials: action.credentials,
                        existingManualHoldings: existingManualHoldings
                    )
                    guard requestID == previewRequestGeneration else {
                        statusMessage = "Trading 212 settings or credentials changed while Preview Import was running. Run it again."
                        return
                    }

                    guard dataModel.isTrading212PreviewCurrent(
                        result,
                        generation: requestConfigurationGeneration,
                        credentialFingerprint: action.credentials.credentialFingerprint
                    ) else {
                        statusMessage = "Trading 212 account settings changed while Preview Import was running. Run it again."
                        return
                    }

                    if action.isUnsaved,
                       !persistValidatedCredentials(action.credentials, environment: requestSettings.environment) {
                        return
                    }

                    let storedConfigurationGeneration = dataModel.trading212PreviewConfigurationGeneration()
                    guard dataModel.isTrading212PreviewCurrent(
                        result,
                        generation: storedConfigurationGeneration,
                        credentialFingerprint: action.credentials.credentialFingerprint
                    ) else {
                        statusMessage = "Trading 212 account settings changed while Preview Import was running. Run it again."
                        return
                    }

                    preview = result
                    previewConfigurationGeneration = storedConfigurationGeneration
                    statusMessage = "Preview loaded from \(requestSettings.environment.displayName). Rows: \(result.rows.count)."
                } catch {
                    statusMessage = LogRedactor.redact(error.localizedDescription)
                }
            }
        } catch {
            statusMessage = LogRedactor.redact(error.localizedDescription)
        }
    }

    private func linkMatchedHoldings(includeQuantityMismatches: Bool) {
        guard let preview,
              let previewConfigurationGeneration,
              dataModel.isTrading212PreviewCurrent(preview, generation: previewConfigurationGeneration) else {
            invalidatePreview()
            statusMessage = "Run Preview Import before linking broker holdings."
            return
        }

        // Exact matches only unless the user explicitly chose to include differing quantities.
        let selection = Trading212LinkSelection(preview: preview)
        let previewToLink = includeQuantityMismatches ? preview : selection.exactMatchesOnlyPreview

        isLinking = true
        Task {
            do {
                let result = try await dataModel.linkMatchedTrading212Holdings(
                    from: previewToLink,
                    expectedConfigurationGeneration: previewConfigurationGeneration
                )
                let skipped = includeQuantityMismatches ? 0 : selection.mismatches.count
                let skippedNote = skipped > 0 ? " \(skipped) holding(s) with a different quantity were not linked." : ""
                statusMessage = "Linked \(result.linkedCount) matched Trading 212 holding(s). Broker-only rows were not imported.\(skippedNote)"
                dataModel.restartTrading212LinkedSyncScheduler(runImmediately: false)
            } catch {
                statusMessage = LogRedactor.redact(error.localizedDescription)
            }
            isLinking = false
        }
    }

    private func importBrokerOnlyHoldings() {
        guard let preview,
              let previewConfigurationGeneration,
              dataModel.isTrading212PreviewCurrent(preview, generation: previewConfigurationGeneration) else {
            invalidatePreview()
            statusMessage = "Run Preview Import before importing broker-only holdings."
            return
        }

        isImportingBrokerOnly = true
        Task {
            do {
                let result = try await dataModel.importBrokerOnlyTrading212Holdings(
                    from: preview,
                    expectedConfigurationGeneration: previewConfigurationGeneration
                )
                statusMessage = result.userMessage
                invalidatePreview()
            } catch {
                statusMessage = LogRedactor.redact(error.localizedDescription)
            }
            isImportingBrokerOnly = false
            refreshKeychainStatus()
        }
    }

    private func syncLinkedHoldings() {
        saveSettings(restartScheduler: false)
        dataModel.suspendTrading212LinkedSyncScheduler()
        isSyncing = true
        Task {
            do {
                let result = try await dataModel.syncLinkedTrading212Holdings(reason: "settings-manual")
                statusMessage = result.userMessage
            } catch {
                statusMessage = LogRedactor.redact(error.localizedDescription)
            }
            isSyncing = false
            refreshKeychainStatus()
            dataModel.restartTrading212LinkedSyncScheduler(runImmediately: false)
        }
    }

    private func reconcileHoldings() {
        saveSettings(restartScheduler: false)
        dataModel.suspendTrading212LinkedSyncScheduler()
        isReconcilingHoldings = true
        Task {
            do {
                let result = try await dataModel.reconcileTrading212Holdings(reason: "settings-manual-reconcile")
                statusMessage = result.userMessage
            } catch {
                statusMessage = "\(LogRedactor.redact(error.localizedDescription)) No holdings were changed."
            }
            isReconcilingHoldings = false
            refreshKeychainStatus()
            dataModel.restartTrading212LinkedSyncScheduler(runImmediately: false)
        }
    }

    private func refreshKeychainStatus() {
        let storageState = credentialStore.storageState(environment: settings.environment)
        hasStoredCredentials = storageState.hasCredentials
        switch storageState {
        case .currentSingleItem:
            keychainStatus = "\(settings.environment.displayName) stored"
        case .legacySplitItems:
            keychainStatus = "Stored in older format - test/sync once or re-save to upgrade"
        case .notStored:
            keychainStatus = "Not stored"
        }
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<Trading212StoredSettings, Value>) -> Binding<Value> {
        Binding(
            get: { settings[keyPath: keyPath] },
            set: { newValue in
                var updatedSettings = settings
                updatedSettings[keyPath: keyPath] = newValue
                settings = updatedSettings
                saveSettings(updatedSettings, runImmediately: false)
            }
        )
    }

    /// Turning deletion on can remove holdings at the next sync, so it is
    /// confirmed first. Turning it off applies at once.
    private var deleteMissingBinding: Binding<Bool> {
        Binding(
            get: { settings.deleteMissingLinkedHoldings },
            set: { enabled in
                if enabled {
                    confirmingDeleteMissing = true
                } else {
                    binding(\.deleteMissingLinkedHoldings).wrappedValue = false
                }
            }
        )
    }

    private func permissionColor(_ requirement: Trading212PermissionRequirement) -> Color {
        switch requirement {
        case .required: return .red
        case .recommended: return .blue
        case .optionalFuture: return .secondary
        case .neverRequired: return .green
        }
    }

    private func format(_ value: Double?) -> String {
        guard let value else {
            return "-"
        }
        return String(format: "%.2f", value)
    }

    private func formatSigned(_ value: Double?) -> String {
        guard let value else {
            return "-"
        }
        return String(format: "%+.2f", value)
    }

    private func matchLabel(_ row: Trading212ImportPreviewRow) -> String {
        switch row.conflictStatus {
        case .none: return "Broker only"
        case .manualHoldingMatch: return "Manual match"
        case .manualQuantityMismatch: return "Qty differs"
        case .manualWatchlistMatch: return "Watchlist match"
        case .duplicateManualMatches: return "Multiple manual (+\(row.additionalManualMatchCount))"
        case .unresolvedInstrument: return "Needs review"
        }
    }

    private func matchColor(_ status: Trading212PreviewConflictStatus) -> Color {
        switch status {
        case .manualHoldingMatch: return .green
        case .none: return .primary
        case .manualQuantityMismatch, .manualWatchlistMatch, .duplicateManualMatches, .unresolvedInstrument:
            return .orange
        }
    }

    private func manualHoldingSnapshot(from realTimeTrade: RealTimeTrade) -> Trading212ManualHoldingSnapshot {
        let trade = realTimeTrade.trade
        let displayName = realTimeTrade.realTimeInfo.shortName.isEmpty ? nil : realTimeTrade.realTimeInfo.shortName
        return Trading212ManualHoldingSnapshot(
            symbol: trade.name,
            displayName: displayName,
            quantity: trade.position.unitSize,
            averageCost: finite(trade.position.positionAvgCost),
            currency: trade.position.currency ?? trade.position.costCurrency ?? realTimeTrade.realTimeInfo.currency,
            isWatchlistOnly: trade.isWatchlistOnly
        )
    }

    private func finite(_ value: Double) -> Double? {
        value.isFinite ? value : nil
    }
}

/// Which preview rows a "link matched holdings" action would touch.
struct Trading212LinkSelection {
    let preview: Trading212ImportPreview

    /// Rows whose manual holding has the same quantity as the broker position.
    var exactMatches: [Trading212ImportPreviewRow] {
        preview.rows.filter { $0.conflictStatus == .manualHoldingMatch }
    }

    /// Rows matched to a manual holding with a different quantity.
    var mismatches: [Trading212ImportPreviewRow] {
        preview.rows.filter { $0.conflictStatus == .manualQuantityMismatch }
    }

    /// The preview reduced to exact matches, safe to hand to the link store.
    var exactMatchesOnlyPreview: Trading212ImportPreview {
        Trading212ImportPreview(
            account: preview.account,
            accountSummary: preview.accountSummary,
            rows: exactMatches,
            metadataAvailable: preview.metadataAvailable,
            generatedAt: preview.generatedAt,
            warnings: preview.warnings
        )
    }
}

/// Credentials chosen for a Test or Preview action, resolved without touching storage.
struct Trading212ActionCredentials: Equatable {
    let credentials: Trading212AuthConfiguration
    /// True when the credentials were typed and have not been saved yet.
    let isUnsaved: Bool

    /// Uses typed values when either field is filled (validating them), otherwise `loadStored`.
    static func resolve(
        apiKey: String,
        apiSecret: String,
        loadStored: () throws -> Trading212AuthConfiguration
    ) throws -> Trading212ActionCredentials {
        if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            !apiSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let typed = Trading212AuthConfiguration(apiKey: apiKey, apiSecret: apiSecret)
            _ = try Trading212AuthHeaderBuilder().authorizationHeader(for: typed)
            return Trading212ActionCredentials(credentials: typed.normalized, isUnsaved: true)
        }
        return Trading212ActionCredentials(credentials: try loadStored(), isUnsaved: false)
    }
}
