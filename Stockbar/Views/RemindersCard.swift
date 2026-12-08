//
//  RemindersCard.swift
//  Stockbar
//
//  The Reminders card on the Alerts page.
//

import SwiftUI
@preconcurrency import UserNotifications

/// What the Reminders card shows and changes: the three switches, kept in
/// `StockbarReminderSettings`, and whether macOS lets Stockbar notify.
///
/// It asks macOS for permission only when a switch is turned on while the
/// permission has never been asked, or when the card's button is pressed.
/// Creating it and `refresh()` only read.
///
/// The settings are read and written through the injected defaults, never
/// through `@AppStorage`: the key has dots in it, and a defaults key with dots
/// cannot be observed.
@MainActor
@Observable
final class RemindersCardModel {
    enum Switch: CaseIterable, Identifiable {
        case exDividend
        case payment
        case earnings

        var id: Self { self }

        var title: String {
            switch self {
            case .exDividend: "The day before a holding goes ex-dividend"
            case .payment: "When a dividend is paid"
            case .earnings: "The day before earnings"
            }
        }

        fileprivate var keyPath: WritableKeyPath<StockbarReminderSettings, Bool> {
            switch self {
            case .exDividend: \.exDividend
            case .payment: \.payment
            case .earnings: \.earnings
            }
        }
    }

    private(set) var settings: StockbarReminderSettings
    /// The permission as last read; nil until the first read.
    private(set) var authorizationStatus: UNAuthorizationStatus?
    /// True while macOS's prompt is up, so the card does not offer to ask
    /// again behind it.
    private(set) var isAsking = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let center: any StockbarNotificationCentering
    @ObservationIgnored private let onChange: @MainActor () -> Void
    /// The last run queued; each waits for the one before it, so two switches
    /// turned on together cannot both find the permission unasked and ask twice.
    @ObservationIgnored private var tail: Task<Void, Never>?

    /// - Parameter onChange: called after each change, once any asking is done.
    init(defaults: UserDefaults,
         center: any StockbarNotificationCentering,
         onChange: @escaping @MainActor () -> Void) {
        self.defaults = defaults
        self.center = center
        self.onChange = onChange
        settings = StockbarReminderSettings.load(defaults: defaults)
    }

    /// The app's store and centre; a change tells the running scheduler.
    static func live() -> RemindersCardModel {
        RemindersCardModel(defaults: StockbarRuntimeStorage.userDefaults,
                           center: StockbarNotificationCenters.current,
                           onChange: { ReminderScheduler.shared?.settingsChanged() })
    }

    /// A switch is on but macOS has never been asked (the settings came by
    /// import, or the prompt was dismissed). The card offers to ask.
    var needsPermission: Bool { settings.anyOn && authorizationStatus == .notDetermined && !isAsking }

    /// A switch is on but notifications are turned off for Stockbar.
    var notificationsDenied: Bool { settings.anyOn && authorizationStatus == .denied }

    func isOn(_ item: Switch) -> Bool { settings[keyPath: item.keyPath] }

    /// Saves the switch at once. Turning one on then asks for permission if it
    /// has never been asked; turning one off never asks. Then `onChange`.
    @discardableResult
    func set(_ item: Switch, isOn: Bool) -> Task<Void, Never> {
        settings[keyPath: item.keyPath] = isOn
        settings.save(to: defaults)
        return enqueue { model in
            if isOn {
                let status = await model.center.authorizationStatus()
                model.authorizationStatus = status
                if status == .notDetermined { await model.ask() }
            }
            model.onChange()
        }
    }

    /// The card's "Allow Notifications…" button: asks, then `onChange`, so a
    /// permission just given schedules what the switches want straight away.
    @discardableResult
    func requestPermission() -> Task<Void, Never> {
        enqueue { model in
            await model.ask()
            model.onChange()
        }
    }

    /// Re-reads the switches (an import may have changed them) and the
    /// permission (it can change in System Settings at any time). Never asks.
    @discardableResult
    func refresh() -> Task<Void, Never> {
        settings = StockbarReminderSettings.load(defaults: defaults)
        return enqueue { model in
            model.authorizationStatus = await model.center.authorizationStatus()
        }
    }

    /// Waits for every run queued so far.
    func waitUntilIdle() async {
        await tail?.value
    }

    private func ask() async {
        isAsking = true
        // Cleared after the status is read again, so the card never shows the
        // status from before the answer.
        defer { isAsking = false }
        do {
            _ = try await center.requestAuthorization(options: [.alert, .sound])
        } catch {
            await Logger.shared.debug("Reminders: notification permission request failed: \(type(of: error))")
        }
        authorizationStatus = await center.authorizationStatus()
    }

    private func enqueue(_ run: @escaping @MainActor (RemindersCardModel) async -> Void) -> Task<Void, Never> {
        let previous = tail
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await run(self)
        }
        tail = task
        return task
    }
}

/// The words the card shows beyond its switches.
enum RemindersCardText {
    static let title = "Reminders"
    static let source = "From the Calendar"
    static let caption = "Uses the dates on the Calendar. Estimated dates are skipped. Reminders arrive at 09:00."
    static let yahooCaption = "For this portfolio the dates come from Yahoo: payment dates for US shares only, "
        + "and none for funds or investment trusts."
    static let needsPermission = "Stockbar has not been allowed to send notifications yet."
    static let allowButton = "Allow Notifications…"
}

/// The Reminders card: three switches, each off until turned on, for
/// notifications of the Calendar's dividend and earnings dates.
struct RemindersCard: View {
    let model: RemindersCardModel
    /// True with Folync off: a local or Trading 212 portfolio, whose dates
    /// come from Yahoo. With Folync on, its dates are Folync's.
    let datesFromYahoo: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(RemindersCardText.title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                // The sidebar's badge, drawn the same way.
                Text("New")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .stockbarPill(tint: .accentColor)
                    .accessibilityHidden(true)
                Spacer(minLength: 12)
                Text(RemindersCardText.source)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 0) {
                ForEach(RemindersCardModel.Switch.allCases) { item in
                    Divider()
                    StockbarSettingsRow(item.title) {
                        Toggle(item.title, isOn: binding(item))
                    }
                    .padding(.vertical, 7)
                }

                if model.needsPermission {
                    Divider()
                    HStack(alignment: .center, spacing: 16) {
                        Text(RemindersCardText.needsPermission)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(RemindersCardText.allowButton) { _ = model.requestPermission() }
                            .fixedSize()
                    }
                    .padding(.vertical, 7)
                }
            }
            .toggleStyle(StockbarSettingsSwitchStyle())

            VStack(alignment: .leading, spacing: 4) {
                Text(RemindersCardText.caption)
                if datesFromYahoo {
                    Text(RemindersCardText.yahooCaption)
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .stockbarCard()
    }

    private func binding(_ item: RemindersCardModel.Switch) -> Binding<Bool> {
        Binding(get: { model.isOn(item) }, set: { _ = model.set(item, isOn: $0) })
    }
}
