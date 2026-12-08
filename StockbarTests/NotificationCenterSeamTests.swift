import Foundation
@preconcurrency import UserNotifications
import XCTest
@testable import Stockbar

/// A notification centre for tests. It records what it is asked and never
/// reaches macOS. A request added with a trigger is pending until it is
/// removed or `deliverPending` fires it; one added with no trigger is
/// delivered at once and never pending. A failed `add` is recorded but neither
/// pending nor delivered. Unchecked `Sendable`: every stored property is read
/// and written only while holding `lock`.
final class RecordingNotificationCenter: StockbarNotificationCentering, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: UNAuthorizationStatus = .notDetermined
    private var _grantsAuthorization = true
    private var _authorizationError: Error?
    private var _addError: Error?
    private var _onRequestAuthorization: (@Sendable () -> Void)?
    private var _onAdd: (@Sendable () -> Void)?
    private var _beforeAdd: (@Sendable (String) async -> Void)?
    private var _statusReads = 0
    private var _requestedOptions: [UNAuthorizationOptions] = []
    private var _addedRequests: [UNNotificationRequest] = []
    private var _failingIdentifiers: Set<String> = []
    private var _pending: [UNNotificationRequest] = []
    private var _delivered: [UNNotificationRequest] = []
    private var _pendingReads = 0
    private var _removedIdentifiers: [[String]] = []
    private var _categoryCalls: [Set<UNNotificationCategory>] = []
    private var _delegateCalls: [(any StockbarNotificationCenterDelegating)?] = []

    private func locked<Value>(_ body: () -> Value) -> Value {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var status: UNAuthorizationStatus {
        get { locked { _status } }
        set { locked { _status = newValue } }
    }
    var grantsAuthorization: Bool {
        get { locked { _grantsAuthorization } }
        set { locked { _grantsAuthorization = newValue } }
    }
    /// Thrown by `requestAuthorization` when set; the options are still recorded.
    var authorizationError: Error? {
        get { locked { _authorizationError } }
        set { locked { _authorizationError = newValue } }
    }
    /// Thrown by `add` when set; the request is still recorded.
    var addError: Error? {
        get { locked { _addError } }
        set { locked { _addError = newValue } }
    }
    var onRequestAuthorization: (@Sendable () -> Void)? {
        get { locked { _onRequestAuthorization } }
        set { locked { _onRequestAuthorization = newValue } }
    }
    var onAdd: (@Sendable () -> Void)? {
        get { locked { _onAdd } }
        set { locked { _onAdd = newValue } }
    }
    /// Awaited by `add`, with the request's identifier, before the request is
    /// recorded: lets a test hold one post back.
    var beforeAdd: (@Sendable (String) async -> Void)? {
        get { locked { _beforeAdd } }
        set { locked { _beforeAdd = newValue } }
    }

    /// `add` throws for these identifiers; the request is still recorded.
    var failingIdentifiers: Set<String> {
        get { locked { _failingIdentifiers } }
        set { locked { _failingIdentifiers = newValue } }
    }

    var statusReads: Int { locked { _statusReads } }
    var pendingReads: Int { locked { _pendingReads } }
    /// The identifiers of each `removePendingRequests` call, in order.
    var removedIdentifiers: [[String]] { locked { _removedIdentifiers } }
    /// What is pending now, in the order it was added.
    var pending: [UNNotificationRequest] { locked { _pending } }
    /// Requests shown so far: added with no trigger, or fired by `deliverPending`.
    var delivered: [UNNotificationRequest] { locked { _delivered } }
    var requestedOptions: [UNAuthorizationOptions] { locked { _requestedOptions } }
    var addedRequests: [UNNotificationRequest] { locked { _addedRequests } }
    /// The categories of each `setCategories` call, in order.
    var categoryCalls: [Set<UNNotificationCategory>] { locked { _categoryCalls } }
    /// The delegate of each `setDelegate` call, in order. Held strongly,
    /// unlike the system centre.
    var delegateCalls: [(any StockbarNotificationCenterDelegating)?] { locked { _delegateCalls } }

    var isUntouched: Bool {
        locked {
            _statusReads == 0 && _requestedOptions.isEmpty && _addedRequests.isEmpty
                && _pendingReads == 0 && _removedIdentifiers.isEmpty
                && _categoryCalls.isEmpty && _delegateCalls.isEmpty
        }
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        locked {
            _statusReads += 1
            return _status
        }
    }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        let (callback, error, granted) = locked {
            _requestedOptions.append(options)
            return (_onRequestAuthorization, _authorizationError, _grantsAuthorization)
        }
        callback?()
        if let error { throw error }
        return granted
    }

    func add(_ request: UNNotificationRequest) async throws {
        await beforeAdd?(request.identifier)
        let (callback, error) = locked {
            _addedRequests.append(request)
            let error: Error? = _failingIdentifiers.contains(request.identifier) ? MadeUpNotificationError() : _addError
            if error == nil {
                // The system replaces a pending request with the same identifier.
                _pending.removeAll { $0.identifier == request.identifier }
                if request.trigger == nil {
                    _delivered.append(request)
                } else {
                    _pending.append(request)
                }
            }
            return (_onAdd, error)
        }
        callback?()
        if let error { throw error }
    }

    func pendingRequests() async -> [UNNotificationRequest] {
        locked {
            _pendingReads += 1
            return _pending
        }
    }

    func removePendingRequests(withIdentifiers identifiers: [String]) async {
        locked {
            _removedIdentifiers.append(identifiers)
            let removed = Set(identifiers)
            _pending.removeAll { removed.contains($0.identifier) }
        }
    }

    func setCategories(_ categories: Set<UNNotificationCategory>) {
        locked { _categoryCalls.append(categories) }
    }

    func setDelegate(_ delegate: (any StockbarNotificationCenterDelegating)?) {
        locked { _delegateCalls.append(delegate) }
    }

    /// Fires pending requests, as their time arriving would: each leaves
    /// pending and is delivered. Not a call the app makes.
    func deliverPending(_ identifiers: Set<String>? = nil) {
        locked {
            let firing = _pending.filter { identifiers?.contains($0.identifier) ?? true }
            let fired = Set(firing.map(\.identifier))
            _pending.removeAll { fired.contains($0.identifier) }
            _delivered.append(contentsOf: firing)
        }
    }

    /// Puts a request in pending without recording an `add`, as one left by
    /// an earlier run would be.
    func seedPending(_ request: UNNotificationRequest) {
        locked { _pending.append(request) }
    }
}

