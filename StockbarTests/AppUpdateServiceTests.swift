import CryptoKit
import Sparkle
@testable import Stockbar
import XCTest

final class AppUpdateServiceTests: XCTestCase {
    private static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private func makeDefaults() throws -> UserDefaults {
        let name = TestDefaultsSuite.makeName("AppUpdateServiceTests-")
        addTeardownBlock { TestDefaultsSuite.remove(name) }
        return try XCTUnwrap(UserDefaults(suiteName: name))
    }

    // MARK: Channel

    func testChannelIsStableUntilAnotherIsStored() throws {
        let defaults = try makeDefaults()

        XCTAssertEqual(UpdateChannel.stored(in: defaults), .stable)

        defaults.set(UpdateChannel.testing.rawValue, forKey: UpdateChannel.defaultsKey)
        XCTAssertEqual(UpdateChannel.stored(in: defaults), .testing)
    }

    func testUnknownStoredChannelFallsBackToStable() throws {
        let defaults = try makeDefaults()
        defaults.set("nightly", forKey: UpdateChannel.defaultsKey)

        XCTAssertEqual(UpdateChannel.stored(in: defaults), .stable)
    }

    func testEachChannelSeesOnlyItsOwnBuildsBesidesReleasedOnes() {
        XCTAssertTrue(UpdateChannel.stable.allowedFeedChannels.isEmpty)
        XCTAssertEqual(UpdateChannel.testing.allowedFeedChannels, [UpdateChannel.testingFeedChannel])
        XCTAssertEqual(UpdateChannel.experimental.allowedFeedChannels, [UpdateChannel.experimentalFeedChannel])
    }

    func testStoredExperimentalChannelIsRead() throws {
        let defaults = try makeDefaults()
        defaults.set(UpdateChannel.experimental.rawValue, forKey: UpdateChannel.defaultsKey)

        XCTAssertEqual(UpdateChannel.stored(in: defaults), .experimental)
    }

    func testOnlyTheExperimentalChannelReadsTheExperimentalFeed() {
        let feed = "https://example.com/experimental/appcast.xml"

        XCTAssertEqual(UpdateChannel.experimental.feedOverride(experimentalFeed: feed, liveRequestsAllowed: true), feed)
        for channel in [UpdateChannel.stable, .testing] {
            XCTAssertNil(channel.feedOverride(experimentalFeed: feed, liveRequestsAllowed: true), channel.rawValue)
        }
    }

    func testExperimentalChannelWithoutAUsableFeedReadsTheOrdinaryOne() {
        for feed in [nil, "", "appcast.xml"] {
            XCTAssertNil(UpdateChannel.experimental.feedOverride(experimentalFeed: feed, liveRequestsAllowed: true))
        }
    }

    func testIsolatedRunReadsAnExperimentalFeedOnlyOnThisMac() {
        XCTAssertNil(UpdateChannel.experimental.feedOverride(
            experimentalFeed: "https://example.com/experimental/appcast.xml",
            liveRequestsAllowed: false
        ))
        let local = "http://127.0.0.1:8123/appcast.xml"
        XCTAssertEqual(UpdateChannel.experimental.feedOverride(experimentalFeed: local, liveRequestsAllowed: false), local)
    }

    /// Sparkle asks its delegate for the feed by an optional Objective-C method,
    /// so a method it could not find would leave every channel on the ordinary feed.
    @MainActor
    func testTheUpdaterIsToldWhichFeedEachChannelReads() {
        let feed = "https://example.com/experimental/appcast.xml"
        let selector = NSSelectorFromString("feedURLStringForUpdater:")

        for channel in UpdateChannel.allCases {
            let delegate = UpdaterDelegate(currentChannel: { channel }, experimentalFeed: feed, liveRequestsAllowed: true)

            XCTAssertTrue(delegate.responds(to: selector), channel.rawValue)
            let answer = delegate.perform(selector, with: nil)?.takeUnretainedValue() as? String
            XCTAssertEqual(answer, channel == .experimental ? feed : nil, channel.rawValue)
        }
    }

