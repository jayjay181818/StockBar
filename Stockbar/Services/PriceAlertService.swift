//
//  PriceAlertService.swift
//  Stockbar
//
//  Price alert monitoring and notification service
//  Tracks user-defined price thresholds and sends notifications
//  Now uses Core Data for persistence via CoreDataStack
//

import AppKit
import CoreData
import Foundation
import Observation
@preconcurrency import UserNotifications

// MARK: - Alert Types
enum AlertType: String, Codable, CaseIterable {
    case price = "price"
    case portfolioMilestone = "portfolio"
    
    var displayName: String {
        switch self {
        case .price: return "Price Alert"
        case .portfolioMilestone: return "Portfolio Milestone"
        }
    }
}

// MARK: - Alert Condition Types
enum AlertCondition: String, Codable, CaseIterable {
    case above = "Above"
    case below = "Below"
    case percentChange = "% Change"

    var description: String {
        switch self {
        case .above: return "Price rises above"
        case .below: return "Price falls below"
        case .percentChange: return "Price moves from previous close by"
        }
    }
}

// MARK: - Price Alert Model (legacy for compatibility)
struct PriceAlert: Codable, Identifiable {
    let id: UUID
    let symbol: String?
    let alertType: AlertType
    let condition: AlertCondition
    let threshold: Double  // Price for above/below, percentage for percentChange
    var isEnabled: Bool
    let createdAt: Date
    var lastTriggered: Date?

    /// Keeps the stored identity. Rebuilding alerts with a fresh UUID made
    /// deletes, pauses and cooldowns miss their stored rows.
    init(
        id: UUID = UUID(),
        symbol: String?,
        alertType: AlertType = .price,
        condition: AlertCondition,
        threshold: Double,
        isEnabled: Bool = true,
        createdAt: Date = Date(),
        lastTriggered: Date? = nil
    ) {
        self.id = id
        self.symbol = symbol
        self.alertType = alertType
        self.condition = condition
        self.threshold = threshold
        self.isEnabled = isEnabled
        self.createdAt = createdAt
        self.lastTriggered = lastTriggered
    }

    /// `previousPrice` is the last price seen for the symbol; above/below fire
    /// when the price crosses the threshold between two readings. A % change is
    /// measured from `previousClose` (the day's baseline), firing when the day's
    /// move first reaches the threshold, so a slow move of many small steps still
    /// counts. Without a known close it waits rather than measure from the last price.
    func conditionMet(currentPrice: Double, previousPrice: Double, previousClose: Double? = nil) -> Bool {
        guard isEnabled else { return false }

        switch condition {
        case .above:
            return currentPrice > threshold && previousPrice <= threshold
        case .below:
            return currentPrice < threshold && previousPrice >= threshold
        case .percentChange:
            guard let reference = previousClose, reference.isFinite, reference > 0 else { return false }
            let now = abs((currentPrice - reference) / reference * 100)
            let before = abs((previousPrice - reference) / reference * 100)
            return now >= abs(threshold) && before < abs(threshold)
        }
    }
    
    /// One way of writing money across the Alerts page and its notifications,
    /// matching the Holdings table ("£150.00"). An unknown currency prints the
    /// bare number rather than guessing at dollars.
    static func money(_ amount: Double, currency: String) -> String {
        HoldingsCurrencyFormatter.amount(amount, currency: currency)
    }

    func formattedThreshold(currency: String) -> String {
        switch condition {
        case .above, .below:
            return Self.money(threshold, currency: currency)
        case .percentChange:
            return String(format: "%.1f%%", abs(threshold))
        }
    }
}

// MARK: - Price Alert Service
@MainActor
@Observable
class PriceAlertService {
    static let shared = PriceAlertService(fixture: StockbarAcceptanceAlertsFixture.current)

    private(set) var alerts: [PriceAlert] = []

    /// True when the alerts come from the acceptance copy's alerts fixture
    /// (`StockbarAcceptanceAlertsFixture`). They are shown only: every change,
    /// every price check and every notification call is skipped, so nothing
    /// is stored, nothing fires and macOS is never asked for permission.
    let isShowingFixture: Bool