struct MadeUpNotificationError: Error {}

/// Which centre the app uses, and what the inert one answers.
final class NotificationCenterSeamTests: XCTestCase {
    func testATestRunUsesTheInertCentre() {
        XCTAssertTrue(StockbarNotificationCenters.current is StockbarInertNotificationCenter)
    }

    func testTheInertCentreGrantsEverythingAndPostsNothing() async throws {
        let center = StockbarInertNotificationCenter()
        let status = await center.authorizationStatus()
        XCTAssertEqual(status, .authorized)
        let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
        XCTAssertTrue(granted)
        let content = UNMutableNotificationContent()
        content.title = "Made up"
        try await center.add(UNNotificationRequest(identifier: "made-up", content: content, trigger: nil))
    }

    func testTheInertCentreAcceptsCategoriesAndADelegate() {
        let center = StockbarInertNotificationCenter()
        center.setCategories(StockbarNotificationRouting.categories)
        center.setDelegate(StockbarNotificationDelegate { _ in XCTFail("nothing reaches the inert centre") })
        center.setDelegate(nil)
    }

    func testTheRecordingCentreRecordsCategoriesAndTheDelegate() throws {
        let center = RecordingNotificationCenter()
        XCTAssertTrue(center.isUntouched)
        let categories = StockbarNotificationRouting.categories
        let delegate = StockbarNotificationDelegate { _ in }

        center.setCategories(categories)
        center.setDelegate(delegate)
        center.setDelegate(nil)

        XCTAssertEqual(center.categoryCalls, [categories])
        XCTAssertEqual(center.delegateCalls.count, 2)
        let recorded = try XCTUnwrap(center.delegateCalls.first ?? nil)
        XCTAssertTrue(recorded === delegate)
        XCTAssertNil(center.delegateCalls.last ?? nil)
        XCTAssertFalse(center.isUntouched)
        XCTAssertTrue(center.addedRequests.isEmpty)
        XCTAssertTrue(center.requestedOptions.isEmpty, "registering asks for no permission")
    }
}