    /// `Scripts/release_feed.py` numbers an experimental build to sort between
    /// the testing builds around it; its tests sort the same list. Sparkle does
    /// the comparing in the app, and to Sparkle a missing part is 0: the build
    /// of a tagged commit, `<build>.0.0`, is the release itself.
    func testTheUpdaterOrdersBuildNumbersAsTheFeedScriptNumbersThem() {
        let updater = SUStandardVersionComparator.default
        let ascending = ["360", "360.0.1", "360.0.2", "360.3", "360.3.3", "360.3.4", "360.4",
                         "360.8", "360.8.1", "360.9", "370"]

        for (lower, higher) in zip(ascending, ascending.dropFirst()) {
            XCTAssertEqual(updater.compareVersion(lower, toVersion: higher), .orderedAscending, "\(lower) < \(higher)")
        }
        XCTAssertEqual(updater.compareVersion("370", toVersion: "370.0.0"), .orderedSame)
        XCTAssertEqual(updater.compareVersion("360.9", toVersion: "360.9.0"), .orderedSame)
    }

    /// The feeds are written by a Python script and read by the app; a testing
    /// or experimental build is only offered when both use the same channel name.
    func testFeedScriptWritesTheChannelNamesTheAppAllows() throws {
        let script = try releaseFeedScript()

        XCTAssertTrue(script.contains("TESTING = \"\(UpdateChannel.testingFeedChannel)\""))
        XCTAssertTrue(script.contains("EXPERIMENTAL = \"\(UpdateChannel.experimentalFeedChannel)\""))
    }

    private func releaseFeedScript() throws -> String {
        try String(
            contentsOf: Self.repositoryRoot.appendingPathComponent("Scripts/release_feed.py"),
            encoding: .utf8
        )
    }

    // MARK: Availability

    private func availability(
        isDevelopmentBuild: Bool = false,
        liveRequestsAllowed: Bool = true,
        feedURL: String? = "https://example.com/appcast.xml",
        publicKey: String? = "key"
    ) -> UpdaterAvailability {
        UpdaterAvailability.resolve(
            isDevelopmentBuild: isDevelopmentBuild,
            liveRequestsAllowed: liveRequestsAllowed,
            feedURL: feedURL,
            publicKey: publicKey
        )
    }

    func testReleasedBuildWithAFeedAndAKeyUpdates() {
        XCTAssertEqual(availability(), .available)
        XCTAssertNil(UpdaterAvailability.available.explanation)
    }

    func testPersonalReleaseNeverStartsThePublicUpdaterEvenWithAFeed() {
        let result = UpdaterAvailability.resolve(
            isDevelopmentBuild: false, liveRequestsAllowed: true,
            feedURL: "https://example.com/appcast.xml", publicKey: "key", isPersonalBuild: true
        )
        XCTAssertEqual(result, .personalBuild)
        XCTAssertNotNil(result.explanation)
    }

    func testDevelopmentBuildDoesNotUpdate() {
        XCTAssertEqual(availability(isDevelopmentBuild: true), .developmentBuild)
    }

    func testIsolatedRunDoesNotReachTheInternet() {
        XCTAssertEqual(availability(liveRequestsAllowed: false), .isolatedRun)
        XCTAssertEqual(availability(isDevelopmentBuild: true, liveRequestsAllowed: false), .isolatedRun)
    }

    func testIsolatedRunMayUseAFeedOnThisMac() {
        for feed in ["http://127.0.0.1:8123/appcast.xml", "http://localhost/appcast.xml", "http://[::1]:8123/appcast.xml"] {
            XCTAssertEqual(availability(liveRequestsAllowed: false, feedURL: feed), .available, feed)
        }
    }

    func testBuildWithoutAFeedOrAKeyDoesNotUpdate() {
        XCTAssertEqual(availability(feedURL: nil), .notConfigured)
        XCTAssertEqual(availability(feedURL: ""), .notConfigured)
        XCTAssertEqual(availability(feedURL: "appcast.xml"), .notConfigured)
        XCTAssertEqual(availability(publicKey: nil), .notConfigured)
        XCTAssertEqual(availability(publicKey: ""), .notConfigured)
    }

    func testEveryReasonUpdatesAreOffIsExplained() {
        for reason in [UpdaterAvailability.developmentBuild, .isolatedRun, .notConfigured] {
            XCTAssertNotNil(reason.explanation)
        }
    }

