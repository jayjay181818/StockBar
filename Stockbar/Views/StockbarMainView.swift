import AppKit
import Combine
import SwiftUI

/// The main window: a see-through backing, the floating sidebar panel and the
/// page. The sidebar is drawn by the app (see `StockbarSidebar`), because this
/// AppKit-hosted window gets no floating sidebar from the system.
@MainActor
struct StockbarMainView: View {
    let dataModel: DataModel
    let navigationState: StockbarMainNavigationState
    @AppStorage("appearanceMode", store: StockbarRuntimeStorage.userDefaults) private var appearanceMode = "system"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isRefreshing = false

    init(dataModel: DataModel, navigationState: StockbarMainNavigationState? = nil) {
        self.dataModel = dataModel
        self.navigationState = navigationState ?? StockbarMainNavigationState()
    }

    var body: some View {
        let sidebarHidden = navigationState.isSidebarHidden
        HStack(spacing: 0) {
            if !sidebarHidden {
                StockbarSidebar(
                    navigationState: navigationState,
                    groups: StockbarSidebarModel.groups(dimmed: dimmedSections, new: navigationState.newSections),
                    footer: footerInputs,
                    isRefreshing: isRefreshing,
                    refresh: refresh
                )
                .onAppear { navigationState.sidebarAppeared(at: Date()) }
                .task(id: navigationState.nextBadgeExpiry) {
                    guard let expiry = navigationState.nextBadgeExpiry else { return }
                    while expiry > Date() {
                        do {
                            try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
                        } catch {
                            return
                        }
                    }
                    navigationState.expireBadges(at: Date())
                }
                .frame(width: StockbarShell.sidebarWidth)
                .padding(.leading, StockbarShell.panelInset)
                .padding(.vertical, StockbarShell.panelInset)
                .transition(.move(edge: .leading).combined(with: .opacity))
            }
            // Beside the panel, a page starts level with the traffic lights, as in the
            // mock-ups. With the sidebar hidden it starts below the top strip, so
            // nothing slides under the traffic lights.
            detailColumn
                .padding(.top, sidebarHidden ? StockbarShell.topStripHeight : 12)
        }
        .onAppear { navigationState.visitSelectedSection() }
        .ignoresSafeArea(edges: .top)
        .background {
            StockbarWindowBackground()
                .ignoresSafeArea()
        }
        .background {
            // ⌘R refreshes whether or not the sidebar, and its refresh button, is showing.
            Button("Refresh Prices", action: refresh)
                .keyboardShortcut("r", modifiers: .command)
                .disabled(isRefreshing)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .animation(StockbarMotion.animation(StockbarMotion.standard, reduceMotion: reduceMotion), value: sidebarHidden)
        // The window's minimum, 1060 by 680, is set by its controller.
        .preferredColorScheme(appearanceMode == "light" ? .light : appearanceMode == "dark" ? .dark : nil)
        .stockbarRollingDigitsSetting()
        // The main window only: macOS draws the menu-bar popovers' backing.
        .stockbarGlassEffectsSetting()
    }

    // Pin each page to the column's exact size. Pages that fill the
    // height without their own scroll view (Holdings, Diagnostics)
    // otherwise take their ideal height and overflow the window.
    private var detailColumn: some View {
        GeometryReader { proxy in
            ZStack {
                detail
                    .id(navigationState.selectedSection)
                    .transition(.stockbarPage(reduceMotion: reduceMotion))
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .animation(StockbarMotion.animation(StockbarMotion.standard, reduceMotion: reduceMotion),
                       value: navigationState.selectedSection)
        }
    }

    private func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        Task {
            await dataModel.refreshNow()
            isRefreshing = false
        }
    }

    /// What the sidebar footer says, read from the status the app already has.
    /// Nothing here makes a request.
    private var footerInputs: StockbarSidebarFooterStatus.Inputs {
        let snapshotTime = dataModel.folyncPortfolioSnapshot.flatMap { FolyncSupplementalDateParser.instant($0.generatedAt) }
        return StockbarSidebarFooterStatus.Inputs(
            sourceTitle: portfolioSourceTitle,
            sourceIcon: dataModel.isFolyncPortfolioActive ? "link" : "internaldrive",
            sourceHelp: dataModel.isFolyncPortfolioActive ? dataModel.folyncConnectionState.message : portfolioSourceTitle,
            isFolyncActive: dataModel.isFolyncPortfolioActive,
            connection: dataModel.folyncConnectionState,
            failureCategory: dataModel.folyncLastPollFailureCategory,
            savedAt: snapshotTime ?? dataModel.folyncLastCheckedAt,
            lastUpdate: lastPriceUpdate
        )
    }

    /// Pages whose data only a Folync portfolio has are dimmed for any other
    /// source; Income too when it cannot ask Yahoo. Nothing here asks anything.
    private var dimmedSections: [StockbarMainSection: String] {
        StockbarMainSection.dimmedSections(isFolyncPortfolioActive: dataModel.isFolyncPortfolioActive,
                                           isFolyncEnabled: dataModel.isFolyncEnabled,
                                           localIncomeAvailable: InstrumentEventsService.canAnswer)
    }

    private var portfolioSourceTitle: String {
        switch dataModel.displayValuationSource {
        case .folyncProvided: "Folync portfolio"
        case .brokerProvided: "Trading 212"
        case .localCalculationFallback, .marketDataFallback: "Local portfolio"
        }
    }

    private var lastPriceUpdate: Date? {
        StockbarRelativeTime.latest(dataModel.realTimeTrades
            .filter { !SymbolMetadata.isBenchmarkSymbol($0.trade.name) }
            .map { $0.realTimeInfo.lastUpdateTime })
    }

    @ViewBuilder
    private var detail: some View {
        switch navigationState.selectedSection {
        case .overview:
            StockbarOverviewView(dataModel: dataModel, navigationState: navigationState)
        case .holdings:
            StockbarHoldingsView(dataModel: dataModel)
        case .activity:
            StockbarActivityView(dataModel: dataModel)
        case .charts:
            VStack(alignment: .leading, spacing: StockbarLayout.sectionSpacing) {
                StockbarPageHeader(StockbarMainSection.charts.title,
                                   subtitle: "Portfolio value, gains and individual stocks over time.")
                PerformanceChartView(availableSymbols: availableSymbols, dataModel: dataModel)
            }
            .stockbarPage()
        case .income:
            StockbarIncomeView(dataModel: dataModel)
        case .calendar:
            StockbarCalendarView(dataModel: dataModel)
        case .trades:
            StockbarTradesView(isFolyncPortfolio: dataModel.isFolyncPortfolioActive) {
                StockbarSettingsView.showConnectionsTab()
                navigationState.selectedSection = .settings
            }
        case .risk:
            RiskAnalyticsView(dataModel: dataModel)
        case .allocation:
            PortfolioAnalyticsView(dataModel: dataModel)
        case .alerts:
            PriceAlertManagementView(dataModel: dataModel)
        case .backups:
            StockbarBackupsView(dataModel: dataModel)
        case .dataHealth:
            StockbarDataHealthView(dataModel: dataModel)
        case .diagnostics:
            StockbarDiagnosticsView()
        case .settings:
            StockbarSettingsView(dataModel: dataModel) { section in
                navigationState.selectedSection = section
            }
        }
    }

    private var availableSymbols: [String] {
        // One entry per ticker: the same one held in two accounts would
        // otherwise give two rows the same identity.
        var seen = Set<String>()
        return dataModel.realTimeTrades
            .map(\.trade.name)
            .filter { !$0.isEmpty && !SymbolMetadata.isBenchmarkSymbol($0) && seen.insert($0).inserted }
    }
}

@MainActor
@Observable
final class StockbarMainNavigationState {
    static let selectedSectionKey = "mainWindow.selectedSection"
    static let sidebarHiddenKey = "mainWindow.sidebarHidden"