/// Which page a click opens, and how a notification shows while Stockbar is in front.
final class StockbarNotificationRoutingTests: XCTestCase {
    func testAReminderOpensCalendarAndAPriceAlertOpensAlerts() {
        XCTAssertEqual(StockbarNotificationRouting.section(forCategory: "REMINDER"), .calendar)
        XCTAssertEqual(StockbarNotificationRouting.section(forCategory: "PRICE_ALERT"), .alerts)
    }

    func testAnUnknownOrMissingCategoryOpensNothing() {
        XCTAssertNil(StockbarNotificationRouting.section(forCategory: "MADE_UP"))
        XCTAssertNil(StockbarNotificationRouting.section(forCategory: "reminder"), "case matters")
        XCTAssertNil(StockbarNotificationRouting.section(forCategory: ""), "the informational notifications")
    }

    func testTheCategoryStringsAreUnchanged() {
        XCTAssertEqual(StockbarNotificationRouting.reminderCategory, "REMINDER")
        XCTAssertEqual(StockbarNotificationRouting.priceAlertCategory, "PRICE_ALERT")
    }

    func testBothCategoriesAreRegisteredWithNoActions() {
        let categories = StockbarNotificationRouting.categories
        XCTAssertEqual(Set(categories.map(\.identifier)), ["REMINDER", "PRICE_ALERT"])
        for category in categories {
            XCTAssertTrue(category.actions.isEmpty, category.identifier)
            XCTAssertTrue(category.intentIdentifiers.isEmpty, category.identifier)
        }
    }

    func testOnlyRemindersAndPriceAlertsAreShownInFront() {
        for category in [StockbarNotificationRouting.reminderCategory, StockbarNotificationRouting.priceAlertCategory] {
            XCTAssertEqual(StockbarNotificationRouting.presentation(forCategory: category), [.banner, .list, .sound])
        }
        // An informational notification carries no category: not shown in front, as before.
        XCTAssertEqual(StockbarNotificationRouting.presentation(forCategory: ""), [])
        XCTAssertEqual(StockbarNotificationRouting.presentation(forCategory: "SOMETHING_ELSE"), [])
    }
}

/// `StockbarNotificationPoster` on the recording centre.
@MainActor
final class StockbarNotificationPosterTests: XCTestCase {
    private func post(to center: RecordingNotificationCenter, playSound: Bool = true) async {
        await StockbarNotificationPoster.post(
            title: "Made-up title", body: "Made-up body", playSound: playSound, center: center
        )
    }

    func testFirstUseAsksAndPostsWhenGranted() async throws {
        let center = RecordingNotificationCenter()
        await post(to: center)

        XCTAssertEqual(center.requestedOptions, [[.alert, .sound]])
        let request = try XCTUnwrap(center.addedRequests.first)
        XCTAssertEqual(center.addedRequests.count, 1)
        XCTAssertEqual(request.content.title, "Made-up title")
        XCTAssertEqual(request.content.body, "Made-up body")
        XCTAssertEqual(request.content.sound, .default)
        XCTAssertEqual(request.content.categoryIdentifier, "", "no category")
        XCTAssertNil(request.trigger)
        XCTAssertNotNil(UUID(uuidString: request.identifier), "a fresh UUID identifier")
    }