    func testTheTestRunItselfDoesNotStartTheUpdater() async {
        let state = await MainActor.run { AppUpdateService.shared.availability }

        XCTAssertNotEqual(state, .available)
    }

    // MARK: Shipped settings

    func testShippedUpdateSettingsRequireSignedUpdatesAndSendNoProfile() throws {
        let data = try Data(contentsOf: Self.repositoryRoot.appendingPathComponent("Stockbar/Info.plist"))
        let info = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )

        let feed = try XCTUnwrap(URL(string: try XCTUnwrap(info["SUFeedURL"] as? String)))
        XCTAssertEqual(feed.scheme, "https")
        XCTAssertEqual(feed.host, "raw.githubusercontent.com")

        let key = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(info["SUPublicEDKey"] as? String)))
        XCTAssertEqual(key.count, 32)

        XCTAssertEqual(info["SURequireSignedFeed"] as? Bool, true)
        XCTAssertEqual(info["SUVerifyUpdateBeforeExtraction"] as? Bool, true)
        XCTAssertEqual(info["SUEnableSystemProfiling"] as? Bool, false)
    }

    /// The app reads each feed from the branch the release workflow publishes
    /// it to, and the script names both branches.
    func testShippedFeedsAreTheBranchesTheFeedScriptPublishes() throws {
        let data = try Data(contentsOf: Self.repositoryRoot.appendingPathComponent("Stockbar/Info.plist"))
        let info = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        let script = try releaseFeedScript()
        let repository = "https://raw.githubusercontent.com/jayjay181818/StockBar"

        for (key, constant) in [("SUFeedURL", "FEED_BRANCH"), (UpdateChannel.experimentalFeedKey, "EXPERIMENTAL_FEED_BRANCH")] {
            let assignment = try XCTUnwrap(
                script.split(separator: "\n").first { $0.hasPrefix("\(constant) = \"") },
                constant
            )
            let branch = assignment.dropFirst("\(constant) = \"".count).dropLast()
            XCTAssertEqual(info[key] as? String, "\(repository)/\(branch)/appcast.xml", key)
        }
        XCTAssertNotEqual(info["SUFeedURL"] as? String, info[UpdateChannel.experimentalFeedKey] as? String)
    }
}

extension AppUpdateServiceTests {
    func testPrivateUpdatesRequirePersonalReleaseAndLiveAccess() {
        func resolve(_ live: Bool, _ personal: Bool, _ debug: Bool = false) -> UpdaterAvailability {
            UpdaterAvailability.resolve(
                isDevelopmentBuild: debug, liveRequestsAllowed: live,
                feedURL: nil, publicKey: nil, isPersonalBuild: personal, hasPersonalSource: true
            )
        }
        XCTAssertEqual(resolve(true, true), .personalDrive)
        XCTAssertEqual(resolve(false, true), .isolatedRun)
        XCTAssertEqual(resolve(true, false), .notConfigured)
        XCTAssertEqual(resolve(true, true, true), .personalBuild)
        XCTAssertNil(PersonalUpdateSource.current())
        XCTAssertNil(UpdaterAvailability.personalDrive.explanation)
    }

    func testPrivateScheduleIsIndependentAndDefaultsToDailyChecks() throws {
        let defaults = try makeDefaults()
        defaults.set(false, forKey: "SUEnableAutomaticChecks")
        XCTAssertTrue(PersonalUpdateSource.automatic(in: defaults))
        defaults.set(false, forKey: PersonalUpdateSource.automaticKey)
        XCTAssertFalse(PersonalUpdateSource.automatic(in: defaults))
        let now = Date()
        XCTAssertTrue(PersonalUpdateSource.isDue(lastCheck: nil, now: now))
        XCTAssertTrue(PersonalUpdateSource.isDue(lastCheck: now.addingTimeInterval(-86_400), now: now))
        XCTAssertFalse(PersonalUpdateSource.isDue(lastCheck: now.addingTimeInterval(-1), now: now))
        XCTAssertTrue(PersonalUpdateSource.isDue(lastCheck: now.addingTimeInterval(10), now: now))
    }

