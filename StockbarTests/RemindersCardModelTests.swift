import Foundation
@preconcurrency import UserNotifications
import XCTest
@testable import Stockbar

/// The recording centre, but each permission request stays open until
/// `answer()`, as macOS's prompt does until it is answered. Unchecked
/// `Sendable`: `held` is read and written only while holding `lock`.
private final class HeldPromptCenter: StockbarNotificationCentering, @unchecked Sendable {
    let recorder = RecordingNotificationCenter()
    private let lock = NSLock()
    private var held: CheckedContinuation<Void, Never>?

    var isHolding: Bool { lock.withLock { held != nil } }

    func answer() {
        let waiting = lock.withLock {
            let waiting = held
            held = nil
            return waiting
        }
        waiting?.resume()
    }

    func authorizationStatus() async -> UNAuthorizationStatus { await recorder.authorizationStatus() }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        await withCheckedContinuation { continuation in lock.withLock { held = continuation } }
        return try await recorder.requestAuthorization(options: options)
    }

    func add(_ request: UNNotificationRequest) async throws { try await recorder.add(request) }

    func pendingRequests() async -> [UNNotificationRequest] { await recorder.pendingRequests() }

    func removePendingRequests(withIdentifiers identifiers: [String]) async {
        await recorder.removePendingRequests(withIdentifiers: identifiers)
    }

    func setCategories(_ categories: Set<UNNotificationCategory>) { recorder.setCategories(categories) }

    func setDelegate(_ delegate: (any StockbarNotificationCenterDelegating)?) { recorder.setDelegate(delegate) }
}