    var selectedSection: StockbarMainSection {
        didSet {
            defaults.set(selectedSection.rawValue, forKey: Self.selectedSectionKey)
            visitSelectedSection()
        }
    }
    /// View → Hide Sidebar. Remembered across launches.
    var isSidebarHidden: Bool {
        didSet { defaults.set(isSidebarHidden, forKey: Self.sidebarHiddenKey) }
    }
    private let defaults: UserDefaults

    init(selectedSection: StockbarMainSection? = nil, defaults: UserDefaults = StockbarRuntimeStorage.userDefaults) {
        self.defaults = defaults
        self.selectedSection = selectedSection
            ?? defaults.string(forKey: Self.selectedSectionKey).flatMap(StockbarMainSection.init(rawValue:))
            ?? .overview
        self.isSidebarHidden = Self.storedSidebarHidden(in: defaults)
    }

    private var badgeExpiries: [StockbarMainSection: Date] = [:]
    var newSections: Set<StockbarMainSection> { Set(badgeExpiries.keys) }
    var nextBadgeExpiry: Date? { badgeExpiries.values.min() }

    // Initial selection may be overridden by a window command before the view appears.
    func visitSelectedSection() {
        guard StockbarMainSection.newSections.contains(selectedSection) else { return }
        defaults.set(true, forKey: "mainWindow.newBadge.\(selectedSection.rawValue).visited")
        badgeExpiries.removeValue(forKey: selectedSection)
    }

    func sidebarAppeared(at now: Date) {
        var pending: [StockbarMainSection: Date] = [:]
        for section in StockbarMainSection.newSections where section != selectedSection {
            let key = "mainWindow.newBadge.\(section.rawValue)"
            guard !defaults.bool(forKey: key + ".visited") else { continue }
            let expiryKey = key + ".expires"
            let expiry: Date
            if let stored = defaults.object(forKey: expiryKey) as? Date {
                expiry = stored
            } else {
                expiry = now.addingTimeInterval(14 * 24 * 60 * 60)
                defaults.set(expiry, forKey: expiryKey)
            }
            if expiry > now { pending[section] = expiry }
        }
        badgeExpiries = pending
    }

    func expireBadges(at now: Date) {
        badgeExpiries = badgeExpiries.filter { $0.value > now }
    }

    /// Whether the sidebar was last hidden; read by the View menu before any window exists.
    static func storedSidebarHidden(in defaults: UserDefaults = StockbarRuntimeStorage.userDefaults) -> Bool {
        defaults.bool(forKey: sidebarHiddenKey)
    }

    func toggleSidebar() {
        isSidebarHidden.toggle()
    }
}

/// One group of sidebar entries, under its heading.
struct StockbarSidebarGroup: Identifiable, Equatable {
    let title: String
    let sections: [StockbarMainSection]
    var id: String { title }
}

enum StockbarMainSection: String, CaseIterable, Identifiable {
    case overview
    case holdings
    case activity
    case charts
    case income
    case calendar
    case trades
    case risk
    case allocation
    case alerts
    case backups
    case dataHealth
    case diagnostics
    case settings

    var id: String { rawValue }

    /// The sidebar's groups, top to bottom. The sidebar, the View menu and
    /// ⌘1 to ⌘9 are all built from this one list, so they cannot drift apart.
    /// A section is listed only once its page exists.
    static let sidebarGroups: [StockbarSidebarGroup] = [
        StockbarSidebarGroup(title: "Portfolio", sections: [.overview, .holdings, .activity, .alerts]),
        StockbarSidebarGroup(title: "Analysis", sections: [.charts, .income, .calendar, .trades, .risk, .allocation]),
        StockbarSidebarGroup(title: "System", sections: [.dataHealth, .backups, .diagnostics, .settings])
    ]

    /// Sections drawn with the "New" badge.
    static let newSections: Set<StockbarMainSection> = [.activity, .income, .calendar, .trades]

    /// Sections whose data only a Folync portfolio has: dimmed, with this
    /// reason, for any other source. Income is not one: a local or Trading 212
    /// portfolio gets an estimate from Yahoo's record.
    static let folyncOnlySections: Set<StockbarMainSection> = [.activity, .trades]
    static let needsFolyncReason = "Needs a Folync portfolio"

    /// Which entries are dimmed, and why. A Folync portfolio dims nothing.
    /// Otherwise the Folync-only pages are dimmed, and Income is dimmed while
    /// Folync is enabled but its portfolio is not loaded yet (the page is
    /// Folync's then), or when Yahoo cannot be asked (`localIncomeAvailable`
    /// false: live market data off and no acceptance fixture). Calendar's
    /// dividends are Income's, so it follows Income's rule exactly.
    static func dimmedSections(isFolyncPortfolioActive: Bool, isFolyncEnabled: Bool,
                               localIncomeAvailable: Bool) -> [StockbarMainSection: String] {
        guard !isFolyncPortfolioActive else { return [:] }
        var dimmed = folyncOnlySections.reduce(into: [StockbarMainSection: String]()) { $0[$1] = needsFolyncReason }
        if isFolyncEnabled {
            dimmed[.income] = needsFolyncReason
        } else if !localIncomeAvailable {
            dimmed[.income] = StockbarLocalIncomeModel.notAllowedReason
        }
        dimmed[.calendar] = dimmed[.income]
        return dimmed
    }

    /// Every entry in sidebar order, top to bottom.
    static var sidebarOrder: [StockbarMainSection] {
        sidebarGroups.flatMap(\.sections)
    }

    /// The number of the ⌘-number shortcut: the first nine entries in sidebar order.
    var shortcutNumber: Int? {
        guard let index = Self.sidebarOrder.firstIndex(of: self), index < 9 else { return nil }
        return index + 1
    }

    var title: String {
        switch self {
        case .overview: "Overview"
        case .holdings: "Holdings"
        case .activity: "Activity"
        case .charts: "Charts"
        case .income: "Income"
        case .calendar: "Calendar"
        case .trades: "Trades"
        case .risk: "Risk"
        case .allocation: "Allocation"
        case .alerts: "Alerts"
        case .backups: "Backups"
        case .dataHealth: "Data Health"
        case .diagnostics: "Diagnostics"
        case .settings: "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .overview: "chart.xyaxis.line"
        case .holdings: "tablecells"
        case .activity: "list.bullet"
        case .charts: "chart.line.uptrend.xyaxis"
        case .income: "dollarsign.circle"
        case .calendar: "calendar"
        case .trades: "arrow.left.arrow.right"
        case .risk: "waveform.path.ecg"
        case .allocation: "chart.pie"
        case .alerts: "bell"
        case .backups: "clock.arrow.circlepath"
        case .dataHealth: "externaldrive.badge.checkmark"
        case .diagnostics: "stethoscope"
        case .settings: "gearshape"
        }
    }
}

@MainActor
private struct StockbarHoldingsView: View {
    let dataModel: DataModel
    private let currencyConverter = CurrencyConverter.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var searchText = ""
    @State private var isEditing = false
    /// The row "Add Holding" just made, so the table can scroll to it and put
    /// the cursor in its symbol field instead of leaving it off screen.
    @State private var newlyAddedHoldingID: UUID?
    @State private var selectedHoldingID: UUID?
    @State private var sortOrder: [KeyPathComparator<HoldingsTableRow>] = []
    /// Amounts or percentages in both the Today and Total gain columns.
    @AppStorage(HoldingsGainDisplayMode.storageKey, store: StockbarRuntimeStorage.userDefaults)
    private var gainDisplayMode = HoldingsGainDisplayMode.defaultValue
    @State private var pendingRemoval: PendingHoldingRemoval?

