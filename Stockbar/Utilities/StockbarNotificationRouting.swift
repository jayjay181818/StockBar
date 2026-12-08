import Foundation
@preconcurrency import UserNotifications

/// What the app does with its own notifications: how one is shown while
/// Stockbar is in front, and which page a click on one opens. Pure, so the
/// notification delegate stays a thin relay and the decisions can be tested.
enum StockbarNotificationRouting {
    /// The category of a reminder (`ReminderScheduler`).
    static let reminderCategory = "REMINDER"
    /// The category of a met price alert (`PriceAlertService`).
    static let priceAlertCategory = "PRICE_ALERT"

    /// The categories registered at launch. They carry no actions: a click on
    /// the notification is the only response the app acts on.
    static var categories: Set<UNNotificationCategory> {
        Set([reminderCategory, priceAlertCategory].map {
            UNNotificationCategory(identifier: $0, actions: [], intentIdentifiers: [])
        })
    }

    /// How a notification is shown while Stockbar is the frontmost app: as it
    /// would be with Stockbar in the background. `.sound` plays only a sound
    /// the notification itself carries.
    static var presentation: UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    /// The page a click on a notification of this category opens; nil for
    /// one the app does not route (the informational notifications carry no
    /// category).
    static func section(forCategory identifier: String) -> StockbarMainSection? {
        switch identifier {
        case reminderCategory: .calendar
        case priceAlertCategory: .alerts
        default: nil
        }
    }
}