    func testEachPostHasItsOwnIdentifier() async {
        let center = RecordingNotificationCenter()
        center.status = .authorized
        await post(to: center)
        await post(to: center)
        XCTAssertEqual(Set(center.addedRequests.map(\.identifier)).count, 2)
    }

    func testFirstUsePostsNothingWhenDeclinedOrWhenAskingFails() async {
        let declined = RecordingNotificationCenter()
        declined.grantsAuthorization = false
        await post(to: declined)
        XCTAssertEqual(declined.requestedOptions, [[.alert, .sound]])
        XCTAssertTrue(declined.addedRequests.isEmpty)

        let failed = RecordingNotificationCenter()
        failed.authorizationError = MadeUpNotificationError()
        await post(to: failed)
        XCTAssertEqual(failed.requestedOptions.count, 1)
        XCTAssertTrue(failed.addedRequests.isEmpty)
    }

    func testDeniedNeitherAsksNorPosts() async {
        let center = RecordingNotificationCenter()
        center.status = .denied
        await post(to: center)
        XCTAssertEqual(center.statusReads, 1)
        XCTAssertTrue(center.requestedOptions.isEmpty)
        XCTAssertTrue(center.addedRequests.isEmpty)
    }

    func testAuthorisedPostsWithoutAsking() async {
        for status in [UNAuthorizationStatus.authorized, .provisional] {
            let center = RecordingNotificationCenter()
            center.status = status
            await post(to: center)
            XCTAssertTrue(center.requestedOptions.isEmpty, "\(status.rawValue)")
            XCTAssertEqual(center.addedRequests.count, 1, "\(status.rawValue)")
        }
    }

    func testNoSoundWhenNotWanted() async throws {
        let center = RecordingNotificationCenter()
        center.status = .authorized
        await post(to: center, playSound: false)
        XCTAssertNil(try XCTUnwrap(center.addedRequests.first).content.sound)
    }

    func testAFailedPostIsNotThrown() async {
        let center = RecordingNotificationCenter()
        center.status = .authorized
        center.addError = MadeUpNotificationError()
        await post(to: center)
        XCTAssertEqual(center.addedRequests.count, 1)
    }
}

/// `PriceAlertService` on the recording centre: the requests it builds, when it
/// asks for permission, and what it records about the answer.
@MainActor
final class PriceAlertNotificationTests: XCTestCase {
    private func makeService(center: RecordingNotificationCenter) -> PriceAlertService {
        var dependencies = PriceAlertService.Dependencies()
        dependencies.notificationCenter = { center }
        return PriceAlertService(fixture: nil, dependencies: dependencies)
    }

    private func assertPriceAlertRequest(
        _ request: UNNotificationRequest, id: UUID, title: String, body: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(request.identifier, id.uuidString, file: file, line: line)
        XCTAssertEqual(request.content.title, title, file: file, line: line)
        XCTAssertEqual(request.content.body, body, file: file, line: line)
        XCTAssertEqual(request.content.sound, .default, file: file, line: line)
        XCTAssertEqual(request.content.categoryIdentifier, "PRICE_ALERT", file: file, line: line)
        XCTAssertNil(request.trigger, file: file, line: line)
    }