    /// Where the service reaches the notification centre and the store. Tests
    /// pass counting closures to prove the fixture never reaches either.
    struct Dependencies {
        var notificationCenter: @MainActor () -> any StockbarNotificationCentering = {
            StockbarNotificationCenters.current
        }
        var coreDataStack: @MainActor () -> CoreDataStack = { CoreDataStack.shared }
        var userDefaults: @MainActor () -> UserDefaults = { StockbarRuntimeStorage.userDefaults }
        /// Tests can model a store that failed to load without touching a real store.
        var storeLoadStateOverride: @MainActor () -> CoreDataStoreLoadState? = { nil }
    }

    @ObservationIgnored private let dependencies: Dependencies

    /// The most recent notification post; later posts wait for it.
    @ObservationIgnored private var lastPost: Task<Void, Never>?
    @ObservationIgnored private var notificationsInFlight: [UUID: UUID] = [:]

    /// True when macOS will not show this app's notifications, so an alert
    /// whose condition is met reaches nobody. The Alerts page says so.
    private(set) var notificationsDenied = false

    /// Re-reads the notification permission; it can change in System Settings
    /// at any time.
    func refreshNotificationPermission() async {
        guard !isShowingFixture else { return }
        let status = await dependencies.notificationCenter().authorizationStatus()
        notificationsDenied = status == .denied
    }

    private var coreDataStack: CoreDataStack { dependencies.coreDataStack() }

    /// Read-only view context. All **writes** go through `performBackgroundWrite`
    /// so they never block the main thread — `checkAlerts` evaluates every
    /// symbol at each refresh, so a synchronous main-thread save here sat
    /// squarely in the hot path.
    private var viewContext: NSManagedObjectContext { coreDataStack.viewContext }

    /// Runs a Core Data mutation on a background context and saves it there.
    private func performBackgroundWrite(
        _ description: String,
        _ block: @escaping @Sendable (NSManagedObjectContext) throws -> Void
    ) {
        guard !isShowingFixture else { return }
        let context = coreDataStack.newBackgroundContext()
        context.perform {
            do {
                try block(context)
                if context.hasChanges {
                    try context.save()
                }
            } catch {
                Task {
                    await Logger.shared.error("❌ Alert store write failed (\(description)): \(error.localizedDescription)")
                }
            }
        }
    }