    func testPersonalReleasesUseOnlyCanonicalNumericAnnouncements() {
        let names = ["396.9", "396.10", "396.10.1", "../397", "399.", "397..1", "398.01", "400.1.2.3",
                     "-1", "401 (conflict)", "99999999999"].map { "Stockbar-Personal-\($0).update" }
        let latest = PersonalUpdate.newest(in: names + ["Stockbar-Personal-397.zip", "Stockbar-398.update"])
        XCTAssertEqual(latest, "396.10.1")
        let update = PersonalUpdate(build: "396.10", digest: Data())
        XCTAssertTrue(update.isNewer(than: "396.9.99"))
        XCTAssertFalse(update.isNewer(than: "396.10.0"))
        XCTAssertFalse(update.isNewer(than: "397"))
        XCTAssertFalse(update.isNewer(than: "unknown"))
    }

    func testSignedAnnouncementBindsBuildAndArchiveBeforeExtraction() throws {
        let signing = Curve25519.Signing.PrivateKey()
        let key = signing.publicKey.rawRepresentation.base64EncodedString()
        let archive = Data("fixture".utf8)
        let payload = Data("Stockbar-Personal-v1\n396.3\n".utf8) + Data(SHA256.hash(data: archive))
        let notice = try signing.signature(for: payload) + payload
        let update = try PersonalUpdate.verify(notice, build: "396.3", key: key)
        XCTAssertEqual(update.archiveName, "Stockbar-Personal-396.3.zip")
        XCTAssertNoThrow(try update.verifyArchive(archive))
        XCTAssertThrowsError(try update.verifyArchive(archive + Data([1])))
        XCTAssertThrowsError(try PersonalUpdate.verify(notice, build: "397", key: key))
        XCTAssertThrowsError(try PersonalUpdate.verify(notice, build: "396.3", key: Data(count: 32).base64EncodedString()))
        for invalid in [Data(), Data(notice.dropFirst()), notice + Data([0])] {
            XCTAssertThrowsError(try PersonalUpdate.verify(invalid, build: "396.3", key: key))
        }
    }

    func testPrivateReleaseRequiresSameIdentityKeyVersionAndNoFeed() throws {
        let identity = PersonalUpdateIdentity(bundleID: "com.example.stockbar", appID: "test", team: "fixture", key: "local")
        let valid: [String: Any] = ["StockbarPersonalRelease": true, PersonalUpdate.keyName: "local",
                                    "CFBundleExecutable": "Stockbar", "CFBundleIdentifier": identity.bundleID,
                                    "CFBundleVersion": "397", "SUEnableAutomaticChecks": false, "LSMinimumSystemVersion": "15.4"]
        try identity.validate(valid, build: "397")
        let invalid: [String: Any] = ["StockbarPersonalRelease": false, PersonalUpdate.keyName: "public",
                                      "CFBundleIdentifier": "other", "CFBundleVersion": "396",
                                      "SUEnableAutomaticChecks": true, "SUFeedURL": "public",
                                      "StockbarExperimentalFeedURL": "public", "LSMinimumSystemVersion": "999.0"]
        for (key, value) in invalid {
            var changed = valid
            changed[key] = value
            XCTAssertThrowsError(try identity.validate(changed, build: "397"), key)
        }
    }

    func testDriveRejectsOrdinaryFoldersAndLinkedItemsAndSwapCanRollBack() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }
        XCTAssertThrowsError(try PersonalUpdateDrive.validate(root, directory: true))
        let stage = StagedPersonalUpdate(directory: root)
        let installed = root.appendingPathComponent("Installed.app")
        let alias = root.appendingPathComponent("Alias.app")
        try manager.createDirectory(at: installed, withIntermediateDirectories: false)
        try manager.createDirectory(at: stage.app, withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: alias, withDestinationURL: installed)
        try Data([1]).write(to: installed.appendingPathComponent("old"))
        XCTAssertThrowsError(try stage.swap(with: alias))
        XCTAssertThrowsError(try PersonalUpdateDrive.validate(alias, directory: true))
        try stage.swap(with: installed)
        XCTAssertTrue(manager.fileExists(atPath: stage.app.appendingPathComponent("old").path))
        try stage.swap(with: installed)
        XCTAssertTrue(manager.fileExists(atPath: installed.appendingPathComponent("old").path))
        XCTAssertThrowsError(try PersonalUpdateIdentity(bundleID: "test", appID: "a", team: "b", key: "c")
            .verify(installed, build: "397"))
    }
}
