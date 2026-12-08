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
}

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