/// `RemindersCardModel` on the recording centre and in-memory defaults. Never
/// the system centre: only a switch turned on or the button may ask.
@MainActor
final class RemindersCardModelTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var center: RecordingNotificationCenter!
    private var changes = 0
    /// How many times permission had been asked when each change was reported.
    private var asksSeenByChange: [Int] = []

    override func setUp() async throws {
        try await super.setUp()
        suiteName = TestDefaultsSuite.makeName("RemindersCard-")
        defaults = InMemoryTestDefaults(suiteName: suiteName)
        center = RecordingNotificationCenter()
        changes = 0
        asksSeenByChange = []
    }

    override func tearDown() async throws {
        defaults = nil
        center = nil
        TestDefaultsSuite.remove(suiteName)
        suiteName = nil
        try await super.tearDown()
    }

    private func makeModel() -> RemindersCardModel {
        RemindersCardModel(defaults: defaults, center: center, onChange: { [weak self] in
            guard let self else { return }
            changes += 1
            asksSeenByChange.append(center.requestedOptions.count)
        })
    }

    /// The prompt answered: `status` is what macOS then reports.
    private func promptAnswers(_ status: UNAuthorizationStatus) {
        let center = center!
        center.grantsAuthorization = status == .authorized
        center.onRequestAuthorization = { center.status = status }
    }

    private var saved: StockbarReminderSettings { StockbarReminderSettings.load(defaults: defaults) }

    // MARK: Defaults

    func testEverySwitchStartsOffAndNothingIsAskedWhenCreatedOrRefreshed() async {
        let model = makeModel()
        XCTAssertTrue(center.isUntouched)
        for item in RemindersCardModel.Switch.allCases {
            XCTAssertFalse(model.isOn(item))
        }
        XCTAssertEqual(model.settings, StockbarReminderSettings())
        XCTAssertNil(model.authorizationStatus)
        XCTAssertFalse(model.needsPermission)
        XCTAssertFalse(model.notificationsDenied)

        await model.refresh().value
        await model.refresh().value

        XCTAssertEqual(center.requestedOptions, [])
        XCTAssertEqual(center.statusReads, 2)
        XCTAssertEqual(model.authorizationStatus, .notDetermined)
        XCTAssertFalse(model.needsPermission, "Nothing is on, so nothing is needed")
        XCTAssertEqual(changes, 0)
        XCTAssertNil(defaults.object(forKey: StockbarReminderSettings.key), "Reading saves nothing")
    }

    // MARK: Turning a switch on

    func testOnWithPermissionNeverAskedAsksOnceThenSavesAndReports() async {
        promptAnswers(.authorized)
        let model = makeModel()

        let task = model.set(.exDividend, isOn: true)
        XCTAssertTrue(model.isOn(.exDividend), "The switch moves before any asking")
        XCTAssertEqual(saved, StockbarReminderSettings(exDividend: true), "Saved at once")
        await task.value

        XCTAssertEqual(center.requestedOptions, [[.alert, .sound]])
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(asksSeenByChange, [1], "The scheduler is told after the answer")
        XCTAssertEqual(model.authorizationStatus, .authorized)
        XCTAssertFalse(model.needsPermission)
        XCTAssertFalse(model.notificationsDenied)
    }

    func testOnWhenAlreadyAllowedDoesNotAsk() async {
        center.status = .authorized
        let model = makeModel()

        await model.set(.payment, isOn: true).value

        XCTAssertEqual(center.requestedOptions, [])
        XCTAssertEqual(saved, StockbarReminderSettings(payment: true))
        XCTAssertEqual(changes, 1)
        XCTAssertFalse(model.needsPermission)
        XCTAssertFalse(model.notificationsDenied)
    }

    func testOnWhenRefusedDoesNotAskAndReportsTheRefusal() async {
        center.status = .denied
        let model = makeModel()

        await model.set(.earnings, isOn: true).value

        XCTAssertEqual(center.requestedOptions, [])
        XCTAssertTrue(model.isOn(.earnings))
        XCTAssertEqual(saved, StockbarReminderSettings(earnings: true))
        XCTAssertEqual(changes, 1)
        XCTAssertTrue(model.notificationsDenied)
        XCTAssertFalse(model.needsPermission)
    }

    func testTwoSwitchesTurnedOnTogetherAskOnce() async {
        promptAnswers(.authorized)
        let model = makeModel()

        model.set(.exDividend, isOn: true)
        model.set(.payment, isOn: true)
        await model.waitUntilIdle()

        XCTAssertEqual(center.requestedOptions, [[.alert, .sound]])
        XCTAssertEqual(saved, StockbarReminderSettings(exDividend: true, payment: true))
        XCTAssertEqual(changes, 2)
    }

    // Good test: guards the fix for "Allow Notifications" offered behind the macOS prompt (2026-12-08).
    func testTheButtonIsNotOfferedWhileThePromptIsUp() async {
        let held = HeldPromptCenter()
        let model = RemindersCardModel(defaults: defaults, center: held, onChange: { [weak self] in
            self?.changes += 1
        })
        await model.refresh().value
        XCTAssertEqual(model.authorizationStatus, .notDetermined)

        let task = model.set(.payment, isOn: true)
        await settle { held.isHolding }

        XCTAssertTrue(model.isAsking)
        XCTAssertFalse(model.needsPermission, "No second offer behind macOS's prompt")
        XCTAssertEqual(changes, 0, "The scheduler is told once the prompt is answered")

        let recorder = held.recorder
        recorder.onRequestAuthorization = { recorder.status = .authorized }
        held.answer()
        await task.value

        XCTAssertFalse(model.isAsking)
        XCTAssertFalse(model.needsPermission)
        XCTAssertEqual(model.authorizationStatus, .authorized)
        XCTAssertEqual(recorder.requestedOptions, [[.alert, .sound]])
        XCTAssertEqual(changes, 1)
    }

    // MARK: Turning a switch off

    func testOffSavesReportsAndNeverAsks() async {
        StockbarReminderSettings(exDividend: true, payment: true).save(to: defaults)
        let model = makeModel()

        await model.set(.payment, isOn: false).value

        XCTAssertTrue(center.isUntouched, "Off neither asks nor reads the permission")
        XCTAssertEqual(saved, StockbarReminderSettings(exDividend: true))
        XCTAssertFalse(model.isOn(.payment))
        XCTAssertTrue(model.isOn(.exDividend))
        XCTAssertEqual(changes, 1)
    }

    // MARK: A prompt dismissed or declined

    func testADeclinedPromptLeavesTheSwitchOnAndTheButtonAsksAgain() async {
        center.grantsAuthorization = false
        let model = makeModel()

        await model.set(.earnings, isOn: true).value

        XCTAssertEqual(center.requestedOptions.count, 1)
        XCTAssertTrue(model.isOn(.earnings))
        XCTAssertEqual(saved, StockbarReminderSettings(earnings: true))
        XCTAssertTrue(model.needsPermission)
        XCTAssertEqual(changes, 1)

        promptAnswers(.authorized)
        await model.requestPermission().value

        XCTAssertEqual(center.requestedOptions, [[.alert, .sound], [.alert, .sound]])
        XCTAssertFalse(model.needsPermission)
        XCTAssertEqual(changes, 2, "A permission given by the button reaches the scheduler at once")
        XCTAssertEqual(asksSeenByChange, [1, 2])
    }

    func testAFailedRequestLeavesTheSwitchOnAndOffersTheButton() async {
        center.authorizationError = MadeUpNotificationError()
        let model = makeModel()

        await model.set(.exDividend, isOn: true).value

        XCTAssertEqual(center.requestedOptions.count, 1)
        XCTAssertTrue(model.isOn(.exDividend))
        XCTAssertEqual(saved, StockbarReminderSettings(exDividend: true))
        XCTAssertTrue(model.needsPermission)
        XCTAssertEqual(changes, 1)
    }

    // MARK: Settings saved by someone else

    func testImportedSettingsNeedPermissionAndNothingIsAskedUntilTheButton() async {
        let model = makeModel()
        await model.refresh().value
        XCTAssertFalse(model.needsPermission)

        // An import writes the switches while the page is open.
        StockbarReminderSettings(payment: true, earnings: true).save(to: defaults)
        await model.refresh().value

        XCTAssertTrue(model.isOn(.payment))
        XCTAssertTrue(model.isOn(.earnings))
        XCTAssertTrue(model.needsPermission)
        XCTAssertEqual(center.requestedOptions, [], "Re-reading is not asking")
        XCTAssertEqual(changes, 0)

        promptAnswers(.authorized)
        await model.requestPermission().value

        XCTAssertEqual(center.requestedOptions, [[.alert, .sound]])
        XCTAssertFalse(model.needsPermission)
        XCTAssertEqual(changes, 1)
    }

    func testImportedSettingsReadAtCreationAskNothing() async {
        StockbarReminderSettings(exDividend: true).save(to: defaults)
        let model = makeModel()
        XCTAssertTrue(model.isOn(.exDividend))
        XCTAssertTrue(center.isUntouched)

        await model.refresh().value

        XCTAssertTrue(model.needsPermission)
        XCTAssertEqual(center.requestedOptions, [])
    }

    func testRefusedAfterwardsInSystemSettingsIsReportedOnRefresh() async {
        center.status = .authorized
        let model = makeModel()
        await model.set(.payment, isOn: true).value
        XCTAssertFalse(model.notificationsDenied)

        center.status = .denied
        await model.refresh().value

        XCTAssertTrue(model.notificationsDenied)
        XCTAssertEqual(center.requestedOptions, [])
    }

    // MARK: Words and export

    func testTheSwitchesAreTheApprovedOnesInOrder() {
        XCTAssertEqual(RemindersCardModel.Switch.allCases.map(\.title), [
            "The day before a holding goes ex-dividend",
            "When a dividend is paid",
            "The day before earnings"
        ])
    }

    func testTheExportListCarriesTheSwitchesAsData() {
        XCTAssertEqual(SettingsTransferKeys.settingsKeys[StockbarReminderSettings.key], .data)
    }
}