    private struct PendingHoldingRemoval: Identifiable {
        let id: UUID
        let symbol: String
    }

    /// Search by ticker or by company name.
    private static func matches(_ trade: RealTimeTrade, search: String) -> Bool {
        if trade.trade.name.localizedCaseInsensitiveContains(search) { return true }
        if let label = trade.displayLabel, label.localizedCaseInsensitiveContains(search) { return true }
        return trade.realTimeInfo.shortName.localizedCaseInsensitiveContains(search)
    }

    private var visibleIndices: [Int] {
        dataModel.realTimeTrades.indices.filter {
            !SymbolMetadata.isBenchmarkSymbol(dataModel.realTimeTrades[$0].trade.name)
                && (searchText.isEmpty || Self.matches(dataModel.realTimeTrades[$0], search: searchText))
        }
    }

    private var trackedTrades: [RealTimeTrade] {
        dataModel.realTimeTrades.filter { !SymbolMetadata.isBenchmarkSymbol($0.trade.name) }
    }

    private var canEditPortfolio: Bool {
        !dataModel.isFolyncPortfolioActive && !dataModel.portfolioLoadFailed && dataModel.linkedHoldingSymbols != nil
    }

    private var recoveryBannerMessage: String? {
        guard dataModel.portfolioLoadFailed else { return nil }
        let storeState = CoreDataStack.shared.storeLoadState
        if let guidance = storeState.unavailableStoreRecoveryGuidance {
            return guidance
        }
        switch storeState {
        case .loaded:
            return "Stockbar opened the local database but could not read your saved holdings. Editing is paused to protect them. A valid JSON backup can replace the unreadable holdings in this open database."
        case .notLoaded:
            return "Stockbar has not finished opening the local database. Editing is paused while the saved holdings are checked."
        case .failedAndBackedUp, .failedBackup:
            return nil
        }
    }