    /// Fetches the single AlertEntity with the given id inside `context`.
    private nonisolated static func alertEntity(
        id: UUID,
        in context: NSManagedObjectContext
    ) throws -> AlertEntity? {
        let fetchRequest: NSFetchRequest<AlertEntity> = AlertEntity.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "id == %@", id as CVarArg)
        fetchRequest.fetchLimit = 1
        return try context.fetch(fetchRequest).first
    }

    // Track last known prices to detect threshold crossings
    /// The last price each alerted symbol was checked at. Kept across launches
    /// so a threshold crossed while the app was closed fires once, and one
    /// that already fired does not fire again at every start.
    @ObservationIgnored private var lastKnownPrices: [String: Double] = [:]
    /// New or edited alerts can start from their own price sample without
    /// changing the crossing baseline of other alerts for the same symbol.
    @ObservationIgnored private var alertBaselinePrices: [UUID: Double] = [:]
    @ObservationIgnored private var pendingNotifications: [UUID: PendingNotification] = [:]

    private struct PendingNotification: Codable {
        let token: UUID
        let currentPrice: Double
        let currency: String
    }

    static let lastKnownPricesKey = "priceAlertLastCheckedPrices"
    static let alertBaselinePricesKey = "priceAlertPerAlertBaselines"
    static let pendingNotificationsKey = "priceAlertPendingNotifications"

    private static func storedPrices(forKey key: String, in defaults: UserDefaults) -> [String: Double] {
        let stored = defaults.dictionary(forKey: key) ?? [:]
        return stored.compactMapValues { ($0 as? Double).flatMap { $0.isFinite && $0 > 0 ? $0 : nil } }
    }

    /// Updates the remembered price in memory only. Returns true when it
    /// changed, so the caller saves once for a whole batch of prices.
    private func rememberPrice(_ price: Double, for symbol: String, hasAlerts: Bool) -> Bool {
        guard hasAlerts else {
            return lastKnownPrices.removeValue(forKey: symbol) != nil
        }
        guard lastKnownPrices[symbol] != price else { return false }
        lastKnownPrices[symbol] = price
        return true
    }

    private func storeLastKnownPrices() {
        dependencies.userDefaults().set(lastKnownPrices, forKey: Self.lastKnownPricesKey)
    }

    private func storeAlertBaselinePrices() {
        let prices = Dictionary(firstValuesFor: alertBaselinePrices.map { ($0.key.uuidString, $0.value) })
        dependencies.userDefaults().set(prices, forKey: Self.alertBaselinePricesKey)
    }

    private func storePendingNotifications() {
        let stored = Dictionary(firstValuesFor: pendingNotifications.map { ($0.key.uuidString, $0.value) })
        guard let data = try? JSONEncoder().encode(stored) else { return }
        dependencies.userDefaults().set(data, forKey: Self.pendingNotificationsKey)
    }

    private func clearPendingNotification(for alertID: UUID) {
        guard pendingNotifications.removeValue(forKey: alertID) != nil else { return }
        storePendingNotifications()
    }

    /// With a fixture, shows its alerts and never touches the store; without
    /// one, loads the stored alerts.
    init(fixture: StockbarAcceptanceAlertsFixture?, now: Date = Date(), dependencies: Dependencies = Dependencies()) {
        self.dependencies = dependencies
        let defaults = dependencies.userDefaults()
        lastKnownPrices = Self.storedPrices(forKey: Self.lastKnownPricesKey, in: defaults)
        let storedBaselines = Self.storedPrices(forKey: Self.alertBaselinePricesKey, in: defaults)
        alertBaselinePrices = storedBaselines.reduce(into: [UUID: Double]()) { result, entry in
            if let id = UUID(uuidString: entry.key) { result[id] = entry.value }
        }
        if let data = defaults.data(forKey: Self.pendingNotificationsKey),
           let stored = try? JSONDecoder().decode([String: PendingNotification].self, from: data) {
            pendingNotifications = stored.reduce(into: [:]) { result, entry in
                if let id = UUID(uuidString: entry.key), entry.value.currentPrice.isFinite,
                   entry.value.currentPrice > 0 {
                    result[id] = entry.value
                }
            }
        }
        if let fixture {
            isShowingFixture = true
            alerts = fixture.priceAlerts(now: now)
            Task { await Logger.shared.info("Showing \(fixture.alerts.count) alerts from the acceptance fixture; they are never stored or checked") }
            return
        }
        isShowingFixture = false
        let loadStateOverride = dependencies.storeLoadStateOverride()
        if loadStateOverride == nil {
            _ = coreDataStack.persistentContainer
        }
        switch loadStateOverride ?? coreDataStack.storeLoadState {
        case .failedAndBackedUp, .failedBackup:
            // The alerts could not be read. Keep their pending notifications
            // and per-alert baselines intact for the next successful load.
            return
        case .notLoaded, .loaded:
            break
        }

        // Migrate from UserDefaults to Core Data if needed
        migrateLegacyAlerts()

        guard loadAlerts() else { return }
        let activeAlertIDs = Set(alerts.filter(\.isEnabled).map(\.id))
        let retainedPending = pendingNotifications.filter { activeAlertIDs.contains($0.key) }
        if retainedPending.count != pendingNotifications.count {
            pendingNotifications = retainedPending
            storePendingNotifications()
        }
        let retainedBaselines = alertBaselinePrices.filter { activeAlertIDs.contains($0.key) }
        if retainedBaselines.count != alertBaselinePrices.count {
            alertBaselinePrices = retainedBaselines
            storeAlertBaselinePrices()
        }
    }

    // MARK: - Alert Management

    /// Adds an alert, optionally seeding its own crossing history from the
    /// price shown when the user created it.
    func addAlert(_ alert: PriceAlert, initialPrice: Double? = nil) {
        guard !isShowingFixture else { return }
        // Save to Core Data on a background context
        let snapshot = alert
        performBackgroundWrite("addAlert") { context in
            let alertEntity = AlertEntity(context: context)
            alertEntity.id = snapshot.id
            alertEntity.symbol = snapshot.symbol
            alertEntity.alertType = snapshot.alertType.rawValue
            alertEntity.condition = snapshot.condition.rawValue
            alertEntity.threshold = snapshot.threshold
            alertEntity.isEnabled = snapshot.isEnabled
            alertEntity.createdAt = snapshot.createdAt
            alertEntity.lastTriggered = snapshot.lastTriggered
        }

        alerts.append(alert)
        if let initialPrice, initialPrice.isFinite, initialPrice > 0 {
            alertBaselinePrices[alert.id] = initialPrice
            storeAlertBaselinePrices()
        }
        if alert.isEnabled {
            ensureNotificationAuthorizationIfNeeded()
        }
        Task {
            await Logger.shared.info("✅ Added alert: \(alert.alertType.displayName) for \(alert.symbol ?? "portfolio")")
        }
    }

    func removeAlert(id: UUID) {
        guard !isShowingFixture else { return }
        // Remove from Core Data on a background context
        performBackgroundWrite("removeAlert") { context in
            let fetchRequest: NSFetchRequest<AlertEntity> = AlertEntity.fetchRequest()
            fetchRequest.predicate = NSPredicate(format: "id == %@", id as CVarArg)
            for alert in try context.fetch(fetchRequest) {
                context.delete(alert)
            }
        }

        alerts.removeAll { $0.id == id }
        alertBaselinePrices.removeValue(forKey: id)
        storeAlertBaselinePrices()
        clearPendingNotification(for: id)
        Task {
            await Logger.shared.info("Removed price alert")
        }
    }

    /// Changes an alert's condition or level in place, keeping its identity,
    /// creation date and paused state. The last-fired time is cleared: it
    /// belonged to the old condition. A supplied price starts a fresh crossing
    /// baseline for this alert alone.
    func updateAlert(id: UUID, condition: AlertCondition, threshold: Double, initialPrice: Double? = nil) {
        guard !isShowingFixture, let index = alerts.firstIndex(where: { $0.id == id }) else { return }
        let existing = alerts[index]

        performBackgroundWrite("updateAlert") { context in
            guard let alertEntity = try Self.alertEntity(id: id, in: context) else { return }
            alertEntity.condition = condition.rawValue
            alertEntity.threshold = threshold
            alertEntity.lastTriggered = nil
        }

        alerts[index] = PriceAlert(
            id: existing.id,
            symbol: existing.symbol,
            alertType: existing.alertType,
            condition: condition,
            threshold: threshold,
            isEnabled: existing.isEnabled,
            createdAt: existing.createdAt,
            lastTriggered: nil
        )
        if let initialPrice, initialPrice.isFinite, initialPrice > 0 {
            alertBaselinePrices[id] = initialPrice
        } else {
            alertBaselinePrices.removeValue(forKey: id)
        }
        storeAlertBaselinePrices()
        clearPendingNotification(for: id)
        Task {
            await Logger.shared.info("Updated price alert")
        }
    }

    func toggleAlert(id: UUID) {
        guard !isShowingFixture, let index = alerts.firstIndex(where: { $0.id == id }) else { return }

        let alert = alerts[index]
        let newEnabledState = !alert.isEnabled

        performBackgroundWrite("toggleAlert") { context in
            guard let alertEntity = try Self.alertEntity(id: id, in: context) else { return }
            alertEntity.isEnabled = newEnabledState
        }

        // Update in-memory alerts array, keeping the stored identity.
        var updated = alert
        updated.isEnabled = newEnabledState
        alerts[index] = updated

        if !newEnabledState {
            alertBaselinePrices.removeValue(forKey: id)
            storeAlertBaselinePrices()
            clearPendingNotification(for: id)
        }

        if newEnabledState {
            ensureNotificationAuthorizationIfNeeded()
        }

        Task {
            await Logger.shared.info("✅ Toggled alert \(id)")
        }
    }

    func getAlerts(for symbol: String) -> [PriceAlert] {
        alerts.filter { $0.symbol == symbol }
    }
    
    // MARK: - Price Monitoring

    /// One symbol's price, as `checkAlerts(_:)` takes it.
    struct PriceCheck {
        let symbol: String
        let currentPrice: Double
        /// The day's baseline (`RealTimeTrade.dayChangeBaseline`); NaN when unknown.
        let previousPrice: Double
        let currency: String
    }

    /// Checks one refresh's prices together. Price, alert-baseline and pending
    /// crossing ledgers are each saved once for the batch.
    func checkAlerts(_ checks: [PriceCheck]) {
        // Fixture alerts are never checked against prices.
        guard !isShowingFixture else { return }
        var rememberedPricesChanged = false
        var alertBaselinesChanged = false
        var pendingNotificationsChanged = false
        for check in checks {
            let changes = evaluateAlerts(for: check)
            rememberedPricesChanged = rememberedPricesChanged || changes.price
            alertBaselinesChanged = alertBaselinesChanged || changes.alertBaselines
            pendingNotificationsChanged = pendingNotificationsChanged || changes.pendingNotifications
        }
        if rememberedPricesChanged {
            storeLastKnownPrices()
        }
        if alertBaselinesChanged {
            storeAlertBaselinePrices()
        }
        if pendingNotificationsChanged {
            storePendingNotifications()
        }
    }

    private struct AlertChanges {
        let price: Bool
        let alertBaselines: Bool
        let pendingNotifications: Bool
    }

    /// Evaluates one symbol and reports which batch-level stores changed.
    private func evaluateAlerts(for check: PriceCheck) -> AlertChanges {
        let symbol = check.symbol
        let currentPrice = check.currentPrice
        let previousPrice = check.previousPrice
        guard currentPrice.isFinite, currentPrice > 0 else {
            return AlertChanges(price: false, alertBaselines: false, pendingNotifications: false)
        }
        let allSymbolAlerts = getAlerts(for: symbol)
        let symbolAlerts = allSymbolAlerts.filter { $0.isEnabled }

        // Get last known price or use previous close
        let lastPrice = lastKnownPrices[symbol] ?? previousPrice
        let previousClose = previousPrice.isFinite && previousPrice > 0 ? previousPrice : nil

        var baselinesChanged = false
        var pendingNotificationsChanged = false
        for alert in symbolAlerts {
            if pendingNotifications[alert.id] != nil {
                // The previous handoff failed or is still in flight. Reusing
                // the stored crossing prevents duplicates and preserves retry.
                schedulePendingNotification(for: alert)
            } else {
                let alertPreviousPrice = alertBaselinePrices[alert.id] ?? lastPrice
                if alert.conditionMet(
                    currentPrice: currentPrice,
                    previousPrice: alertPreviousPrice,
                    previousClose: previousClose
                ) {
                    // Check cooldown period (15 minutes) to avoid spam.
                    let coolingDown = alert.lastTriggered.map { Date().timeIntervalSince($0) < 900 } ?? false
                    if !coolingDown {
                        pendingNotifications[alert.id] = PendingNotification(
                            token: UUID(),
                            currentPrice: currentPrice,
                            currency: check.currency
                        )
                        pendingNotificationsChanged = true
                        schedulePendingNotification(for: alert)
                    }
                }
            }

            if alertBaselinePrices[alert.id] != nil,
               alertBaselinePrices[alert.id] != currentPrice {
                alertBaselinePrices[alert.id] = currentPrice
                baselinesChanged = true
            }
        }

        return AlertChanges(
            price: rememberPrice(currentPrice, for: symbol, hasAlerts: !allSymbolAlerts.isEmpty),
            alertBaselines: baselinesChanged,
            pendingNotifications: pendingNotificationsChanged
        )
    }

    // MARK: - Notifications

    private func ensureNotificationAuthorizationIfNeeded() {
        guard !isShowingFixture else { return }
        Task { await requestNotificationAuthorizationIfNeeded() }
    }

    /// Asks macOS for permission when it has never been asked, and otherwise
    /// records whether it was refused. Errors are logged, never thrown.
    func requestNotificationAuthorizationIfNeeded() async {
        guard !isShowingFixture else { return }
        let center = dependencies.notificationCenter()
        let status = await center.authorizationStatus()
        guard status == .notDetermined else {
            let denied = status == .denied
            notificationsDenied = denied
            if denied {
                await Logger.shared.debug("Price alerts are disabled because notification permission was denied")
            }
            return
        }

        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            if granted {
                await Logger.shared.info("Notification permissions granted")
            } else {
                notificationsDenied = true
            }
        } catch {
            let notificationError = error as NSError
            if notificationError.domain == UNErrorDomain,
               notificationError.code == UNError.Code.notificationsNotAllowed.rawValue {
                await Logger.shared.debug("Notification permission is not available for this application")
            } else {
                await Logger.shared.error("Notification permission error: \(error.localizedDescription)")
            }
        }
    }

    /// The category of every price-alert notification; a click on one opens Alerts.
    static let categoryIdentifier = StockbarNotificationRouting.priceAlertCategory

    /// The notification a met alert posts.
    static func notificationRequest(for alert: PriceAlert, currentPrice: Double, currency: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "🔔 Price Alert: \(alert.symbol ?? "Unknown")"

        let message: String
        switch alert.condition {
        case .above:
            message = "Price rose above \(alert.formattedThreshold(currency: currency)). Current: \(PriceAlert.money(currentPrice, currency: currency))"
        case .below:
            message = "Price fell below \(alert.formattedThreshold(currency: currency)). Current: \(PriceAlert.money(currentPrice, currency: currency))"
        case .percentChange:
            message = "Price changed by \(alert.formattedThreshold(currency: currency)). Current: \(PriceAlert.money(currentPrice, currency: currency))"
        }

        content.body = message
        content.sound = .default
        content.categoryIdentifier = categoryIdentifier

        return UNNotificationRequest(
            identifier: alert.id.uuidString,
            content: content,
            trigger: nil  // Send immediately
        )
    }

    private func schedulePendingNotification(for alert: PriceAlert) {
        guard !isShowingFixture,
              let pending = pendingNotifications[alert.id],
              notificationsInFlight[alert.id] != pending.token else { return }

        let request = Self.notificationRequest(
            for: alert,
            currentPrice: pending.currentPrice,
            currency: pending.currency
        )
        let center = dependencies.notificationCenter()
        let symbol = alert.symbol
        // Each post waits for the one before it, so alerts met in one price
        // pass reach macOS in the order they fired.
        let previous = lastPost
        let token = pending.token
        notificationsInFlight[alert.id] = token
        lastPost = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            guard self.pendingNotifications[alert.id]?.token == token,
                  self.notificationsInFlight[alert.id] == token,
                  self.alerts.contains(where: { $0.id == alert.id && $0.isEnabled }) else {
                self.notificationPostFinished(alertID: alert.id, token: token, accepted: false)
                return
            }
            let accepted = await Self.post(request, symbol: symbol, to: center)
            self.notificationPostFinished(alertID: alert.id, token: token, accepted: accepted)
        }
    }

    private func notificationPostFinished(alertID: UUID, token: UUID, accepted: Bool) {
        guard notificationsInFlight[alertID] == token else { return }
        notificationsInFlight.removeValue(forKey: alertID)
        guard pendingNotifications[alertID]?.token == token,
              alerts.contains(where: { $0.id == alertID && $0.isEnabled }) else { return }
        guard accepted else { return }

        pendingNotifications.removeValue(forKey: alertID)
        storePendingNotifications()
        updateLastTriggered(alertId: alertID)
    }

    /// Lets tests wait for ordered posts to finish without timing sleeps.
    func waitForNotificationPosts() async {
        await lastPost?.value
    }

    /// Hands a price-alert notification to the centre. Errors are logged, never thrown.
    @discardableResult
    static func post(
        _ request: UNNotificationRequest,
        symbol: String?,
        to center: any StockbarNotificationCentering
    ) async -> Bool {
        do {
            try await center.add(request)
            await Logger.shared.info("Sent price alert notification for \(symbol ?? "portfolio")")
            return true
        } catch {
            await Logger.shared.error("Failed to send notification: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Persistence

    private func loadAlerts() -> Bool {
        let fetchRequest: NSFetchRequest<AlertEntity> = AlertEntity.fetchRequest()
        fetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \AlertEntity.createdAt, ascending: false)]
        
        do {
            let alertEntities = try viewContext.fetch(fetchRequest)
            alerts = alertEntities.compactMap { entity -> PriceAlert? in
                guard let id = entity.id,
                      let conditionString = entity.condition,
                      let condition = AlertCondition(rawValue: conditionString),
                      let alertTypeString = entity.alertType,
                      let alertType = AlertType(rawValue: alertTypeString),
                      let createdAt = entity.createdAt else {
                    return nil
                }

                return PriceAlert(
                    id: id,
                    symbol: entity.symbol,
                    alertType: alertType,
                    condition: condition,
                    threshold: entity.threshold,
                    isEnabled: entity.isEnabled,
                    createdAt: createdAt,
                    lastTriggered: entity.lastTriggered
                )
            }
            
            Task {
                await Logger.shared.info("✅ Loaded \(alerts.count) alerts from Core Data")
            }
            return true
        } catch {
            Task {
                await Logger.shared.error("❌ Failed to load alerts: \(error.localizedDescription)")
            }
            alerts = []
            return false
        }
    }

    private func migrateLegacyAlerts() {
        // Check if legacy alerts exist in UserDefaults
        let userDefaultsKey = "priceAlerts"
        guard let data = dependencies.userDefaults().data(forKey: userDefaultsKey),
              let legacyAlerts = try? JSONDecoder().decode([PriceAlert].self, from: data) else {
            return
        }
        
        Task {
            await Logger.shared.info("📦 Migrating \(legacyAlerts.count) legacy alerts to Core Data...")
        }
        
        // This runs from init() and must finish before loadAlerts() reads the
        // store, so it is deliberately synchronous — but still on a background
        // context rather than viewContext. It is a one-time migration.
        let context = coreDataStack.newBackgroundContext()
        let migrationError: Error? = context.performAndWait {
            for alert in legacyAlerts {
                let alertEntity = AlertEntity(context: context)
                alertEntity.id = alert.id
                alertEntity.symbol = alert.symbol
                alertEntity.alertType = alert.alertType.rawValue
                alertEntity.condition = alert.condition.rawValue
                alertEntity.threshold = alert.threshold
                alertEntity.isEnabled = alert.isEnabled
                alertEntity.createdAt = alert.createdAt
                alertEntity.lastTriggered = alert.lastTriggered
            }

            do {
                try context.save()
                return nil
            } catch {
                return error
            }
        }

        if let migrationError {
            Task {
                await Logger.shared.error("❌ Failed to migrate alerts: \(migrationError.localizedDescription)")
            }
            return
        }

        // Remove from UserDefaults only after a successful migration
        dependencies.userDefaults().removeObject(forKey: userDefaultsKey)
        Task {
            await Logger.shared.info("✅ Successfully migrated \(legacyAlerts.count) alerts to Core Data")
        }
    }

    private func updateLastTriggered(alertId: UUID) {
        // Reached from checkAlerts() for every symbol at each refresh, so this must
        // not save synchronously on the main thread.
        let triggeredAt = Date()

        performBackgroundWrite("updateLastTriggered") { context in
            guard let alertEntity = try Self.alertEntity(id: alertId, in: context) else { return }
            alertEntity.lastTriggered = triggeredAt
        }

        // Update in-memory alerts array
        guard let index = alerts.firstIndex(where: { $0.id == alertId }) else { return }
        alerts[index].lastTriggered = triggeredAt
    }
    
    // MARK: - Portfolio Milestone Checking
    
}

extension PriceAlertService.PriceCheck {
    /// A holding's displayed price against its 1D baseline; nil without a usable price.
    init?(trade: RealTimeTrade, at now: Date = Date()) {
        let info = trade.realTimeInfo
        let price = info.getCurrentDisplayPrice()
        guard price.isFinite, price > 0 else { return nil }
        self.init(symbol: trade.trade.name, currentPrice: price,
                  previousPrice: trade.dayChangeBaseline(at: now), currency: info.currency ?? "USD")
    }
}