    func testRequestForEachCondition() {
        let above = PriceAlert(symbol: "FAKEUP", condition: .above, threshold: 150)
        assertPriceAlertRequest(
            PriceAlertService.notificationRequest(for: above, currentPrice: 151.25, currency: "GBP"),
            id: above.id,
            title: "🔔 Price Alert: FAKEUP",
            body: "Price rose above £150.00. Current: £151.25"
        )

        let below = PriceAlert(symbol: "FAKEDN", condition: .below, threshold: 25)
        assertPriceAlertRequest(
            PriceAlertService.notificationRequest(for: below, currentPrice: 24.5, currency: "USD"),
            id: below.id,
            title: "🔔 Price Alert: FAKEDN",
            body: "Price fell below $25.00. Current: $24.50"
        )

        let move = PriceAlert(symbol: "FAKEPC", condition: .percentChange, threshold: -3)
        assertPriceAlertRequest(
            PriceAlertService.notificationRequest(for: move, currentPrice: 97, currency: "GBP"),
            id: move.id,
            title: "🔔 Price Alert: FAKEPC",
            body: "Price changed by 3.0%. Current: £97.00"
        )

        let noSymbol = PriceAlert(symbol: nil, condition: .above, threshold: 10)
        XCTAssertEqual(
            PriceAlertService.notificationRequest(for: noSymbol, currentPrice: 11, currency: "GBP").content.title,
            "🔔 Price Alert: Unknown"
        )
    }

    func testPermissionIsAskedOnlyWhenNeverAsked() async {
        let center = RecordingNotificationCenter()
        let service = makeService(center: center)
        await service.requestNotificationAuthorizationIfNeeded()
        XCTAssertEqual(center.requestedOptions, [[.alert, .sound, .badge]])
        XCTAssertFalse(service.notificationsDenied, "granted")

        for status in [UNAuthorizationStatus.authorized, .provisional, .denied] {
            let answered = RecordingNotificationCenter()
            answered.status = status
            await makeService(center: answered).requestNotificationAuthorizationIfNeeded()
            XCTAssertEqual(answered.statusReads, 1, "\(status.rawValue)")
            XCTAssertTrue(answered.requestedOptions.isEmpty, "\(status.rawValue)")
            XCTAssertTrue(answered.addedRequests.isEmpty, "\(status.rawValue)")
        }
    }

    func testADeniedStatusIsRecordedAndAnAllowedOneClearsIt() async {
        let center = RecordingNotificationCenter()
        center.status = .denied
        let service = makeService(center: center)
        await service.requestNotificationAuthorizationIfNeeded()
        XCTAssertTrue(service.notificationsDenied)

        center.status = .authorized
        await service.requestNotificationAuthorizationIfNeeded()
        XCTAssertFalse(service.notificationsDenied)
        XCTAssertTrue(center.requestedOptions.isEmpty)
    }

    func testADeclinedRequestIsRecorded() async {
        let center = RecordingNotificationCenter()
        center.grantsAuthorization = false
        let service = makeService(center: center)
        await service.requestNotificationAuthorizationIfNeeded()
        XCTAssertEqual(center.requestedOptions, [[.alert, .sound, .badge]])
        XCTAssertTrue(service.notificationsDenied)
    }

    func testARequestErrorIsNotThrownAndChangesNothing() async {
        for error: Error in [
            MadeUpNotificationError(),
            NSError(domain: UNErrorDomain, code: UNError.Code.notificationsNotAllowed.rawValue)
        ] {
            let center = RecordingNotificationCenter()
            center.authorizationError = error
            let service = makeService(center: center)
            await service.requestNotificationAuthorizationIfNeeded()
            XCTAssertEqual(center.requestedOptions.count, 1)
            XCTAssertFalse(service.notificationsDenied)
        }
    }

    func testRefreshingThePermissionReadsTheStatusOnly() async {
        let center = RecordingNotificationCenter()
        center.status = .denied
        let service = makeService(center: center)
        await service.refreshNotificationPermission()
        XCTAssertTrue(service.notificationsDenied)
        center.status = .notDetermined
        await service.refreshNotificationPermission()
        XCTAssertFalse(service.notificationsDenied)
        XCTAssertEqual(center.statusReads, 2)
        XCTAssertTrue(center.requestedOptions.isEmpty)
    }

