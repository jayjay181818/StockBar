import Foundation
@preconcurrency import UserNotifications

/// The one door to the system notification centre. Everything that asks for
/// permission or posts a notification goes through this protocol, so tests and
/// acceptance copies can use a centre that never reaches macOS.
///
/// This is the only file in `Stockbar/` that may name the system class
/// (`Scripts/validate_invariants.sh`, rule 11).
protocol StockbarNotificationCentering: Sendable {
    func authorizationStatus() async -> UNAuthorizationStatus
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool
    func add(_ request: UNNotificationRequest) async throws
    func pendingRequests() async -> [UNNotificationRequest]
    func removePendingRequests(withIdentifiers identifiers: [String]) async
    /// Registers the app's notification categories. Asks for no permission.
    func setCategories(_ categories: Set<UNNotificationCategory>)
    /// Sets the centre's delegate, which the centre holds weakly. Asks for no
    /// permission.
    func setDelegate(_ delegate: (any StockbarNotificationCenterDelegating)?)
}

/// The system centre's delegate protocol, under a name the rest of the app and
/// the tests may use without naming the system class (rule 11 matches any
/// identifier that contains it).
typealias StockbarNotificationCenterDelegating = UNUserNotificationCenterDelegate

/// A literal pass-through to the system notification centre.
struct StockbarLiveNotificationCenter: StockbarNotificationCentering {
    func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        try await UNUserNotificationCenter.current().requestAuthorization(options: options)
    }

    func add(_ request: UNNotificationRequest) async throws {
        try await UNUserNotificationCenter.current().add(request)
    }

    func pendingRequests() async -> [UNNotificationRequest] {
        await UNUserNotificationCenter.current().pendingNotificationRequests()
    }

    func removePendingRequests(withIdentifiers identifiers: [String]) async {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func setCategories(_ categories: Set<UNNotificationCategory>) {
        UNUserNotificationCenter.current().setNotificationCategories(categories)
    }

    func setDelegate(_ delegate: (any StockbarNotificationCenterDelegating)?) {
        UNUserNotificationCenter.current().delegate = delegate
    }
}

/// Never asks, posts or schedules anything. Used under XCTest and in
/// acceptance copies, which run inside the app on a real Mac, where a
/// permission prompt or a notification would be real.
struct StockbarInertNotificationCenter: StockbarNotificationCentering {
    func authorizationStatus() async -> UNAuthorizationStatus { .authorized }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool { true }

    func add(_ request: UNNotificationRequest) async throws {}

    func pendingRequests() async -> [UNNotificationRequest] { [] }

    func removePendingRequests(withIdentifiers identifiers: [String]) async {}

    func setCategories(_ categories: Set<UNNotificationCategory>) {}

    func setDelegate(_ delegate: (any StockbarNotificationCenterDelegating)?) {}
}

enum StockbarNotificationCenters {
    /// The inert centre whenever the runtime is isolated (an XCTest run or an
    /// acceptance copy); the system centre otherwise.
    static var current: any StockbarNotificationCentering {
        if StockbarRuntimeStorage.acceptance.isEnabled {
            return StockbarInertNotificationCenter()
        }
        return StockbarLiveNotificationCenter()
    }
}

/// The system centre's delegate: banners while Stockbar is in front, and a
/// click on one opens its page. It only relays; `StockbarNotificationRouting`
/// makes every decision. Called on whatever queue the system chooses, so it
/// holds nothing but an immutable main-actor closure.
final class StockbarNotificationDelegate: NSObject, StockbarNotificationCenterDelegating, Sendable {
    private let open: @MainActor (StockbarMainSection) -> Void

    init(open: @escaping @MainActor (StockbarMainSection) -> Void) {
        self.open = open
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler(StockbarNotificationRouting.presentation(
            forCategory: notification.request.content.categoryIdentifier
        ))
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        defer { completionHandler() }
        // Only a click on the notification itself; a dismissal does nothing.
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let section = StockbarNotificationRouting.section(
                forCategory: response.notification.request.content.categoryIdentifier
              ) else { return }
        let open = self.open
        Task { @MainActor in open(section) }
    }
}