    private var subtitle: String {
        if dataModel.portfolioLoadFailed {
            switch CoreDataStack.shared.storeLoadState {
            case .failedAndBackedUp, .failedBackup:
                return "The local database could not be opened. Editing is paused while its files are recovered."
            case .loaded:
                return dataModel.portfolioLoadFailureDetail.map { "\($0) Editing is paused to protect your saved holdings." }
                    ?? "The database opened, but Stockbar could not read your saved holdings. Editing is paused to protect them."
            case .notLoaded:
                return "Your saved holdings could not be loaded. Editing is paused while the database is checked."
            }
        }
        if !dataModel.isFolyncPortfolioActive && dataModel.linkedHoldingSymbols == nil {
            return "Editing is paused until Stockbar can verify your Trading 212 links."
        }
        return dataModel.isFolyncPortfolioActive
            ? "Read-only Folync holdings. Visibility and alerts remain local to Stockbar."
            : "Positions, cost basis, menu bar visibility and watchlist status."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            StockbarPageHeader(
                "Holdings",
                subtitle: subtitle
            ) {
                HStack(spacing: 10) {
                    if canEditPortfolio {
                        Button {
                            setEditing(!isEditing)
                        } label: {
                            Label(isEditing ? "Done" : "Edit", systemImage: isEditing ? "checkmark" : "pencil")
                        }
                        .controlSize(.large)
                        .help(isEditing ? "Finish editing" : "Edit units, cost, currency and order")
                    }
                    // Shown only when it can be used: a prominent button that is
                    // always disabled reads as something broken.
                    if canEditPortfolio {
                        Button(action: addHolding) {
                            Label("Add Holding", systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                }
            }

            if let recoveryBannerMessage {
                StockbarNotice(message: recoveryBannerMessage)
                    .accessibilityLabel("Portfolio recovery: \(recoveryBannerMessage)")
            }

            if let coverage = dataModel.calculateDisplayPortfolioSummary().coverageNotice {
                StockbarNotice(message: coverage)
            }
            if currencyConverter.isUsingFallbackRates {
                // Converted values are estimates until a live FX refresh lands —
                // never present them as if they were live figures.
                StockbarNotice(message: "Live exchange rates unavailable — converted values are approximate.")
                    .accessibilityLabel("Warning: live exchange rates unavailable, converted values are approximate")
            }

            StockbarMetricStrip {
                let netValue = dataModel.calculateNetValue()
                StockbarMetricTile(
                    title: "Net value",
                    value: HoldingsCurrencyFormatter.amount(netValue.amount, currency: netValue.currency),
                    detail: HoldingsText.netValueDetail(
                        currency: netValue.currency,
                        usdAmount: HoldingsSummaryAmountFormatter.usdSecondaryAmount(for: netValue, dataModel: dataModel)
                    ),
                    systemImage: "banknote"
                )
                let gains = dataModel.calculateNetGains()
                StockbarMetricTile(
                    title: "Total gains",
                    value: HoldingsCurrencyFormatter.signedAmount(gains.amount, currency: gains.currency),
                    detail: HoldingsText.gainsDetail(
                        source: dataModel.netGainsSource,
                        currency: gains.currency,
                        usdAmount: HoldingsSummaryAmountFormatter.usdSecondaryAmount(for: gains, dataModel: dataModel)
                    ),
                    systemImage: "chart.line.uptrend.xyaxis",
                    valueColor: StockbarPalette.signedOnSurface(gains.amount, neutral: .primary)
                )
                StockbarMetricTile(
                    title: "Tracked symbols",
                    value: "\(trackedTrades.count)",
                    detail: trackedSymbolsDetail,
                    systemImage: "list.bullet"
                )
            }
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 12) {
                StockbarSearchField(text: $searchText, prompt: "Search holdings")
                    .frame(maxWidth: 320)
                if !searchText.isEmpty {
                    Text("\(visibleIndices.count) of \(trackedTrades.count)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
                if isEditing && canEditPortfolio {
                    Label("Editing — changes save automatically", systemImage: "pencil.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .transition(.opacity)
                } else {
                    // Only the read-only table has the Today and Total gain columns.
                    StockbarSegmentedControl("Show gains as", selection: $gainDisplayMode,
                                             options: HoldingsGainDisplayMode.allCases) { $0.title }
                        .help("Show the Today and Total gain columns as amounts or as percentages")
                        .transition(.opacity)
                }
            }

            ZStack {
                if isEditing && canEditPortfolio {
                    holdingsTable
                        .transition(.opacity)
                } else {
                    compactTable
                        .transition(.opacity)
                }
            }
            // Let the table shrink with the window instead of pushing the
            // page taller than it.
            .frame(minHeight: 220, maxHeight: .infinity)
        }
        .padding(StockbarLayout.pageInsets)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .confirmationDialog(
            "Remove \(pendingRemoval?.symbol ?? "holding")?",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            presenting: pendingRemoval
        ) { removal in
            Button("Remove", role: .destructive) { remove(id: removal.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The holding and its menu bar item will be removed from your portfolio.")
        }
    }

    private var trackedSymbolsDetail: String {
        let watchlist = trackedTrades.filter(\.trade.isWatchlistOnly).count
        let owned = trackedTrades.count - watchlist
        return watchlist == 0 ? "\(owned) held" : "\(owned) held · \(watchlist) watchlist"
    }

    /// The line under the read-only table.
    private var footer: some View {
        let watchlist = trackedTrades.filter(\.trade.isWatchlistOnly).count
        let text = HoldingsText.footer(
            held: trackedTrades.count - watchlist,
            watchlist: watchlist,
            weightIsFolyncs: dataModel.isFolyncPortfolioActive
        )
        return Group {
            if let text {
                Text(text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
        }
    }

    /// The visible rows with their weights, each worked out against one net value.
    private var tableRows: [HoldingsTableRow] {
        let netValue = dataModel.calculateNetValue()
        return visibleIndices.map { index in
            let trade = dataModel.realTimeTrades[index]
            return HoldingsTableRow(trade: trade, weight: dataModel.calculatePositionWeight(for: trade, netValue: netValue))
        }
    }

    private func rowSentence(_ row: HoldingsTableRow, mode gainDisplayMode: HoldingsGainDisplayMode) -> String {
        let trade = row.trade
        let value = dataModel.calculatePositionValue(for: trade)
        let summary = dataModel.calculatePositionProfitLoss(for: trade)
        return HoldingsText.rowSentence(HoldingsText.RowFigures(
            symbol: trade.trade.name,
            name: trade.displayLabel ?? trade.realTimeInfo.shortName,
            isWatchlist: trade.trade.isWatchlistOnly,
            price: priceText(trade),
            value: HoldingsCurrencyFormatter.amount(value.amount, currency: value.currency),
            weight: row.weight,
            today: HoldingsText.gain(amount: summary.dayAmount, percent: summary.dayPercent,
                                     currency: summary.currency, mode: gainDisplayMode),
            // The same sign the cell is coloured by.
            todaySign: HoldingsCurrencyFormatter.displayedSign(of: summary.dayAmount, currency: summary.currency),
            totalGain: HoldingsText.gain(amount: summary.totalAmount, percent: summary.totalPercent,
                                         currency: summary.currency, mode: gainDisplayMode),
            totalSign: HoldingsCurrencyFormatter.displayedSign(of: summary.totalAmount, currency: summary.currency)
        ))
    }

    private func priceText(_ trade: RealTimeTrade) -> String {
        HoldingsCurrencyFormatter.amount(trade.realTimeInfo.getCurrentDisplayPrice(),
                                         currency: trade.realTimeInfo.currency ?? "")
    }

    private func setEditing(_ editing: Bool) {
        withAnimation(StockbarMotion.animation(StockbarMotion.standard, reduceMotion: reduceMotion)) {
            isEditing = editing
        }
    }

    private func addHolding() {
        searchText = ""
        setEditing(true)
        let added = emptyRealTimeTrade()
        dataModel.realTimeTrades.append(added)
        dataModel.persistPortfolioAfterUserEdit(allowEmptyPortfolio: true)
        newlyAddedHoldingID = added.id
    }

    private var compactTable: some View {
        VStack(spacing: 0) {
            readOnlyTable
            footer
        }
        .clipShape(RoundedRectangle(cornerRadius: StockbarLayout.cardRadius, style: .continuous))
        .stockbarSurface(.card, cornerRadius: StockbarLayout.cardRadius)
    }

    private var readOnlyTable: some View {
        Table(tableRows.sorted(using: sortOrder),
              selection: $selectedHoldingID, sortOrder: $sortOrder) {
            // Every column fits the card at the window's minimum width; at wider
            // sizes the columns share the extra room. The name line truncates.
            TableColumn("Instrument", value: \.trade.trade.name) { row in
                let trade = row.trade
                HStack(spacing: 6) {
                    InstrumentLogo(symbol: trade.trade.name, size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(trade.trade.name).fontWeight(.semibold)
                            if trade.trade.isWatchlistOnly {
                                Text("Watchlist")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .stockbarPill()
                            }
                        }
                        let name = trade.displayLabel ?? trade.realTimeInfo.shortName
                        if !name.isEmpty && name != trade.trade.name {
                            Text(name)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .padding(.vertical, 4)
                }
                // The row reads as one sentence; the figures' own cells stay quiet.
                .modifier(HoldingsRowSentence { rowSentence(row, mode: $0) })
            }.width(min: 90, ideal: 120)
            TableColumn("Price", value: \.trade.realTimeInfo.currentPrice) { row in
                Text(priceText(row.trade))
                    .monospacedDigit()
                    .accessibilityHidden(true)
            }.width(min: 70, ideal: 80)
            .alignment(.numeric)
            TableColumn("Value") { row in
                let trade = row.trade
                Group {
                    if trade.trade.isWatchlistOnly {
                        // No position: a $0.00 value would read as a real holding.
                        Text(HoldingsWeight.unknownText).foregroundStyle(.secondary).help("Watchlist only")
                    } else {
                        let value = dataModel.calculatePositionValue(for: trade)
                        Text(HoldingsCurrencyFormatter.amount(value.amount, currency: value.currency))
                            .monospacedDigit()
                    }
                }
                .accessibilityHidden(true)
            }.width(min: 80, ideal: 95)
            .alignment(.numeric)
            TableColumn("Weight", value: \.weightSortKey) { row in
                Text(HoldingsWeight.text(row.weight))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }.width(min: 52, ideal: 60)
            .alignment(.numeric)
            TableColumn("Today") { row in
                ProfitLossCell(summary: dataModel.calculatePositionProfitLoss(for: row.trade), kind: .day)
            }.width(min: 72, ideal: 85)
            .alignment(.numeric)
            TableColumn("Total gain") { row in
                ProfitLossCell(summary: dataModel.calculatePositionProfitLoss(for: row.trade), kind: .total)
            }.width(min: 80, ideal: 95)
            .alignment(.numeric)
            TableColumn("Menu Bar") { row in
                let trade = row.trade
                HStack(spacing: 4) {
                    Toggle("Show \(trade.trade.name) in menu bar", isOn: Binding(
                        get: { trade.trade.showInMenuBar },
                        set: { dataModel.setPositionMenuBarVisibility($0, for: trade) }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .help("Show \(trade.trade.name) as its own menu bar item")
                    MenuBarHoldingScheduleButton(dataModel: dataModel, symbol: trade.trade.name,
                                                 exchangeTimeZone: trade.realTimeInfo.exchangeTimezoneName)
                        .disabled(!trade.trade.showInMenuBar)
                }
            }.width(70)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .environment(\.holdingsGainDisplayMode, gainDisplayMode)
        // The table sits on a Glass card instead of drawing its own background.
        .scrollContentBackground(.hidden)
        .overlay {
            if visibleIndices.isEmpty {
                ContentUnavailableView {
                    Label(searchText.isEmpty ? "No holdings yet" : "No matching holdings",
                          systemImage: searchText.isEmpty ? "tablecells" : "magnifyingglass")
                } description: {
                    Text(searchText.isEmpty
                         ? HoldingsText.emptyTableDescription(
                            valuedFromTrading212Account: dataModel.isValuedFromTrading212AccountAlone)
                         : "Try another symbol.")
                } actions: {
                    if searchText.isEmpty && canEditPortfolio {
                        Button("Add Holding", action: addHolding)
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
    }

    private var holdingsTable: some View {
        // Read the rows here, while the page's body is evaluated. GeometryReader
        // builds its content later, during layout, and Observation does not
        // re-run it when the rows change in the same update that shows the table.
        let indices = visibleIndices
        let trades = dataModel.realTimeTrades
        return GeometryReader { geometry in
            // The regular widths where they fit, the compact ones otherwise, so
            // the row actions stay in view at the window's minimum size.
            let layout = HoldingsTableLayout.fitting(availableWidth: geometry.size.width)
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    HoldingsHeaderRow(layout: layout)
                    Divider()
                    ScrollViewReader { scroller in
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            // Keyed by the holding, not its position: keyed by
                            // index, deleting or moving a row handed its focus
                            // and half-typed text to whichever row took its place.
                            ForEach(indices.map { HoldingsRowEntry(index: $0, trade: trades[$0]) }) { entry in
                                let index = entry.index
                                let realTimeTrade = entry.trade
                                HoldingsEditableRow(
                                    layout: layout,
                                    realTimeTrade: realTimeTrade,
                                    dataModel: dataModel,
                                    rowIndex: index,
                                    focusSymbolOnAppear: entry.id == newlyAddedHoldingID,
                                    canMoveUp: HoldingsEditing.moveDestination(from: index, by: -1, visibleIndices: indices) != nil,
                                    canMoveDown: HoldingsEditing.moveDestination(from: index, by: 1, visibleIndices: indices) != nil,
                                    onDelete: { requestRemoval(of: realTimeTrade) },
                                    onMove: { move(from: index, by: $0) }
                                )
                                .stockbarRow(isAlternate: !index.isMultiple(of: 2))
                                .transition(.opacity)
                                .id(entry.id)
                            }
                        }
                    }
                    .onChange(of: newlyAddedHoldingID) { _, added in
                        guard let added else { return }
                        withAnimation(StockbarMotion.animation(StockbarMotion.standard, reduceMotion: reduceMotion)) {
                            scroller.scrollTo(added, anchor: .bottom)
                        }
                    }
                    }
                    .frame(maxHeight: .infinity)
                }
                .frame(
                    width: max(layout.contentWidth, geometry.size.width),
                    height: geometry.size.height,
                    alignment: .topLeading
                )
            }
        }
        .frame(minHeight: 280, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: StockbarLayout.cardRadius, style: .continuous))
        .stockbarSurface(.card, cornerRadius: StockbarLayout.cardRadius)
    }

    /// Blank rows go immediately; anything with a symbol asks first.
    private func requestRemoval(of realTimeTrade: RealTimeTrade) {
        let symbol = realTimeTrade.trade.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if symbol.isEmpty {
            remove(id: realTimeTrade.id)
        } else {
            pendingRemoval = PendingHoldingRemoval(id: realTimeTrade.id, symbol: symbol)
        }
    }

    private func remove(id: UUID) {
        // Look the row up by identity: the portfolio may have been replaced
        // between render and confirmation (e.g. a Folync activation).
        guard canEditPortfolio, let index = dataModel.realTimeTrades.firstIndex(where: { $0.id == id }),
              !dataModel.positionFinancialFieldsReadOnly(for: dataModel.realTimeTrades[index]) else { return }
        withAnimation(StockbarMotion.animation(StockbarMotion.quick, reduceMotion: reduceMotion)) {
            _ = dataModel.realTimeTrades.remove(at: index)
        }
        dataModel.persistPortfolioAfterUserEdit(allowEmptyPortfolio: true)
    }

    private func move(from index: Int, by offset: Int) {
        // Swap with the neighbouring *visible* row, so hidden rows (benchmarks, rows filtered
        // out by search) are never moved behind the user's back.
        guard let destination = HoldingsEditing.moveDestination(from: index, by: offset, visibleIndices: visibleIndices),
              dataModel.realTimeTrades.indices.contains(index),
              dataModel.realTimeTrades.indices.contains(destination)
        else { return }
        withAnimation(StockbarMotion.animation(StockbarMotion.quick, reduceMotion: reduceMotion)) {
            dataModel.realTimeTrades.swapAt(index, destination)
        }
        dataModel.persistPortfolioAfterUserEdit(allowEmptyPortfolio: true)
    }
}

/// Header for the editing table. Profit and loss stay in the read-only table
/// so the editing columns, including row actions, fit the window.
@MainActor
private struct HoldingsHeaderRow: View {
    let layout: HoldingsTableLayout

    var body: some View {
        HStack(spacing: layout.spacing) {
            header("Menu Bar", width: layout.visibleWidth)
            header("Symbol", width: layout.symbolWidth)
            header("Units", width: layout.unitsWidth)
            header("Avg Cost", width: layout.averageCostWidth)
            header("Currency", width: layout.currencyWidth)
            header("Current", width: layout.currentWidth)
            header("Value", width: layout.valueWidth)
            header("Actions", width: layout.actionsWidth)
        }
        .padding(.horizontal, layout.horizontalPadding)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .stockbarSurface(.sheetHeader, in: Rectangle())
    }

    private func header(_ title: String, width: CGFloat) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .frame(width: width, alignment: .leading)
    }
}

@MainActor
private struct HoldingsEditableRow: View {
    let layout: HoldingsTableLayout
    @Bindable var realTimeTrade: RealTimeTrade
    let dataModel: DataModel
    let rowIndex: Int
    /// True for the row just added, which takes the cursor when it appears.
    var focusSymbolOnAppear = false
    let canMoveUp: Bool
    let canMoveDown: Bool
    let onDelete: () -> Void
    let onMove: (Int) -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var symbolFieldFocused: Bool
    @State private var symbolDraft: String?

    private var symbolBinding: Binding<String> {
        Binding(get: { symbolDraft ?? realTimeTrade.trade.name },
                set: { symbolDraft = $0.uppercased() })
    }

    private var symbolProblem: String? {
        guard let symbolDraft else { return nil }
        return dataModel.symbolEditProblem(symbolDraft, for: realTimeTrade)
    }

    /// Every supported currency plus pence; a stored legacy code stays selectable.
    private var currencies: [String] {
        HoldingsEditing.currencyOptions(current: realTimeTrade.trade.position.costCurrency)
    }

    private var financialFieldsReadOnly: Bool {
        dataModel.positionFinancialFieldsReadOnly(for: realTimeTrade)
    }

    var body: some View {
        HStack(spacing: layout.spacing) {
            HStack(spacing: 4) {
                Toggle("Show \(realTimeTrade.trade.name) in menu bar", isOn: Binding(
                    get: { realTimeTrade.trade.showInMenuBar },
                    set: { newValue in
                        dataModel.setPositionMenuBarVisibility(newValue, for: realTimeTrade)
                    }
                ))
                .labelsHidden()
                if !realTimeTrade.trade.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    MenuBarHoldingScheduleButton(dataModel: dataModel, symbol: realTimeTrade.trade.name,
                                                 exchangeTimeZone: realTimeTrade.realTimeInfo.exchangeTimezoneName)
                        .disabled(!realTimeTrade.trade.showInMenuBar)
                }
            }
            .frame(width: layout.visibleWidth, alignment: .leading)

            if financialFieldsReadOnly {
                Text(realTimeTrade.displayLabel ?? realTimeTrade.trade.name)
                    .lineLimit(2)
                    .frame(width: layout.symbolWidth, alignment: .leading)
                    .help("This ticker is managed by the portfolio source.")
            } else {
                TextField("Symbol", text: symbolBinding)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: layout.symbolWidth)
                    .holdingsFieldProblem(symbolProblem, help: symbolProblem ?? "Ticker symbol")
                    .focused($symbolFieldFocused)
                    .onAppear {
                        if focusSymbolOnAppear { symbolFieldFocused = true }
                    }
                    .onSubmit { commitSymbolChange(discardInvalid: false) }
                    .onChange(of: symbolFieldFocused) { _, focused in
                        if !focused { commitSymbolChange(discardInvalid: true) }
                    }
                    .onDisappear { commitSymbolChange(discardInvalid: true) }
            }

            if financialFieldsReadOnly {
                Text(realTimeTrade.trade.position.unitSize, format: .number.precision(.fractionLength(0...6)))
                    .monospacedDigit()
                    .frame(width: layout.unitsWidth, alignment: .leading)
                Text(realTimeTrade.trade.position.getNormalizedAvgCost(for: realTimeTrade.trade.name),
                     format: .number.precision(.fractionLength(2...4)))
                    .monospacedDigit()
                    .frame(width: layout.averageCostWidth, alignment: .leading)
                Text(realTimeTrade.realTimeInfo.currency ?? "—")
                    .frame(width: layout.currencyWidth, alignment: .leading)
            } else {
            TextField("Units", text: $realTimeTrade.trade.position.unitSizeString)
                .textFieldStyle(.roundedBorder)
                .frame(width: layout.unitsWidth)
                .holdingsFieldProblem(
                    Position.isReadableAmount(realTimeTrade.trade.position.unitSizeString)
                        ? nil : "Not a number Stockbar can read; it counts as 0 units",
                    help: "Units held"
                )
                .onChange(of: realTimeTrade.trade.position.unitSizeString) { _, _ in dataModel.triggerTradeUpdate() }

            TextField("Avg Cost", text: $realTimeTrade.trade.position.positionAvgCostString)
                .textFieldStyle(.roundedBorder)
                .frame(width: layout.averageCostWidth)
                .holdingsFieldProblem(
                    Position.isReadableAmount(realTimeTrade.trade.position.positionAvgCostString)
                        ? nil : "Not a number Stockbar can read; cost and P&L are left blank",
                    help: "Average cost per unit"
                )
                .onChange(of: realTimeTrade.trade.position.positionAvgCostString) { _, _ in dataModel.triggerTradeUpdate() }

            Picker("Currency for \(realTimeTrade.trade.name)", selection: currencyBinding) {
                ForEach(currencies, id: \.self) { currency in
                    Text(currency).tag(currency)
                }
            }
            .labelsHidden()
            .frame(width: layout.currencyWidth)

            }

            Text(currentPriceText)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: layout.currentWidth, alignment: .leading)

            Text(valueText)
                .monospacedDigit()
                .frame(width: layout.valueWidth, alignment: .leading)

            HStack(spacing: layout.actionSpacing) {
                Button {
                    realTimeTrade.trade.isWatchlistOnly.toggle()
                    dataModel.triggerTradeUpdate()
                } label: {
                    Image(systemName: realTimeTrade.trade.isWatchlistOnly ? "eye.fill" : "eye")
                }
                .help(realTimeTrade.trade.isWatchlistOnly
                      ? "Watchlist only — excluded from portfolio totals. Click to track as a holding."
                      : "Track as watchlist only (price shown, excluded from portfolio totals)")
                .accessibilityLabel(realTimeTrade.trade.isWatchlistOnly ? "Track as holding" : "Mark as watchlist only")
                Button { onMove(-1) } label: { Image(systemName: "chevron.up") }
                    .disabled(!canMoveUp)
                    .help("Move up")
                    .accessibilityLabel("Move \(realTimeTrade.trade.name) up")
                Button { onMove(1) } label: { Image(systemName: "chevron.down") }
                    .disabled(!canMoveDown)
                    .help("Move down")
                    .accessibilityLabel("Move \(realTimeTrade.trade.name) down")
                Button(action: onDelete) { Image(systemName: "trash") }
                    .help("Remove holding")
                    .accessibilityLabel("Remove \(realTimeTrade.trade.name)")
            }
            .buttonStyle(.borderless)
            .disabled(financialFieldsReadOnly)
            .foregroundStyle(.secondary)
            .frame(width: layout.actionsWidth, alignment: .leading)
        }
        .padding(.horizontal, layout.horizontalPadding)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .stockbarRow(isHovered: isHovered)
        .onHover { hovering in
            withAnimation(StockbarMotion.animation(StockbarMotion.quick, reduceMotion: reduceMotion)) { isHovered = hovering }
        }
    }

    private func commitSymbolChange(discardInvalid: Bool) {
        guard let symbolDraft else { return }
        if dataModel.commitHoldingSymbol(symbolDraft, for: realTimeTrade) || discardInvalid {
            self.symbolDraft = nil
        }
    }

    private var currencyBinding: Binding<String> {
        Binding(
            get: { realTimeTrade.trade.position.costCurrency ?? defaultCurrency },
            set: { newValue in
                realTimeTrade.trade.position.costCurrency = newValue
                realTimeTrade.trade.position.currency = newValue
                dataModel.triggerTradeUpdate()
            }
        )
    }

    private var defaultCurrency: String {
        SymbolMetadata.isUKSymbol(realTimeTrade.trade.name) ? "GBX" : "USD"
    }

    private var currentPrice: Double {
        realTimeTrade.realTimeInfo.getCurrentDisplayPrice()
    }

    private var currentPriceText: String {
        HoldingsCurrencyFormatter.amount(currentPrice, currency: realTimeTrade.realTimeInfo.currency ?? "")
    }

    private var valueText: String {
        let value = dataModel.calculatePositionValue(for: realTimeTrade)
        return HoldingsCurrencyFormatter.amount(value.amount, currency: value.currency)
    }
}

/// Makes a read-only row's first cell read the whole row as one sentence, in
/// the amount-or-percent mode the table shows.
@MainActor
private struct HoldingsRowSentence: ViewModifier {
    let sentence: (HoldingsGainDisplayMode) -> String
    @Environment(\.holdingsGainDisplayMode) private var mode

    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(sentence(mode))
    }
}

private extension EnvironmentValues {
    @Entry var holdingsGainDisplayMode = HoldingsGainDisplayMode.defaultValue
}

private enum ProfitLossKind {
    case day
    case total
}

/// One Today or Total gain figure. Which of amount or percentage it shows is
/// the page's one choice; the row's VoiceOver sentence reads it.
@MainActor
private struct ProfitLossCell: View {
    let summary: PositionProfitLossSummary
    let kind: ProfitLossKind
    /// Read from the environment: the table keeps its cells when only the
    /// choice changes, and the environment is what reaches them.
    @Environment(\.holdingsGainDisplayMode) private var displayMode

    var body: some View {
        Text(text)
            .monospacedDigit()
            .foregroundStyle(foregroundStyle)
            .stockbarRollingDigits()
            .help(helpText)
            .accessibilityHidden(true)
    }

    private var amount: Double {
        switch kind {
        case .day: summary.dayAmount
        case .total: summary.totalAmount
        }
    }

    private var percent: Double {
        switch kind {
        case .day: summary.dayPercent
        case .total: summary.totalPercent
        }
    }

    private var text: String {
        HoldingsText.gain(amount: amount, percent: percent, currency: summary.currency, mode: displayMode)
    }

    private var foregroundStyle: Color {
        // Coloured by what is shown, so "£0.00" is never red or green.
        StockbarPalette.signedOnSurface(HoldingsCurrencyFormatter.displayedSign(of: amount, currency: summary.currency))
    }

    private var helpText: String {
        switch kind {
        case .day: "Today's gain or loss"
        case .total: "Unrealised gain or loss against the average cost; sales and dividends are not included."
        }
    }
}

@MainActor
private struct StockbarBackupsView: View {
    let dataModel: DataModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingRestoreSheet = false
    @State private var status: BackupStatusMessage?
    @State private var isBackingUp = false
    @State private var backupCount = 0
    @State private var lastBackupDate: Date?
    @State private var retentionDays = BackupService.shared.retentionDays

    private struct BackupStatusMessage: Equatable {
        let text: String
        let succeeded: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: StockbarLayout.sectionSpacing) {
            StockbarPageHeader(
                "Backups",
                subtitle: "Stockbar backs up your holdings once a day while it runs. Backups don't include Keychain credentials."
            )

            StockbarMetricStrip {
                StockbarMetricTile(
                    title: "Last Backup",
                    value: lastBackupDate.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "None yet",
                    systemImage: "clock.arrow.circlepath"
                )
                StockbarMetricTile(title: "Saved Backups", value: "\(backupCount)", systemImage: "archivebox")
                StockbarMetricTile(title: "Kept For", value: "\(retentionDays) days", systemImage: "calendar")
            }
            .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 16) {
                StockbarSectionTitle(title: "Manage")
                HStack(spacing: 12) {
                    Button(action: backUpNow) {
                        HStack(spacing: 6) {
                            if isBackingUp {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "externaldrive.badge.plus")
                                    .accessibilityHidden(true)
                            }
                            Text("Back Up Now")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isBackingUp)
                    Button {
                        showingRestoreSheet = true
                    } label: {
                        Label("Restore from Backup…", systemImage: "arrow.counterclockwise")
                    }
                    .disabled(backupCount == 0)
                    .help(backupCount == 0 ? "No backups available yet" : "Choose a backup to restore")
                    Button {
                        BackupService.shared.openBackupDirectory()
                    } label: {
                        Label("View Backups", systemImage: "folder")
                    }
                }
                .controlSize(.large)

                Picker("Keep Backups For", selection: $retentionDays) {
                    Text("7 days").tag(7)
                    Text("14 days").tag(14)
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                }
                .fixedSize()
                .onChange(of: retentionDays) { _, newValue in
                    BackupService.shared.retentionDays = newValue
                }

                if let status {
                    Label(status.text, systemImage: status.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(status.succeeded ? .green : .red)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .stockbarCard()
            .animation(StockbarMotion.animation(StockbarMotion.standard, reduceMotion: reduceMotion), value: status)
        }
        .stockbarPage()
        .onAppear(perform: reloadBackupState)
        .onReceive(NotificationCenter.default.publisher(for: .stockbarBackupDidComplete)) { _ in reloadBackupState() }
        .sheet(isPresented: $showingRestoreSheet, onDismiss: reloadBackupState) {
            RestoreBackupView(isPresented: $showingRestoreSheet, dataModel: dataModel)
        }
    }

    private func reloadBackupState() {
        backupCount = BackupService.shared.listAvailableBackups().count
        lastBackupDate = BackupService.shared.lastBackupDate
        retentionDays = BackupService.shared.retentionDays
    }

    private func backUpNow() {
        isBackingUp = true
        Task {
            let outcome = await BackupService.shared.performManualBackupReportingOutcome(trades: dataModel.localPortfolioTradesForBackup)
            isBackingUp = false
            status = BackupStatusMessage(text: outcome.userMessage, succeeded: outcome != .failed)
            reloadBackupState()
        }
    }
}

@MainActor
/// The Data Health page's tile grid: three columns where three tiles of the minimum width
/// fit, otherwise two, so its six tiles make full rows.
enum StockbarDataHealthGrid {
    static let minimumTileWidth: CGFloat = 230
    static let spacing: CGFloat = 14

    static func columnCount(forWidth width: CGFloat) -> Int {
        let threeTiles = 3 * minimumTileWidth + 2 * spacing
        return width >= threeTiles ? 3 : 2
    }
}

private struct StockbarDataHealthView: View {
    let dataModel: DataModel
    private let currencyConverter: CurrencyConverter
    /// The grid's width once laid out; three columns until it is known.
    @State private var gridWidth: CGFloat?

    init(dataModel: DataModel) {
        self.dataModel = dataModel
        self.currencyConverter = dataModel.currencyConverter
    }

    private var columns: [GridItem] {
        let count = gridWidth.map(StockbarDataHealthGrid.columnCount(forWidth:)) ?? 3
        return Array(repeating: GridItem(.flexible(), spacing: StockbarDataHealthGrid.spacing), count: count)
    }

    private var trackedTrades: [RealTimeTrade] {
        dataModel.realTimeTrades.filter { !SymbolMetadata.isBenchmarkSymbol($0.trade.name) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: StockbarLayout.sectionSpacing) {
            StockbarPageHeader("Data Health", subtitle: "Where Stockbar's numbers come from and how fresh they are.")

            TimelineView(.periodic(from: .now, by: 30)) { context in
                LazyVGrid(columns: columns, alignment: .leading, spacing: StockbarDataHealthGrid.spacing) {
                    StockbarMetricTile(
                        title: "Prices",
                        value: pricesValue(now: context.date),
                        detail: pricesDetail(now: context.date),
                        systemImage: "clock",
                        valueColor: pricesAreStale(now: context.date) || dataModel.quoteRefreshStatus.lastAttemptFailed
                            ? .orange : .primary
                    )
                    StockbarMetricTile(
                        title: "Exchange Rates",
                        value: exchangeRateStatus.title,
                        detail: "Last obtained \(currencyConverter.getTimeSinceRefresh())",
                        systemImage: "dollarsign.arrow.circlepath",
                        valueColor: exchangeRateStatus.color
                    )
                    StockbarMetricTile(
                        title: "Portfolio Source",
                        value: sourceTitle,
                        detail: sourceDetail,
                        systemImage: dataModel.isFolyncPortfolioActive ? "link" : "internaldrive"
                    )
                    StockbarMetricTile(
                        title: "Tracked Symbols",
                        value: "\(trackedTrades.count)",
                        detail: "\(trackedTrades.filter(\.trade.isWatchlistOnly).count) watchlist only",
                        systemImage: "list.bullet"
                    )
                    StockbarMetricTile(
                        title: "Menu Bar",
                        value: menuBarTile(now: context.date).value,
                        detail: menuBarTile(now: context.date).detail,
                        systemImage: "menubar.rectangle"
                    )
                    StockbarMetricTile(
                        title: "Preferred Currency",
                        value: dataModel.preferredCurrency,
                        detail: "Totals are converted to this currency",
                        systemImage: "coloncurrencysign.circle"
                    )
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
        }
        .stockbarPage()
    }

    /// Held positions drive the freshness figure (watchlist-only rows only when nothing is held).
    private var pricedTrades: [RealTimeTrade] {
        let held = trackedTrades.filter { !$0.trade.isWatchlistOnly }
        return held.isEmpty ? trackedTrades : held
    }

    /// The oldest price update among positions, not the newest: one fresh quote must not hide
    /// a stale or missing one.
    private var priceFreshness: (date: Date?, missingCount: Int) {
        StockbarRelativeTime.oldest(pricedTrades.map { $0.realTimeInfo.lastUpdateTime })
    }

    private var lastPriceUpdate: Date? { priceFreshness.date }

    private var exchangeRateStatus: (title: String, color: Color) {
        if currencyConverter.isUsingFallbackRates { return ("Approximate", .orange) }
        if currencyConverter.lastRefreshTime == .distantPast { return ("Not updated yet", .secondary) }
        guard currencyConverter.lastRefreshSuccess else { return ("Update failed", .orange) }
        return currencyConverter.ratesAreStale() ? ("Stale", .orange) : ("Live", .green)
    }

    private func pricesValue(now: Date) -> String {
        let freshness = priceFreshness
        if pricedTrades.isEmpty { return "No positions" }
        if freshness.missingCount > 0 {
            return "\(freshness.missingCount) not updated yet"
        }
        guard let lastPriceUpdate else { return "Not updated yet" }
        return StockbarRelativeTime.updatedText(lastPriceUpdate, now: now)
            .replacingOccurrences(of: "Updated ", with: "")
            .capitalizedFirstLetter
    }

    private func pricesDetail(now: Date) -> String {
        guard !pricedTrades.isEmpty else { return "Add a holding to start tracking prices" }
        let base = "Oldest of \(pricedTrades.count) · refreshes every \(refreshIntervalText)"
        let status = dataModel.quoteRefreshStatus
        if let problem = status.problemSummary, let tried = status.lastAttempt {
            let tried = StockbarRelativeTime.updatedText(tried, now: now)
                .replacingOccurrences(of: "Updated ", with: "")
            return "\(problem) (tried \(tried)) · \(base)"
        }
        return pricesAreStale(now: now) && !pricedTrades.isEmpty ? "Stale · \(base)" : base
    }

    /// Stale once more than two refresh intervals have passed without new prices for any position.
    private func pricesAreStale(now: Date) -> Bool {
        // Nothing to price is not a problem: an empty portfolio is not "stale".
        guard !pricedTrades.isEmpty else { return false }
        let freshness = priceFreshness
        guard freshness.missingCount == 0, let lastPriceUpdate else { return true }
        // Shut exchanges are polled slowly, so their quotes are allowed to be older.
        let anyExchangeClosed = pricedTrades.contains {
            RefreshService.isExchangeClosed(for: $0.trade.name, at: now) == true
        }
        let closedAllowance = anyExchangeClosed ? RefreshService.closedMarketFreshness * 2 : 0
        return now.timeIntervalSince(lastPriceUpdate) > max(dataModel.refreshInterval * 2, 600, closedAllowance)
    }

    /// Says "Hidden" when nothing is on screen: either switched off, or waiting for an external display.
    /// Counts only the selected items their schedule shows at `now`.
    private func menuBarTile(now: Date) -> (value: String, detail: String) {
        let selectedTrades = trackedTrades.filter(\.trade.showInMenuBar)
        let selected = selectedTrades.count
        let scheduled = selectedTrades.filter {
            dataModel.menuBarSchedules.evaluate(symbol: $0.trade.name,
                                               exchangeTimeZone: $0.realTimeInfo.exchangeTimezoneName, at: now).isVisible
        }.count
        let shown = scheduled == selected ? "\(selected) visible" : "\(scheduled) of \(selected) visible"
        if dataModel.hideAllMenuBarItems { return ("Hidden", "Switched off in Settings") }
        let scheduleNote = scheduled == selected ? "" : " · others hidden by schedule"
        guard dataModel.requireExternalDisplayForMenuBarStocks else {
            return (shown, "Shown on every display" + scheduleNote)
        }
        return dataModel.isExternalDisplayConnected
            ? (shown, "Only with an external display" + scheduleNote)
            : ("Hidden", "\(selected) selected · shown with an external display")
    }

    private var refreshIntervalText: String {
        // Folync holdings follow Folync's own poll, not the quote refresh interval.
        if dataModel.isFolyncPortfolioActive { return "\(Int(FolyncRefreshSchedule.interval / 60)) min" }
        let minutes = Int(dataModel.refreshInterval / 60)
        return minutes >= 60 ? "\(minutes / 60) hr" : "\(max(minutes, 1)) min"
    }

    private var sourceDetail: String {
        if dataModel.isFolyncPortfolioActive { return dataModel.folyncConnectionState.message }
        switch dataModel.displayValuationSource {
        case .folyncProvided: return dataModel.folyncConnectionState.message
        case .brokerProvided: return "Holdings and values synced from Trading 212"
        case .localCalculationFallback, .marketDataFallback: return "Holdings entered in Stockbar"
        }
    }

    private var sourceTitle: String {
        switch dataModel.displayValuationSource {
        case .folyncProvided: "Folync"
        case .brokerProvided: "Trading 212"
        case .localCalculationFallback, .marketDataFallback: "Local"
        }
    }
}

private extension String {
    var capitalizedFirstLetter: String {
        prefix(1).uppercased() + dropFirst()
    }
}

@MainActor
private struct StockbarDiagnosticsView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: StockbarLayout.sectionSpacing) {
            StockbarPageHeader("Diagnostics", subtitle: "Recent Stockbar logs. Credentials and API keys are redacted.")
            // The same padding as every other card, so the controls and the
            // log line up with the page's other edges.
            DebugLogView()
                .stockbarCard()
        }
        .padding(StockbarLayout.pageInsets)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// One editable holdings row: the holding and where it sits in the full list.
private struct HoldingsRowEntry: Identifiable {
    let index: Int
    let trade: RealTimeTrade
    var id: UUID { trade.id }
}

private extension View {
    /// Marks a holdings field whose contents cannot be used. Red text alone is
    /// invisible to anyone who cannot tell red from black and to VoiceOver, so
    /// the field also gets a warning symbol and reads the problem aloud.
    func holdingsFieldProblem(_ problem: String?, help: String) -> some View {
        self
            .foregroundStyle(problem == nil ? Color.primary : Color.red)
            .overlay(alignment: .trailing) {
                if problem != nil {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .padding(.trailing, 6)
                        .accessibilityHidden(true)
                }
            }
            .help(problem ?? help)
            .accessibilityHint(problem ?? "")
    }
}