    func testAFailedPostIsNotThrown() async {
        let center = RecordingNotificationCenter()
        center.addError = MadeUpNotificationError()
        let alert = PriceAlert(symbol: "FAKEUP", condition: .above, threshold: 150)
        let request = PriceAlertService.notificationRequest(for: alert, currentPrice: 151, currency: "GBP")
        await PriceAlertService.post(request, symbol: alert.symbol, to: center)
        XCTAssertEqual(center.addedRequests.map(\.identifier), [alert.id.uuidString])
    }

    /// Adding an enabled alert asks through the seam, and a met alert posts
    /// the request `notificationRequest(for:currentPrice:currency:)` builds.
    func testAMetAlertAsksAndPostsThroughTheSeam() async throws {
        let center = RecordingNotificationCenter()
        let service = makeService(center: center)
        let defaults = StockbarRuntimeStorage.userDefaults
        let key = PriceAlertService.lastKnownPricesKey
        let storedBefore = defaults.object(forKey: key)
        let alert = PriceAlert(symbol: "FAKESEAM", condition: .above, threshold: 150)
        let check = PriceAlertService.PriceCheck(
            symbol: "FAKESEAM", currentPrice: 151.25, previousPrice: 149, currency: "GBP"
        )

        let asked = expectation(description: "permission asked")
        center.onRequestAuthorization = { asked.fulfill() }
        service.addAlert(alert)
        defer {
            service.removeAlert(id: alert.id)
            service.checkAlerts([check])  // Forgets the price of a symbol without alerts.
            defaults.set(storedBefore, forKey: key)
        }
        await fulfillment(of: [asked], timeout: 5)
        XCTAssertEqual(center.requestedOptions, [[.alert, .sound, .badge]])

        let posted = expectation(description: "notification posted")
        center.onAdd = { posted.fulfill() }
        service.checkAlerts([check])
        await fulfillment(of: [posted], timeout: 5)

        let request = try XCTUnwrap(center.addedRequests.first)
        XCTAssertEqual(center.addedRequests.count, 1)
        assertPriceAlertRequest(
            request, id: alert.id,
            title: "🔔 Price Alert: FAKESEAM",
            body: "Price rose above £150.00. Current: £151.25"
        )
    }

    /// Two alerts met in one price pass reach the centre in the order they
    /// fired, even when the first post is slow.
    func testAlertsMetInOnePassArePostedInOrder() async throws {
        let center = RecordingNotificationCenter()
        center.status = .authorized
        let service = makeService(center: center)
        let defaults = StockbarRuntimeStorage.userDefaults
        let key = PriceAlertService.lastKnownPricesKey
        let storedBefore = defaults.object(forKey: key)
        let first = PriceAlert(symbol: "FAKEONE", condition: .above, threshold: 150)
        let second = PriceAlert(symbol: "FAKETWO", condition: .above, threshold: 150)
        let checks = ["FAKEONE", "FAKETWO"].map {
            PriceAlertService.PriceCheck(symbol: $0, currentPrice: 151.25, previousPrice: 149, currency: "GBP")
        }
        service.addAlert(first)
        service.addAlert(second)
        defer {
            service.removeAlert(id: first.id)
            service.removeAlert(id: second.id)
            service.checkAlerts(checks)  // Forgets the prices of symbols without alerts.
            defaults.set(storedBefore, forKey: key)
        }

        // The first post is held back. Unchained, the second would arrive first.
        let firstIdentifier = first.id.uuidString
        center.beforeAdd = { identifier in
            if identifier == firstIdentifier { try? await Task.sleep(for: .milliseconds(150)) }
        }
        let posted = expectation(description: "both notifications posted")
        posted.expectedFulfillmentCount = 2
        center.onAdd = { posted.fulfill() }
        service.checkAlerts(checks)
        await fulfillment(of: [posted], timeout: 5)

        XCTAssertEqual(center.addedRequests.map(\.identifier), [first.id.uuidString, second.id.uuidString])
    }
}
