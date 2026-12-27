@preconcurrency import CoreData
import SwiftUI
import XCTest
@testable import Stockbar

/// Settings export and import. Every test uses its own defaults suite,
/// temporary directory, configuration file and test-only Keychain services;
/// nothing reads or writes the real app data or production Keychain items.
final class SettingsTransferTests: XCTestCase {
    private let password = "correct horse battery"
    private var root: URL!
    private var sides: [TransferSide] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("StockbarSettingsTransferTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        sides.forEach { $0.removeArtifacts() }
        sides = []
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: - Round trips

    func testSettingsAndKeysRoundTripIntoFreshIsolatedStores() async throws {
        let source = try makeSide("source")
        source.defaults.set("dark", forKey: "appearanceMode")
        source.defaults.set(900.0, forKey: "refreshInterval")
        source.defaults.set(3, forKey: MenuBarDisplaySettings.UserDefaultsKey.decimalPlaces)
        source.defaults.set(true, forKey: "trading212.enabled")
        source.defaults.set("live", forKey: "trading212.environment")
        let folyncSettings = try JSONEncoder().encode(FolyncStoredSettings(
            isEnabled: true, baseURL: "https://folync.example.test", scopeID: "all", pollingIntervalSeconds: 60
        ))
        source.defaults.set(folyncSettings, forKey: "folync.portfolio-source.settings.v2")
        try source.configuration.applyImportedValues(
            fmpAPIKey: "fmp-test-key", twelveDataAPIKey: "td-test-key", dataSourcePriority: ["fmp", "yfinance"]
        )
        let live = Trading212AuthConfiguration(apiKey: "t212-live-key", apiSecret: "t212-live-secret")
        let demo = Trading212AuthConfiguration(apiKey: "t212-demo-key", apiSecret: "t212-demo-secret")
        try source.trading212.save(live, environment: .live)
        try source.trading212.save(demo, environment: .demo)
        try source.folync.save(token: "folync-test-token", for: "https://folync.example.test")

        let target = try makeSide("target")
        target.defaults.set(false, forKey: "showColorCoding")

        let file = root.appendingPathComponent("settings.stockbarexport")
        let manifest = try await source.service.export(.settingsAndKeys, password: password, to: file)
        XCTAssertEqual(manifest.exportType, .settingsAndKeys)
        XCTAssertNil(manifest.databaseBytes)

        let prepared = try await target.service.prepareImport(from: file, password: password)
        XCTAssertFalse(prepared.includesDatabase)
        XCTAssertEqual(prepared.preview.settingsCount, 6)
        XCTAssertTrue(prepared.preview.includesDataSourcePriority)
        XCTAssertEqual(prepared.preview.credentialNames.count, 5)
        try await target.service.apply(prepared) { XCTFail("No portfolio backup for settings only"); return false }

        XCTAssertEqual(target.defaults.string(forKey: "appearanceMode"), "dark")
        XCTAssertEqual(target.defaults.double(forKey: "refreshInterval"), 900, accuracy: 0.001)
        XCTAssertEqual(target.defaults.object(forKey: MenuBarDisplaySettings.UserDefaultsKey.decimalPlaces) as? Int, 3)
        XCTAssertEqual(target.defaults.object(forKey: "trading212.enabled") as? Bool, true)
        XCTAssertEqual(target.defaults.data(forKey: "folync.portfolio-source.settings.v2"), folyncSettings)
        XCTAssertNil(target.defaults.object(forKey: "showColorCoding"), "Allowlisted settings absent from the file reset to defaults")

        let configuration = try target.configuration.exportableValues()
        XCTAssertEqual(configuration.fmpAPIKey, "fmp-test-key")
        XCTAssertEqual(configuration.twelveDataAPIKey, "td-test-key")
        XCTAssertEqual(configuration.dataSourcePriority, ["fmp", "yfinance"])
        XCTAssertEqual(try target.trading212.load(environment: .live), live)
        XCTAssertEqual(try target.trading212.load(environment: .demo), demo)
        XCTAssertEqual(try target.folync.load(for: "https://folync.example.test/any/path"), "folync-test-token")
    }

    func testCredentialsMissingFromTheFileAreLeftUnchanged() async throws {
        let source = try makeSide("source")
        try source.configuration.applyImportedValues(fmpAPIKey: "fmp-only", twelveDataAPIKey: nil, dataSourcePriority: nil)

        let target = try makeSide("target")
        try target.configuration.applyImportedValues(fmpAPIKey: "old-fmp", twelveDataAPIKey: "keep-td", dataSourcePriority: nil)
        let existing = Trading212AuthConfiguration(apiKey: "keep-key", apiSecret: "keep-secret")
        try target.trading212.save(existing, environment: .live)
        try target.folync.save(token: "keep-folync", for: Self.oldFolyncAddress)

        let file = root.appendingPathComponent("fmp.stockbarexport")
        _ = try await source.service.export(.settingsAndKeys, password: password, to: file)
        let prepared = try await target.service.prepareImport(from: file, password: password)
        XCTAssertEqual(prepared.preview.credentialNames, ["Financial Modeling Prep API key"])
        try await target.service.apply(prepared) { true }

        let configuration = try target.configuration.exportableValues()
        XCTAssertEqual(configuration.fmpAPIKey, "fmp-only")
        XCTAssertEqual(configuration.twelveDataAPIKey, "keep-td")
        XCTAssertEqual(try target.trading212.load(environment: .live), existing)
        XCTAssertEqual(try target.folync.load(), "keep-folync")
    }

    // Good test: guards the fix for a relaunch undoing a successful restore (2026-12-13).
    func testEverythingRoundTripReplacesStoreWithTradesAndSnapshots() async throws {
        let source = try makeSide("source", withStore: true)
        try source.store?.insertPortfolio(trades: ["AAPL", "VOD.L", "MSFT"], snapshots: 2, priceSnapshots: 4)
        source.defaults.set(3, forKey: "coreDataMigrationVersion")
        source.defaults.set(1, forKey: "ohlc.pence-rescale.version")
        source.defaults.set(["AAPL", "VOD.L", "MSFT"], forKey: "stockDisplayOrder")
        source.defaults.set("light", forKey: "appearanceMode")
        let brokerLinks = try makeBrokerLinksData()
        try write(brokerLinks, to: source.brokerLinksURL)

        let target = try makeSide("target", withStore: true)
        try target.store?.insertPortfolio(trades: ["OLD"], snapshots: 1, priceSnapshots: 1)
        target.defaults.set(true, forKey: "preV3PortfolioSnapshotsDeleted")

        XCTAssertGreaterThan(source.service.estimatedDatabaseBytes() ?? 0, 0)
        let file = root.appendingPathComponent("everything.stockbarexport")
        let manifest = try await source.service.export(.everything, password: password, to: file)
        XCTAssertEqual(manifest.exportType, .everything)

        let prepared = try await target.service.prepareImport(from: file, password: password)
        let database = try XCTUnwrap(prepared.preview.database)
        XCTAssertEqual(database.tradeCount, 3)
        XCTAssertEqual(database.portfolioSnapshotCount, 2)
        XCTAssertEqual(database.priceSnapshotCount, 4)
        XCTAssertTrue(database.includesBrokerLinks)

        let backups = Counter()
        try await target.service.apply(prepared) { backups.increment(); return true }

        XCTAssertEqual(backups.value, 1, "The existing portfolio backup runs before the store is replaced")
        XCTAssertEqual(try target.store?.tradeNames(), ["AAPL", "MSFT", "VOD.L"])
        XCTAssertEqual(try target.store?.count("PortfolioSnapshotEntity"), 2)
        XCTAssertEqual(try target.store?.count("PriceSnapshotEntity"), 4)
        XCTAssertTrue(target.store?.writesSuspended == true, "The replaced store stays read-only until relaunch")
        XCTAssertEqual(try Data(contentsOf: target.brokerLinksURL), brokerLinks)
        XCTAssertTrue(target.defaults.bool(forKey: DataModel.coreDataPortfolioEstablishedKey))
        XCTAssertEqual(target.defaults.integer(forKey: "coreDataMigrationVersion"), 3)
        XCTAssertEqual(target.defaults.integer(forKey: "ohlc.pence-rescale.version"), 1)
        XCTAssertEqual(target.defaults.stringArray(forKey: "stockDisplayOrder"), ["AAPL", "VOD.L", "MSFT"])
        XCTAssertNil(target.defaults.object(forKey: "preV3PortfolioSnapshotsDeleted"))
        XCTAssertEqual(target.defaults.string(forKey: "appearanceMode"), "light")

        let safetyCopies = try FileManager.default.contentsOfDirectory(atPath: target.recoveryRoot.path)
        XCTAssertEqual(safetyCopies.filter { $0.hasPrefix("pre-import-") }.count, 1)
        let stagingLeftovers = (try? FileManager.default.contentsOfDirectory(atPath: target.stagingRoot.path)) ?? []
        XCTAssertTrue(stagingLeftovers.isEmpty, "Decrypted database copies are removed")
    }

    // MARK: - Rejected files

    func testWrongPasswordFailsWithNothingApplied() async throws {
        let (file, target) = try await exportSettingsFile()
        await assertImportFails(file, target: target, password: "not the password", expected: .wrongPasswordOrDamaged)
    }

    func testTamperedCiphertextFailsWithNothingApplied() async throws {
        let (file, target) = try await exportSettingsFile()
        var data = try Data(contentsOf: file)
        data[data.count - 40] ^= 0x01
        try data.write(to: file)
        await assertImportFails(file, target: target, expected: .wrongPasswordOrDamaged)
    }

    func testTamperedHeaderFailsWithNothingApplied() async throws {
        let (file, target) = try await exportSettingsFile()
        var data = try Data(contentsOf: file)
        // First salt byte: magic (14) + version (2) + kdf (1) + iterations (4) + salt length (1).
        data[22] ^= 0x01
        try data.write(to: file)
        await assertImportFails(file, target: target, expected: .wrongPasswordOrDamaged)
    }

    func testTruncatedFileFailsWithNothingApplied() async throws {
        let (file, target) = try await exportSettingsFile()
        let data = try Data(contentsOf: file)
        try data.prefix(data.count / 2).write(to: file)
        await assertImportFails(file, target: target, expected: .wrongPasswordOrDamaged)
        try data.prefix(30).write(to: file)
        await assertImportFails(file, target: target, expected: .damagedFile)
    }

    func testNewerFormatVersionFailsWithNothingApplied() async throws {
        let (file, target) = try await exportSettingsFile()
        var data = try Data(contentsOf: file)
        data[14] = 0x00
        data[15] = 0x02
        try data.write(to: file)
        await assertImportFails(file, target: target, expected: .newerFormatVersion(2))
        do {
            try await target.service.checkImportFile(at: file)
            XCTFail("A newer format is rejected before a password is asked for")
        } catch {
            XCTAssertEqual(error as? SettingsTransferError, .newerFormatVersion(2))
        }
    }

    func testWrongMagicStringFailsWithNothingApplied() async throws {
        let (file, target) = try await exportSettingsFile()
        var data = try Data(contentsOf: file)
        data[0] = UInt8(ascii: "X")
        try data.write(to: file)
        await assertImportFails(file, target: target, expected: .notAnExportFile)
    }

    func testFileLargerThanTheImportLimitIsRefusedBeforeItIsRead() async throws {
        let (file, _) = try await exportSettingsFile()
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber).int64Value
        let exact = try makeSide("exact", maximumImportBytes: size)
        _ = try await exact.service.prepareImport(from: file, password: password)

        let small = try makeSide("small", maximumImportBytes: size - 1)
        let expected = SettingsTransferError.unsupportedContents(
            "the file is larger than \(ByteCountFormatter.string(fromByteCount: size - 1, countStyle: .file)), the most Stockbar can import."
        )
        await assertImportFails(file, target: small, expected: expected)
        do {
            try await small.service.checkImportFile(at: file)
            XCTFail("An oversized file is refused before a password is asked for")
        } catch {
            XCTAssertEqual(error as? SettingsTransferError, expected)
        }
    }

    func testDatabaseFromAnIncompatibleModelIsRejectedWithNothingApplied() async throws {
        let foreignStore = root.appendingPathComponent("Foreign/StockbarDataModel.sqlite")
        try FileManager.default.createDirectory(at: foreignStore.deletingLastPathComponent(), withIntermediateDirectories: true)
        let foreignModel = NSManagedObjectModel()
        let entity = NSEntityDescription()
        entity.name = "SomethingElse"
        let attribute = NSAttributeDescription()
        attribute.name = "value"
        attribute.attributeType = .stringAttributeType
        entity.properties = [attribute]
        foreignModel.entities = [entity]
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: foreignModel)
        let store = try coordinator.addPersistentStore(type: .sqlite, at: foreignStore)
        try coordinator.remove(store)

        let payload = SettingsTransferPayload(
            manifest: SettingsTransferManifest(
                exportType: .everything, createdAt: Date(), appVersion: "0", appBuild: "0",
                macOSVersion: "test", settingsCount: 1, credentialCount: 0, databaseBytes: nil
            ),
            settings: ["appearanceMode": .string("dark")],
            dataSourcePriority: nil,
            credentials: SettingsTransferCredentials(),
            database: SettingsTransferDatabase(
                storeFiles: try CoreDataStoreTransfer.readStoreFiles(at: foreignStore),
                brokerLinks: nil,
                state: [:]
            )
        )
        let file = root.appendingPathComponent("foreign.stockbarexport")
        try SettingsTransferContainer.seal(try payload.encoded(), password: password).write(to: file)

        let target = try makeSide("target", withStore: true)
        try target.store?.insertPortfolio(trades: ["KEEP"], snapshots: 0, priceSnapshots: 0)
        target.defaults.set("light", forKey: "appearanceMode")
        await assertImportFails(file, target: target, expected: .incompatibleDatabase)
        XCTAssertEqual(target.defaults.string(forKey: "appearanceMode"), "light")
        XCTAssertEqual(try target.store?.tradeNames(), ["KEEP"])
    }

    // MARK: - Allowlist

    func testExcludedKeysAreNeverExportedOrOverwritten() async throws {
        let excluded: [String: Any] = [
            "pythonInterpreterPath": "/opt/source/python3",
            "pythonDependencyCheck.interpreterPath": "/opt/source/python3",
            "mainWindow.selectedSection": "holdings",
            "settings.selectedTab": "advanced",
            "cacheCoordinator.state.v1": Data("cache".utf8),
            "trading212.syncIntervalDefaultMigration.v1": true,
            "menuChartTimeRange.AAPL": "week",
            "lastBackupDate": Date(timeIntervalSince1970: 1_000)
        ]
        let source = try makeSide("source")
        excluded.forEach { source.defaults.set($0.value, forKey: $0.key) }
        source.defaults.set("dark", forKey: "appearanceMode")

        let file = root.appendingPathComponent("excluded.stockbarexport")
        _ = try await source.service.export(.settingsAndKeys, password: password, to: file)
        let payload = try SettingsTransferPayload.decode(
            try SettingsTransferContainer.open(try Data(contentsOf: file), password: password)
        )
        XCTAssertEqual(Set(payload.settings.keys), ["appearanceMode"])
        XCTAssertTrue(Set(SettingsTransferKeys.settingsKeys.keys).isDisjoint(with: excluded.keys))
        XCTAssertTrue(Set(SettingsTransferKeys.databaseStateKeys.keys).isDisjoint(with: excluded.keys))

        let target = try makeSide("target")
        target.defaults.set("/opt/target/python3", forKey: "pythonInterpreterPath")
        target.defaults.set("overview", forKey: "mainWindow.selectedSection")
        target.defaults.set(false, forKey: "trading212.syncIntervalDefaultMigration.v1")
        let prepared = try await target.service.prepareImport(from: file, password: password)
        try await target.service.apply(prepared) { true }

        XCTAssertEqual(target.defaults.string(forKey: "pythonInterpreterPath"), "/opt/target/python3")
        XCTAssertEqual(target.defaults.string(forKey: "mainWindow.selectedSection"), "overview")
        XCTAssertEqual(target.defaults.object(forKey: "trading212.syncIntervalDefaultMigration.v1") as? Bool, false)
        XCTAssertNil(target.defaults.object(forKey: "menuChartTimeRange.AAPL"))
        XCTAssertEqual(target.defaults.string(forKey: "appearanceMode"), "dark")
    }

    // MARK: - Rollback

    func testFailurePartwayThroughSettingsImportRestoresPreviousState() async throws {
        let source = try makeSide("source")
        source.defaults.set("dark", forKey: "appearanceMode")
        try source.configuration.applyImportedValues(fmpAPIKey: "new-fmp", twelveDataAPIKey: nil, dataSourcePriority: nil)
        try source.trading212.save(Trading212AuthConfiguration(apiKey: "new-key", apiSecret: "new-secret"), environment: .live)
        try source.trading212.save(Trading212AuthConfiguration(apiKey: "new-demo", apiSecret: "new-demo-secret"), environment: .demo)
        try storeFolync(token: "new-folync", address: Self.newFolyncAddress, on: source)
        let file = root.appendingPathComponent("partial.stockbarexport")
        _ = try await source.service.export(.settingsAndKeys, password: password, to: file)

        let target = try makeSide("target")
        target.defaults.set("light", forKey: "appearanceMode")
        let previous = Trading212AuthConfiguration(apiKey: "old-key", apiSecret: "old-secret")
        try target.trading212.save(previous, environment: .live)
        try storeFolync(token: "old-folync", address: Self.oldFolyncAddress, on: target)
        try target.configuration.setAPIKey("old-fmp", for: .fmp)
        // An unreadable API key file makes the import fail after defaults and
        // Keychain items were already written.
        let configURL = target.configDirectory.appendingPathComponent(".stockbar_config.json")
        let unreadable = Data("not json".utf8)
        try write(unreadable, to: configURL)

        let prepared = try await target.service.prepareImport(from: file, password: password)
        do {
            try await target.service.apply(prepared) { true }
            XCTFail("The import should fail")
        } catch {
            XCTAssertEqual(error as? SettingsTransferError, .applyFailed)
        }

        XCTAssertEqual(target.defaults.string(forKey: "appearanceMode"), "light")
        XCTAssertEqual(try target.trading212.load(environment: .live), previous)
        XCTAssertFalse(target.trading212.hasCredentials(environment: .demo))
        XCTAssertEqual(try target.folync.load(for: Self.oldFolyncAddress), "old-folync", "The token goes back to its own server")
        XCTAssertEqual(try Data(contentsOf: configURL), unreadable)
        XCTAssertEqual(try target.marketData.load(.fmp), "old-fmp", "The imported key was already in the Keychain and is taken out again")
        XCTAssertNil(try target.marketData.load(.twelveData))
    }

    // MARK: - Market-data keys

    func testKeysLeftInTheConfigurationFileMoveToTheKeychain() throws {
        let side = try makeSide("legacy")
        let configURL = side.configDirectory.appendingPathComponent(".stockbar_config.json")
        let legacy: [String: Any] = [
            "FMP_API_KEY": " file-fmp-key ",
            "TWELVE_DATA_API_KEY": "your_twelve_data_api_key_here",
            "DATA_SOURCE_PRIORITY": ["twelvedata", "yfinance"]
        ]
        try write(try JSONSerialization.data(withJSONObject: legacy), to: configURL)
        try side.marketData.save("stale-keychain-key", for: .fmp)

        XCTAssertEqual(side.configuration.getFMPAPIKey(), "file-fmp-key", "The file's key wins: only an earlier version can have written it")
        XCTAssertNil(side.configuration.getTwelveDataAPIKey(), "The sample value is not a key")
        XCTAssertEqual(try side.marketData.load(.fmp), "file-fmp-key")
        XCTAssertNil(try side.marketData.load(.twelveData))

        let remaining = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any])
        XCTAssertNil(remaining["FMP_API_KEY"])
        XCTAssertNil(remaining["TWELVE_DATA_API_KEY"])
        XCTAssertEqual(remaining["DATA_SOURCE_PRIORITY"] as? [String], ["twelvedata", "yfinance"])
        XCTAssertEqual(side.configuration.scriptEnvironmentKeys(), ["FMP_API_KEY": "file-fmp-key"])
    }

    func testSavedKeysGoToTheKeychainAndTheScriptEnvironmentNotTheFile() throws {
        let side = try makeSide("keys")
        let configURL = side.configDirectory.appendingPathComponent(".stockbar_config.json")
        try side.configuration.applyImportedValues(
            fmpAPIKey: "fmp-key", twelveDataAPIKey: "td-key", dataSourcePriority: ["fmp", "yfinance"]
        )

        let file = try String(contentsOf: configURL, encoding: .utf8)
        XCTAssertFalse(file.contains("fmp-key"))
        XCTAssertFalse(file.contains("td-key"))
        XCTAssertEqual(try side.marketData.load(.twelveData), "td-key")
        XCTAssertEqual(
            side.configuration.scriptEnvironmentKeys(),
            ["FMP_API_KEY": "fmp-key", "TWELVE_DATA_API_KEY": "td-key"]
        )

        try side.configuration.removeAPIKey(.fmp)
        XCTAssertNil(side.configuration.getFMPAPIKey())
        XCTAssertEqual(side.configuration.scriptEnvironmentKeys(), ["TWELVE_DATA_API_KEY": "td-key"])
    }

    func testFailurePartwayThroughEverythingImportRestoresStoreAndSettings() async throws {
        let source = try makeSide("source", withStore: true)
        try source.store?.insertPortfolio(trades: ["NEW1", "NEW2"], snapshots: 1, priceSnapshots: 1)
        source.defaults.set("dark", forKey: "appearanceMode")
        source.defaults.set(["NEW1", "NEW2"], forKey: "stockDisplayOrder")
        try write(try makeBrokerLinksData(), to: source.brokerLinksURL)
        try storeFolync(token: "new-folync", address: Self.newFolyncAddress, on: source)
        let file = root.appendingPathComponent("partial-everything.stockbarexport")
        _ = try await source.service.export(.everything, password: password, to: file)

        // Broker links cannot be written: their folder path is a file. That
        // step runs after the store has already been replaced.
        let blocker = root.appendingPathComponent("blocked")
        try Data().write(to: blocker)
        let target = try makeSide("target", withStore: true, brokerLinksURL: blocker.appendingPathComponent("broker_links.json"))
        try target.store?.insertPortfolio(trades: ["OLD"], snapshots: 3, priceSnapshots: 0)
        target.defaults.set("light", forKey: "appearanceMode")
        target.defaults.set(["OLD"], forKey: "stockDisplayOrder")
        try storeFolync(token: "old-folync", address: Self.oldFolyncAddress, on: target)

        let prepared = try await target.service.prepareImport(from: file, password: password)
        do {
            try await target.service.apply(prepared) { true }
            XCTFail("The import should fail")
        } catch {
            XCTAssertEqual(error as? SettingsTransferError, .applyFailed)
        }

        XCTAssertEqual(try target.store?.tradeNames(), ["OLD"])
        XCTAssertEqual(try target.store?.count("PortfolioSnapshotEntity"), 3)
        XCTAssertTrue(target.store?.writesSuspended == false, "Writes resume after a rollback")
        XCTAssertEqual(target.defaults.string(forKey: "appearanceMode"), "light")
        XCTAssertEqual(target.defaults.stringArray(forKey: "stockDisplayOrder"), ["OLD"])
        XCTAssertEqual(try target.folync.load(), "old-folync")
    }

    func testFailedPortfolioBackupStopsTheImportBeforeAnythingChanges() async throws {
        let source = try makeSide("source", withStore: true)
        try source.store?.insertPortfolio(trades: ["NEW"], snapshots: 0, priceSnapshots: 0)
        source.defaults.set("dark", forKey: "appearanceMode")
        let file = root.appendingPathComponent("backup-fails.stockbarexport")
        _ = try await source.service.export(.everything, password: password, to: file)

        let target = try makeSide("target", withStore: true)
        try target.store?.insertPortfolio(trades: ["OLD"], snapshots: 0, priceSnapshots: 0)
        target.defaults.set("light", forKey: "appearanceMode")
        let prepared = try await target.service.prepareImport(from: file, password: password)
        do {
            try await target.service.apply(prepared) { false }
            XCTFail("The import should stop")
        } catch {
            guard case .backupFailed = error as? SettingsTransferError else {
                return XCTFail("Unexpected error \(error)")
            }
        }
        XCTAssertEqual(try target.store?.tradeNames(), ["OLD"])
        XCTAssertEqual(target.defaults.string(forKey: "appearanceMode"), "light")
        XCTAssertTrue(target.store?.writesSuspended == false)
    }

    // MARK: - Store suspension and relaunch

    func testSuspendedStoreRejectsSavesWithAnErrorAndResumes() throws {
        let host = try TemporaryStoreHost(storeURL: root.appendingPathComponent("Suspend/StockbarDataModel.sqlite"))
        host.setTransferWritesSuspended(true)
        XCTAssertThrowsError(try host.insertPortfolio(trades: ["BLOCKED"], snapshots: 0, priceSnapshots: 0))
        host.setTransferWritesSuspended(false)
        try host.insertPortfolio(trades: ["ALLOWED"], snapshots: 0, priceSnapshots: 0)
        XCTAssertEqual(try host.tradeNames(), ["ALLOWED"])
        host.close()
    }

    func testRelaunchKeepsAcceptanceStorageAndNeverCarriesItIntoNormalRuns() throws {
        let bundle = URL(fileURLWithPath: "/Applications/Stockbar.app")
        let executable = bundle.appendingPathComponent("Contents/MacOS/Stockbar")
        let acceptanceRoot = FileManager.default.temporaryDirectory.appendingPathComponent("acceptance-root")
        let acceptance = StockbarAcceptanceRuntime(
            root: acceptanceRoot,
            runID: "acceptance-run-0001",
            folyncKeychainService: "com.stockbar.folync.acceptance.acceptance-run-0001",
            liveProviderRequestsAllowed: false,
            loopbackFolyncAllowed: true
        )
        let acceptancePlan = try StockbarRelauncher.launchPlan(
            runtime: acceptance, bundleURL: bundle, executableURL: executable,
            processIdentifier: 42, environment: ["PATH": "/usr/bin"]
        )
        XCTAssertEqual(acceptancePlan.arguments.last, executable.path)
        XCTAssertEqual(acceptancePlan.environment["STOCKBAR_ACCEPTANCE_ROOT"], acceptanceRoot.path)
        XCTAssertEqual(acceptancePlan.environment["STOCKBAR_ACCEPTANCE_RUN_ID"], "acceptance-run-0001")
        XCTAssertEqual(acceptancePlan.environment["STOCKBAR_DISABLE_LIVE_PROVIDERS"], "1")
        XCTAssertTrue(acceptancePlan.arguments.contains("42"))

        let production = StockbarAcceptanceRuntime(
            root: nil, runID: nil,
            folyncKeychainService: StockbarAcceptanceRuntime.productionFolyncKeychainService,
            liveProviderRequestsAllowed: true,
            loopbackFolyncAllowed: false
        )
        let productionPlan = try StockbarRelauncher.launchPlan(
            runtime: production, bundleURL: bundle, executableURL: executable,
            processIdentifier: 42, environment: ["STOCKBAR_ACCEPTANCE_ROOT": "/tmp/stale"]
        )
        XCTAssertEqual(Array(productionPlan.arguments.suffix(2)), ["/usr/bin/open", bundle.path])
        XCTAssertNil(productionPlan.environment["STOCKBAR_ACCEPTANCE_ROOT"])

        XCTAssertThrowsError(try StockbarRelauncher.launchPlan(
            runtime: StockbarRuntimeStorage.acceptance, bundleURL: bundle, executableURL: executable,
            processIdentifier: 42, environment: [:]
        ))
        XCTAssertNotEqual(
            StockbarRuntimeStorage.acceptance.trading212KeychainService,
            StockbarAcceptanceRuntime.productionTrading212KeychainService
        )
    }

    // MARK: - Values a file may not set

    func testImportBoundsNumbersAndNeverTurnsOnAnOptionThatDeletesData() async throws {
        let source = try makeSide("source")
        source.defaults.set(-5, forKey: "backupRetentionDays")
        source.defaults.set(1.0, forKey: "refreshInterval")
        source.defaults.set(1_000_000, forKey: "debugLogMaxLines")
        source.defaults.set(-3, forKey: MenuBarDisplaySettings.UserDefaultsKey.decimalPlaces)
        source.defaults.set(14, forKey: "backfillCooldownHours")
        source.defaults.set(true, forKey: "trading212.deleteMissingLinkedHoldings")
        let file = root.appendingPathComponent("out-of-range.stockbarexport")
        _ = try await source.service.export(.settingsAndKeys, password: password, to: file)

        let target = try makeSide("target")
        let prepared = try await target.service.prepareImport(from: file, password: password)
        XCTAssertTrue(prepared.preview.keepsDestructiveOptionsOff)
        try await target.service.apply(prepared) { true }

        XCTAssertEqual(target.defaults.integer(forKey: "backupRetentionDays"), 7)
        XCTAssertEqual(target.defaults.double(forKey: "refreshInterval"), 60, accuracy: 0.001)
        XCTAssertEqual(target.defaults.integer(forKey: "debugLogMaxLines"), 2000)
        XCTAssertEqual(target.defaults.integer(forKey: MenuBarDisplaySettings.UserDefaultsKey.decimalPlaces), 0)
        XCTAssertEqual(target.defaults.integer(forKey: "backfillCooldownHours"), 14, "Values in range are kept")
        XCTAssertEqual(target.defaults.object(forKey: "trading212.deleteMissingLinkedHoldings") as? Bool, false)

        // A Mac that already has the option on keeps it, and a file can turn it off.
        let already = try makeSide("already-on")
        already.defaults.set(true, forKey: "trading212.deleteMissingLinkedHoldings")
        let kept = try await already.service.prepareImport(from: file, password: password)
        XCTAssertFalse(kept.preview.keepsDestructiveOptionsOff)
        try await already.service.apply(kept) { true }
        XCTAssertTrue(already.defaults.bool(forKey: "trading212.deleteMissingLinkedHoldings"))
    }

    func testEarningsFiguresChoicesTravelAndOnlyKnownChoicesAreImported() async throws {
        XCTAssertEqual(SettingsTransferKeys.settingsKeys[EarningsFiguresSettings.key], .stringDictionary)
        let source = try makeSide("source")
        source.defaults.set(["ALPHA": "EUR", "BETA.L": "hide", "GAMMA": "GBX", "DELTA": "eur", "omega": "USD",
                             "EPSILON": "hidden", "BAD SYM": "EUR", "ZETA": "CHF"],
                            forKey: EarningsFiguresSettings.key)
        let file = root.appendingPathComponent("earnings-figures.stockbarexport")
        _ = try await source.service.export(.settingsAndKeys, password: password, to: file)

        let target = try makeSide("target")
        target.defaults.set(["OLD": "JPY"], forKey: EarningsFiguresSettings.key)
        let prepared = try await target.service.prepareImport(from: file, password: password)
        try await target.service.apply(prepared) { true }

        XCTAssertEqual(target.defaults.dictionary(forKey: EarningsFiguresSettings.key) as? [String: String],
                       ["ALPHA": "EUR", "BETA.L": "hide", "ZETA": "CHF"],
                       "pence, lower-case codes and symbols, unknown words and bad symbols are dropped, not guessed")
        let imported = (target.defaults.dictionary(forKey: EarningsFiguresSettings.key) as? [String: String]) ?? [:]
        let choices = EarningsFiguresSettings.validated(imported).compactMapValues(EarningsFiguresChoice.init(storedValue:))
        XCTAssertEqual(choices, ["ALPHA": .currency("EUR"), "BETA.L": .hidden, "ZETA": .currency("CHF")])
    }

    func testLeftoverStagedDatabaseCopiesAreRemovedAtLaunch() throws {
        let side = try makeSide("staging")
        let leftover = side.service.dependencies.stagingRoot
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        try write(Data("decrypted".utf8), to: leftover.appendingPathComponent("Stockbar.sqlite"))

        side.service.removeLeftoverStagedFiles()

        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
        XCTAssertNoThrow(try makeSide("no-staging-folder").service.removeLeftoverStagedFiles())
    }

    func testFolyncAddressRejectsCredentialsQueryAndFragment() {
        for address in [
            "https://user:secret@folync.example.test",
            "https://user@folync.example.test",
            "https://folync.example.test/?token=abc",
            "https://folync.example.test/#section"
        ] {
            XCTAssertThrowsError(try FolyncEndpointPolicy.validate(URL(string: address)!), address) { error in
                XCTAssertEqual(error as? FolyncPortfolioSourceError, .invalidEndpoint)
            }
        }
        XCTAssertNoThrow(try FolyncEndpointPolicy.validate(URL(string: "https://folync.example.test/base")!))
        XCTAssertNoThrow(try FolyncEndpointPolicy.validate(URL(string: "http://localhost:8080")!))
    }

    // MARK: - Folync token and its server

    func testImportThatChangesTheFolyncAddressWithoutATokenNeverReusesTheStoredToken() async throws {
        let source = try makeSide("source")
        setFolyncAddress(Self.newFolyncAddress, on: source)
        let file = root.appendingPathComponent("address-only.stockbarexport")
        _ = try await source.service.export(.settingsAndKeys, password: password, to: file)

        let target = try makeSide("target")
        try storeFolync(token: "old-folync", address: Self.oldFolyncAddress, on: target)
        let prepared = try await target.service.prepareImport(from: file, password: password)
        XCTAssertEqual(prepared.preview.credentialNames, [])
        try await target.service.apply(prepared) { true }

        XCTAssertEqual(FolyncSettingsStore(defaults: target.defaults).load().baseURL, Self.newFolyncAddress)
        XCTAssertThrowsError(try target.folync.load(for: Self.newFolyncAddress)) { error in
            XCTAssertEqual(error as? FolyncCredentialStoreError, .savedForAnotherServer)
        }
        XCTAssertEqual(try target.folync.load(for: Self.oldFolyncAddress), "old-folync")
    }

    func testTokenStoredByAnEarlierVersionIsTiedToTheAddressInUseBeforeAnImport() async throws {
        let source = try makeSide("source")
        setFolyncAddress(Self.newFolyncAddress, on: source)
        let file = root.appendingPathComponent("legacy-token.stockbarexport")
        _ = try await source.service.export(.settingsAndKeys, password: password, to: file)

        let target = try makeSide("target")
        setFolyncAddress(Self.oldFolyncAddress, on: target)
        try target.folync.save(token: "old-folync", server: nil)
        let prepared = try await target.service.prepareImport(from: file, password: password)
        try await target.service.apply(prepared) { true }

        XCTAssertEqual(try target.folync.savedServer(), "https://old.folync.example.test:443")
        XCTAssertThrowsError(try target.folync.load(for: Self.newFolyncAddress))
    }

    func testExportLeavesOutATokenSavedForAnotherServer() async throws {
        let source = try makeSide("source")
        setFolyncAddress(Self.newFolyncAddress, on: source)
        try source.folync.save(token: "old-folync", for: Self.oldFolyncAddress)
        let file = root.appendingPathComponent("mismatch.stockbarexport")
        _ = try await source.service.export(.settingsAndKeys, password: password, to: file)

        let target = try makeSide("target")
        let prepared = try await target.service.prepareImport(from: file, password: password)
        XCTAssertEqual(prepared.preview.credentialNames, [])
    }

    func testFolyncTokenServerIgnoresPathAndCaseButNotSchemeHostOrPort() throws {
        let server = FolyncCredentialStore.server(of:)
        XCTAssertEqual(server("https://Folync.Example.test/api/"), "https://folync.example.test:443")
        XCTAssertEqual(server("https://folync.example.test"), server(" https://folync.example.test:443/x?y=1 "))
        XCTAssertNotEqual(server("https://folync.example.test"), server("http://folync.example.test"))
        XCTAssertNotEqual(server("https://folync.example.test"), server("https://folync.example.test:8443"))
        XCTAssertNotEqual(server("https://folync.example.test"), server("https://folync.example.test.evil.test"))
        XCTAssertNil(server(""))
        XCTAssertNil(server("folync.example.test"))

        let side = try makeSide("store")
        try side.folync.save(token: "first", for: Self.oldFolyncAddress)
        try side.folync.save(token: "second", for: Self.newFolyncAddress)
        XCTAssertThrowsError(try side.folync.load(for: Self.oldFolyncAddress))
        XCTAssertEqual(try side.folync.load(for: Self.newFolyncAddress), "second")
        try side.folync.delete()
        XCTAssertFalse(side.folync.hasToken())
        XCTAssertNil(try side.folync.savedServer())
    }

    // MARK: - Helpers

    private static let oldFolyncAddress = "https://old.folync.example.test"
    private static let newFolyncAddress = "https://new.folync.example.test"

    private func setFolyncAddress(_ address: String, on side: TransferSide) {
        FolyncSettingsStore(defaults: side.defaults).save(FolyncStoredSettings(
            isEnabled: true, baseURL: address, scopeID: "all", pollingIntervalSeconds: 60
        ))
    }

    private func storeFolync(token: String, address: String, on side: TransferSide) throws {
        setFolyncAddress(address, on: side)
        try side.folync.save(token: token, for: address)
    }

    private func exportSettingsFile() async throws -> (URL, TransferSide) {
        let source = try makeSide("source")
        source.defaults.set("dark", forKey: "appearanceMode")
        try storeFolync(token: "new-folync", address: Self.newFolyncAddress, on: source)
        let file = root.appendingPathComponent("rejected-\(UUID().uuidString).stockbarexport")
        _ = try await source.service.export(.settingsAndKeys, password: password, to: file)

        let target = try makeSide("target")
        target.defaults.set("light", forKey: "appearanceMode")
        try storeFolync(token: "old-folync", address: Self.oldFolyncAddress, on: target)
        return (file, target)
    }

    private func assertImportFails(
        _ file: URL,
        target: TransferSide,
        password: String? = nil,
        expected: SettingsTransferError,
        file sourceFile: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let before = target.defaults.dictionaryRepresentation().filter { $0.key == "appearanceMode" }
        let folyncBefore = try? target.folync.load()
        do {
            _ = try await target.service.prepareImport(from: file, password: password ?? self.password)
            XCTFail("Import should fail with \(expected)", file: sourceFile, line: line)
        } catch {
            XCTAssertEqual(error as? SettingsTransferError, expected, file: sourceFile, line: line)
        }
        let after = target.defaults.dictionaryRepresentation().filter { $0.key == "appearanceMode" }
        XCTAssertEqual(after as NSDictionary, before as NSDictionary, file: sourceFile, line: line)
        XCTAssertEqual(try? target.folync.load(), folyncBefore, file: sourceFile, line: line)
        let staging = (try? FileManager.default.contentsOfDirectory(atPath: target.stagingRoot.path)) ?? []
        XCTAssertTrue(staging.isEmpty, file: sourceFile, line: line)
    }

    private func makeSide(
        _ name: String,
        withStore: Bool = false,
        brokerLinksURL: URL? = nil,
        maximumImportBytes: Int64? = nil
    ) throws -> TransferSide {
        let side = try TransferSide(
            root: root.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true),
            withStore: withStore,
            brokerLinksURL: brokerLinksURL,
            maximumImportBytes: maximumImportBytes
        )
        sides.append(side)
        return side
    }

    private func makeBrokerLinksData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(BrokerLinkStoreSnapshot.empty(now: Date(timeIntervalSince1970: 1_700_000_000)))
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
}

/// One Mac's worth of isolated storage: defaults suite, config file,
/// test-only Keychain services, broker links, staging, recovery and an
/// optional SQLite store.
private final class TransferSide {
    let defaultsSuite: String
    let defaults: UserDefaults
    let configDirectory: URL
    let configuration: ConfigurationManager
    let marketData: MarketDataKeyStore
    let trading212: Trading212CredentialStore
    let folync: FolyncCredentialStore
    let brokerLinksURL: URL
    let stagingRoot: URL
    let recoveryRoot: URL
    let store: TemporaryStoreHost?
    let service: SettingsTransferService

    init(root: URL, withStore: Bool, brokerLinksURL: URL?, maximumImportBytes: Int64?) throws {
        let id = UUID().uuidString
        let suite = TestDefaultsSuite.makeName("StockbarSettingsTransferTests-")
        let configDirectory = root.appendingPathComponent("com.stockbar", isDirectory: true)
        let marketData = MarketDataKeyStore(service: "com.stockbar.tests.settings-transfer.marketdata.\(id)")
        let configuration = ConfigurationManager(directory: configDirectory, keyStore: marketData)
        let trading212 = Trading212CredentialStore(service: "com.stockbar.tests.settings-transfer.trading212.\(id)")
        let folync = FolyncCredentialStore(service: "com.stockbar.tests.settings-transfer.folync.\(id)")
        let links = brokerLinksURL ?? root.appendingPathComponent("Stockbar/BrokerLinks/broker_links.json")
        let stagingRoot = root.appendingPathComponent("Stockbar/TransferStaging", isDirectory: true)
        let recoveryRoot = root.appendingPathComponent("com.stockbar/StoreRecovery", isDirectory: true)
        let store = withStore
            ? try TemporaryStoreHost(storeURL: root.appendingPathComponent("Stockbar/StockbarDataModel.sqlite"))
            : nil

        defaultsSuite = suite
        // In memory, not the suite itself: a suite named by a path goes
        // through cfprefsd, which on a busy CI runner has handed back a value
        // the test had already replaced (twice: a removed key that still
        // read as set, then a setting that read as the imported value after
        // the rollback had put the old one back). The suite name only backs
        // anything this class does not override, so nothing reaches the
        // standard domain.
        let defaults = try XCTUnwrap(InMemoryTestDefaults(suiteName: suite))
        self.defaults = defaults
        // The service and the test share one defaults object.
        let sharedDefaults = SharedTestDefaults(defaults)
        self.configDirectory = configDirectory
        self.configuration = configuration
        self.marketData = marketData
        self.trading212 = trading212
        self.folync = folync
        self.brokerLinksURL = links
        self.stagingRoot = stagingRoot
        self.recoveryRoot = recoveryRoot
        self.store = store
        var dependencies = SettingsTransferDependencies(
            // Never the standard domain: a test that reached it would rewrite
            // the real settings of whoever runs the tests.
            defaults: { sharedDefaults.value },
            configuration: configuration,
            trading212Credentials: trading212,
            folyncCredentials: folync,
            brokerLinksURL: links,
            stagingRoot: stagingRoot,
            recoveryRoot: recoveryRoot,
            storeHost: store,
            appInfo: SettingsTransferAppInfo(version: "9.9.9", build: "99", macOSVersion: "test")
        )
        if let maximumImportBytes { dependencies.maximumImportBytes = maximumImportBytes }
        service = SettingsTransferService(dependencies: dependencies)
    }

    func removeArtifacts() {
        store?.close()
        TestDefaultsSuite.remove(defaultsSuite)
        for environment in Trading212Environment.allCases {
            try? trading212.delete(environment: environment)
        }
        try? folync.delete()
        try? marketData.deleteAll()
    }
}

/// Lets a `@Sendable` closure hand out one `UserDefaults` object, which is
/// safe to use from any thread but is not marked `Sendable`.
private struct SharedTestDefaults: @unchecked Sendable {
    let value: UserDefaults
    init(_ value: UserDefaults) { self.value = value }
}

/// A SQLite store opened the way `CoreDataStack` opens the real one, using
/// the app's already-loaded model so entity classes are not registered twice.
final class TemporaryStoreHost: SettingsTransferStoreHost, @unchecked Sendable {
    let container: NSPersistentContainer
    private let lock = NSLock()
    private var suspended = false

    init(storeURL: URL) throws {
        try FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        container = NSPersistentContainer(
            name: "StockbarDataModel",
            managedObjectModel: CoreDataStack.shared.persistentContainer.managedObjectModel
        )
        let description = NSPersistentStoreDescription(url: storeURL)
        description.type = NSSQLiteStoreType
        description.shouldAddStoreAsynchronously = false
        description.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
        CoreDataStack.applySQLiteOptions(to: description)
        container.persistentStoreDescriptions = [description]
        var loadError: Error?
        container.loadPersistentStores { _, error in loadError = error }
        if let loadError { throw loadError }
    }

    var transferStoreURL: URL? {
        container.persistentStoreCoordinator.persistentStores.first?.url
    }

    /// Closes the store before its folder is deleted.
    func close() {
        let coordinator = container.persistentStoreCoordinator
        coordinator.performAndWait {
            coordinator.persistentStores.forEach { try? coordinator.remove($0) }
        }
    }

    var transferModel: NSManagedObjectModel {
        container.managedObjectModel
    }

    var writesSuspended: Bool {
        lock.withLock { suspended }
    }

    func setTransferWritesSuspended(_ suspended: Bool) {
        let coordinator = container.persistentStoreCoordinator
        coordinator.performAndWait {
            coordinator.persistentStores.forEach { $0.isReadOnly = suspended }
        }
        lock.withLock { self.suspended = suspended }
    }

    func insertPortfolio(trades: [String], snapshots: Int, priceSnapshots: Int) throws {
        let context = container.newBackgroundContext()
        try context.performAndWait {
            for name in trades {
                let trade = NSEntityDescription.insertNewObject(forEntityName: "TradeEntity", into: context)
                trade.setValue(name, forKey: "name")
                trade.setValue("10", forKey: "unitSize")
                trade.setValue("100", forKey: "positionAvgCost")
                trade.setValue("USD", forKey: "currency")
                trade.setValue(Date(), forKey: "lastModified")
            }
            for index in 0..<snapshots {
                let snapshot = NSEntityDescription.insertNewObject(forEntityName: "PortfolioSnapshotEntity", into: context)
                snapshot.setValue(UUID(), forKey: "id")
                snapshot.setValue(Date(timeIntervalSince1970: Double(1_700_000_000 + index * 86_400)), forKey: "timestamp")
                snapshot.setValue(1_000.0 + Double(index), forKey: "totalValue")
                let position = NSEntityDescription.insertNewObject(forEntityName: "PositionSnapshotEntity", into: context)
                position.setValue(trades.first ?? "AAPL", forKey: "symbol")
                position.setValue(snapshot, forKey: "portfolioSnapshot")
            }
            for index in 0..<priceSnapshots {
                let price = NSEntityDescription.insertNewObject(forEntityName: "PriceSnapshotEntity", into: context)
                price.setValue(UUID(), forKey: "id")
                price.setValue(trades.first ?? "AAPL", forKey: "symbol")
                price.setValue(100.0 + Double(index), forKey: "price")
                price.setValue(Date(timeIntervalSince1970: Double(1_700_000_000 + index * 60)), forKey: "timestamp")
            }
            try context.save()
        }
    }

    func tradeNames() throws -> [String] {
        let context = container.newBackgroundContext()
        return try context.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "TradeEntity")
            return try context.fetch(request).compactMap { $0.value(forKey: "name") as? String }.sorted()
        }
    }

    func count(_ entityName: String) throws -> Int {
        let context = container.newBackgroundContext()
        return try context.performAndWait {
            try context.count(for: NSFetchRequest<NSFetchRequestResult>(entityName: entityName))
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    func increment() {
        lock.withLock { count += 1 }
    }
}

/// Settings → Advanced → Memory → Roll Digits When Figures Change.
@MainActor
final class RollingDigitsSettingTests: XCTestCase {
    func testAFigureRollsUnlessTheSwitchIsTurnedOff() throws {
        // A store of the test's own, in memory: the switch is turned off and
        // back on, and each change is read straight back.
        let suiteName = TestDefaultsSuite.makeName("RollingDigits-")
        let defaults = try XCTUnwrap(InMemoryTestDefaults(suiteName: suiteName))
        defer { TestDefaultsSuite.remove(suiteName) }
        let key = StockbarRollingDigits.key
        let rolling = ContentTransition.numericText()

        XCTAssertEqual(figureTransition(in: defaults), rolling, "Never set, a figure must roll as it always has")

        defaults.set(false, forKey: key)
        let turnedOff = figureTransition(in: defaults)
        XCTAssertNotNil(turnedOff, "SwiftUI never drew the figure")
        XCTAssertNotEqual(turnedOff, rolling, "Turned off, a figure must not be given the rolling transition")

        defaults.set(true, forKey: key)
        XCTAssertEqual(figureTransition(in: defaults), rolling)
    }

    func testTheSwitchIsOnTheSettingsExportList() {
        XCTAssertEqual(SettingsTransferKeys.settingsKeys[StockbarRollingDigits.key], .bool)
    }

    /// The content transition a figure is drawn with, under a root that
    /// reads the setting from `store` the way the app's window and popovers
    /// read it from the app's. Nil if SwiftUI never drew the figure.
    private func figureTransition(in store: UserDefaults) -> ContentTransition? {
        let seen = RollingDigitsSeen()
        let host = NSHostingView(
            rootView: RollingDigitsProbe(seen: seen)
                .stockbarRollingDigits()
                .stockbarRollingDigitsSetting(store: store)
        )
        host.frame = NSRect(x: 0, y: 0, width: 20, height: 20)
        _ = host.fittingSize
        host.layoutSubtreeIfNeeded()
        return seen.value
    }
}

@MainActor
private final class RollingDigitsSeen {
    var value: ContentTransition?
}

/// Stands where a figure's text would and records the transition it is given.
private struct RollingDigitsProbe: View {
    @Environment(\.contentTransition) private var transition
    let seen: RollingDigitsSeen

    var body: some View {
        let _ = (seen.value = transition)
        Color.clear
    }
}

/// Settings → Appearance → Glass effects: off draws the main window as under
/// Reduce Transparency, and the menu-bar popovers never read it.
@MainActor
final class GlassEffectsSettingTests: XCTestCase {
    func testTheHelperTurnsGlassOffIntoReduceTransparencyAndLeavesContrastAlone() {
        typealias Accessibility = StockbarSurfaceAccessibility
        for contrast in [ColorSchemeContrast.standard, .increased] {
            for reduceTransparency in [false, true] {
                let system = Accessibility(increasedContrast: contrast == .increased,
                                           reduceTransparency: reduceTransparency)
                let off = Accessibility.resolved(override: nil, contrast: contrast,
                                                 reduceTransparency: reduceTransparency, glassEffects: false)
                XCTAssertTrue(off.reduceTransparency, "\(contrast) \(reduceTransparency)")
                XCTAssertEqual(off.increasedContrast, contrast == .increased,
                               "Glass off must never replace the system's Increase Contrast")
                XCTAssertEqual(Accessibility.resolved(override: nil, contrast: contrast,
                                                      reduceTransparency: reduceTransparency, glassEffects: true),
                               system, "Glass on reads the system as before")

                for override in [Accessibility(), .init(increasedContrast: true), .init(reduceTransparency: true)] {
                    XCTAssertEqual(Accessibility.resolved(override: override, contrast: contrast,
                                                          reduceTransparency: reduceTransparency, glassEffects: true),
                                   override, "Glass on: the override wins, unchanged")
                    let overriddenOff = Accessibility.resolved(override: override, contrast: contrast,
                                                               reduceTransparency: reduceTransparency, glassEffects: false)
                    XCTAssertEqual(overriddenOff, .init(increasedContrast: override.increasedContrast, reduceTransparency: true))
                }
            }
        }
    }

    func testGlassOffDrawsTheCardsThePanelAndTheWindowSolid() throws {
        let suiteName = TestDefaultsSuite.makeName("GlassEffects-")
        let defaults = try XCTUnwrap(InMemoryTestDefaults(suiteName: suiteName))
        defer { TestDefaultsSuite.remove(suiteName) }
        defaults.set(false, forKey: StockbarGlassEffects.key)

        for scheme in [ColorScheme.light, .dark] {
            let card = try XCTUnwrap(drawnCard(store: defaults, scheme: scheme, accessibility: .init()))
            XCTAssertEqual(card, StockbarSurfaceStyle.resolve(.card, scheme: scheme,
                                                              accessibility: .init(reduceTransparency: true)))
            XCTAssertEqual(card.drawnOpacity, 1, accuracy: 0.001)
            XCTAssertNil(card.highlight)
            XCTAssertEqual(card.shadow, .clear)
        }
        XCTAssertEqual(drawnPanel(store: defaults, accessibility: .init(), glassAvailable: true)?.kind, .solid)
        XCTAssertEqual(drawnPanel(store: defaults, accessibility: .init(), glassAvailable: false)?.kind, .solid)
        XCTAssertEqual(visualEffectViewCount(windowBackgroundIn: defaults), 0,
                       "the window paints its solid background and never builds the behind-window blur")

        // Increase Contrast still applies with Glass off.
        let strong = StockbarSurfaceAccessibility(increasedContrast: true)
        XCTAssertEqual(drawnCard(store: defaults, scheme: .light, accessibility: strong),
                       StockbarSurfaceStyle.resolve(.card, scheme: .light,
                                                    accessibility: .init(increasedContrast: true, reduceTransparency: true)))
        let strongPanel = try XCTUnwrap(drawnPanel(store: defaults, accessibility: strong, glassAvailable: true))
        XCTAssertEqual(strongPanel.kind, .solid)
        XCTAssertTrue(strongPanel.strongText)

        // As in the app, with no override: solid whatever this Mac's own settings are.
        let systemCard = try XCTUnwrap(drawnCard(store: defaults, scheme: .light, accessibility: nil))
        XCTAssertEqual(systemCard.drawnOpacity, 1, accuracy: 0.001)
        XCTAssertNil(systemCard.highlight)
        XCTAssertEqual(drawnPanel(store: defaults, accessibility: nil, glassAvailable: true)?.kind, .solid)
    }

    /// The solid window is light grey in light mode, so the white solid cards
    /// stand out from it; dark mode and Increase Contrast keep the system's
    /// window colour.
    func testTheSolidWindowIsLightGreyInLightModeOnly() throws {
        let plain = StockbarSurfaceAccessibility(reduceTransparency: true)
        let strong = StockbarSurfaceAccessibility(increasedContrast: true, reduceTransparency: true)
        let system = Color(nsColor: .windowBackgroundColor)
        let grey = StockbarWindowBackground.solidLightFill

        XCTAssertEqual(StockbarWindowBackground.solidFill(scheme: .light, accessibility: plain), grey)
        XCTAssertEqual(StockbarWindowBackground.solidFill(scheme: .dark, accessibility: plain), system)
        XCTAssertEqual(StockbarWindowBackground.solidFill(scheme: .light, accessibility: strong), system)
        XCTAssertEqual(StockbarWindowBackground.solidFill(scheme: .dark, accessibility: strong), system)

        // Opaque, and darker than white but still a light grey.
        let drawn = try XCTUnwrap(NSColor(grey).usingColorSpace(.sRGB))
        XCTAssertEqual(drawn.alphaComponent, 1, accuracy: 0.001)
        XCTAssertEqual(drawn.redComponent, drawn.greenComponent, accuracy: 0.001)
        XCTAssertEqual(drawn.redComponent, drawn.blueComponent, accuracy: 0.001)
        XCTAssertGreaterThan(drawn.redComponent, 0.9)
        XCTAssertLessThan(drawn.redComponent, 0.96)
    }

    func testGlassOnOrNeverSetLeavesTheWindowAsItIs() throws {
        let suiteName = TestDefaultsSuite.makeName("GlassEffects-")
        let defaults = try XCTUnwrap(InMemoryTestDefaults(suiteName: suiteName))
        defer { TestDefaultsSuite.remove(suiteName) }

        for value in [nil, true] as [Bool?] {
            if let value { defaults.set(value, forKey: StockbarGlassEffects.key) }
            let label = value.map { "set to \($0)" } ?? "never set"
            for scheme in [ColorScheme.light, .dark] {
                XCTAssertEqual(drawnCard(store: defaults, scheme: scheme, accessibility: .init()),
                               StockbarSurfaceStyle.resolve(.card, scheme: scheme), "\(label) \(scheme)")
            }
            XCTAssertEqual(drawnPanel(store: defaults, accessibility: .init(), glassAvailable: true)?.kind, .glass, label)
            XCTAssertEqual(drawnPanel(store: defaults, accessibility: .init(), glassAvailable: false)?.kind, .material, label)
            XCTAssertEqual(drawnPanel(store: defaults, accessibility: .init(reduceTransparency: true),
                                      glassAvailable: true)?.kind, .solid, "\(label): Reduce Transparency still applies")
            XCTAssertEqual(visualEffectViewCount(windowBackgroundIn: defaults), 1, "\(label): the desktop shows through")
        }
    }

    func testWithoutTheRootModifierTheSettingChangesNothing() throws {
        // A popover's case: its root does not read the setting, so turning it off leaves it alone.
        let suiteName = TestDefaultsSuite.makeName("GlassEffects-")
        let defaults = try XCTUnwrap(InMemoryTestDefaults(suiteName: suiteName))
        defer { TestDefaultsSuite.remove(suiteName) }
        defaults.set(false, forKey: StockbarGlassEffects.key)

        XCTAssertTrue(EnvironmentValues().stockbarGlassEffects, "on unless a root says otherwise")
        XCTAssertEqual(drawnCard(store: nil, scheme: .light, accessibility: .init()),
                       StockbarSurfaceStyle.resolve(.card, scheme: .light))
        XCTAssertEqual(drawnPanel(store: nil, accessibility: .init(), glassAvailable: true)?.kind, .glass)
    }

    func testOnlyTheMainWindowRootReadsTheSetting() throws {
        // Read from the sources: hosting either popover needs a running data model.
        let appSources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Stockbar", isDirectory: true)
        func source(_ path: String) throws -> String {
            try String(contentsOf: appSources.appendingPathComponent(path), encoding: .utf8)
        }
        let call = ".stockbarGlassEffectsSetting("
        XCTAssertTrue(try source("Views/StockbarMainView.swift").contains(call))
        for popover in ["Charts/PortfolioMenuPopoverView.swift", "Charts/MenuPriceChartView.swift"] {
            let text = try source(popover)
            XCTAssertTrue(text.contains(".stockbarRollingDigitsSetting()"), "\(popover) is still a popover root")
            XCTAssertFalse(text.contains(call), "\(popover): macOS draws the popover's backing; Glass effects must not reach it")
        }

        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: appSources, includingPropertiesForKeys: nil))
        var callers: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains(call) { callers.append(url.lastPathComponent) }
        }
        XCTAssertEqual(callers, ["StockbarMainView.swift"], "only the main window's root reads Glass effects")
    }

    // Good test: guards the fix for the Glass switch not updating the open window (2026-12-08).
    func testTheSwitchIsOnTheSettingsExportList() {
        XCTAssertEqual(SettingsTransferKeys.settingsKeys[StockbarGlassEffects.key], .bool)
        // No dot: a key with one cannot be observed, so the window would not follow the switch.
        XCTAssertEqual(StockbarGlassEffects.key, "appearanceGlassEffects")
        XCTAssertTrue(StockbarGlassEffects.defaultValue)
    }

    // Each probe is hosted afresh: the in-memory store sends no change notifications.

    private func host<V: View>(_ view: V) -> NSHostingView<V> {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 80, height: 40)
        _ = host.fittingSize
        host.layoutSubtreeIfNeeded()
        return host
    }

    /// The card a probe sits on, under a root reading `store` the way the
    /// main window does, or under no such root when `store` is nil.
    private func drawnCard(store: UserDefaults?, scheme: ColorScheme,
                           accessibility: StockbarSurfaceAccessibility?) -> StockbarSurfaceStyle? {
        let seen = SurfaceSeen()
        let card = SurfaceProbe(seen: seen)
            .stockbarCard()
            .environment(\.stockbarSurfaceAccessibilityOverride, accessibility)
            .environment(\.colorScheme, scheme)
        if let store {
            _ = host(card.stockbarGlassEffectsSetting(store: store))
        } else {
            _ = host(card)
        }
        return seen.value
    }

    private func drawnPanel(store: UserDefaults?, accessibility: StockbarSurfaceAccessibility?,
                            glassAvailable: Bool) -> StockbarShellPanelStyle? {
        let seen = GlassPanelSeen()
        let panel = GlassPanelProbe(seen: seen)
            .stockbarSidebarPanel()
            .environment(\.stockbarSurfaceAccessibilityOverride, accessibility)
            .environment(\.stockbarGlassAvailableOverride, glassAvailable)
        if let store {
            _ = host(panel.stockbarGlassEffectsSetting(store: store))
        } else {
            _ = host(panel)
        }
        return seen.value
    }

    /// How many behind-window blurs the window's background builds.
    private func visualEffectViewCount(windowBackgroundIn store: UserDefaults) -> Int {
        let hosted = host(
            StockbarWindowBackground()
                .environment(\.stockbarSurfaceAccessibilityOverride, StockbarSurfaceAccessibility())
                .stockbarGlassEffectsSetting(store: store)
        )
        func count(_ view: NSView) -> Int {
            (view is NSVisualEffectView ? 1 : 0) + view.subviews.reduce(0) { $0 + count($1) }
        }
        return count(hosted)
    }
}

@MainActor
private final class GlassPanelSeen {
    var value: StockbarShellPanelStyle?
}

private struct GlassPanelProbe: View {
    @Environment(\.stockbarShellPanelStyle) private var style
    let seen: GlassPanelSeen

    var body: some View {
        let _ = (seen.value = style)
        Color.clear
    }
}

// MARK: - Glass surfaces

@MainActor
final class StockbarSurfaceTests: XCTestCase {
    func testEverySurfaceIsSolidUnderReduceTransparency() {
        let solid = StockbarSurfaceAccessibility(reduceTransparency: true)
        for scheme in [ColorScheme.light, .dark] {
            for surface in StockbarSurface.allCases {
                for tint in [nil, Color.orange] {
                    let style = StockbarSurfaceStyle.resolve(surface, tint: tint, scheme: scheme, accessibility: solid)
                    XCTAssertEqual(style.drawnOpacity, 1, accuracy: 0.001, "\(surface) \(scheme) tint \(tint != nil)")
                    XCTAssertNil(style.highlight, "\(surface) keeps no translucent highlight")
                }
            }
        }
    }

    func testIncreaseContrastStrengthensTheStrokeAndTheFill() {
        for scheme in [ColorScheme.light, .dark] {
            for surface in StockbarSurface.allCases {
                let normal = StockbarSurfaceStyle.resolve(surface, scheme: scheme)
                let strong = StockbarSurfaceStyle.resolve(surface, scheme: scheme,
                                                          accessibility: .init(increasedContrast: true))
                XCTAssertGreaterThan(strong.strokeWidth, normal.strokeWidth, "\(surface) \(scheme)")
                XCTAssertGreaterThan(alpha(strong.stroke), alpha(normal.stroke), "\(surface) \(scheme)")
                XCTAssertGreaterThanOrEqual(strong.drawnOpacity, normal.drawnOpacity, "\(surface) \(scheme)")
            }
        }
    }

    func testTheCardIsTranslucentAndDiffersByScheme() {
        let light = StockbarSurfaceStyle.resolve(.card, scheme: .light)
        let dark = StockbarSurfaceStyle.resolve(.card, scheme: .dark)
        XCTAssertNotNil(dark.highlight, "the dark card has its faint top highlight")
        XCTAssertNil(light.highlight, "on the white detail column a white highlight would erase the top hairline")
        XCTAssertNotEqual(light.shadow, .clear, "a light card lifts off the white page with a soft shadow")
        XCTAssertLessThan(light.drawnOpacity, 1)
        XCTAssertLessThan(dark.drawnOpacity, 0.2, "a dark card is a faint tint, not a slab")
        XCTAssertNotEqual(light, dark)
    }

    func testTheMaskedHighlightDrawsWhatTheGradientStrokeDrew() throws {
        // The highlight is a solid hairline under a gradient mask because a
        // gradient stroke cost about 18 MB of drawing memory on the dark
        // Overview. It must still draw what the gradient stroke drew.
        let highlight = try XCTUnwrap(StockbarSurfaceStyle.resolve(.card, scheme: .dark).highlight)
        let shape = RoundedRectangle(cornerRadius: StockbarLayout.cardRadius, style: .continuous)
        let masked = try pixels(StockbarSurfaceHighlight(shape: shape, color: highlight))
        let stroked = try pixels(shape.strokeBorder(
            LinearGradient(colors: [highlight, .clear], startPoint: StockbarSurfaceHighlight<RoundedRectangle>.fadeStart,
                           endPoint: StockbarSurfaceHighlight<RoundedRectangle>.fadeEnd),
            lineWidth: 1
        ))
        XCTAssertEqual(masked.count, stroked.count)
        let largest = zip(masked, stroked).map { abs(Int($0) - Int($1)) }.max() ?? 0
        XCTAssertLessThanOrEqual(largest, 2, "no channel of any pixel differs by more than 2 of 255")
        XCTAssertGreaterThan(masked.max() ?? 0, 20, "the hairline is drawn at all")
    }

    func testTheHighlightFadesOutByMidCard() throws {
        let shape = Rectangle()
        let image = try pixels(StockbarSurfaceHighlight(shape: shape, color: .white), width: 100, height: 100, scale: 1)
        // Alpha of the left edge's hairline (column 0), top to bottom.
        let alpha = { (row: Int) in image[(row * 100) * 4 + 3] }
        XCTAssertGreaterThan(alpha(1), 200, "full strength at the top")
        XCTAssertLessThan(alpha(18), alpha(5), "fading on the way down")
        XCTAssertEqual(alpha(40), 0, "gone by a third of the way down")
        XCTAssertEqual(alpha(90), 0)
    }

    /// RGBA bytes of `view` drawn on its own, at `scale`.
    private func pixels(_ view: some View, width: CGFloat = 160, height: CGFloat = 90, scale: CGFloat = 2) throws -> [UInt8] {
        let renderer = ImageRenderer(content: view.frame(width: width, height: height))
        renderer.scale = scale
        let image = try XCTUnwrap(renderer.cgImage)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let data = try XCTUnwrap(context.data)
        return Array(UnsafeRawBufferPointer(start: data, count: image.width * image.height * 4))
    }

    func testACardHonoursTheSettingsItIsDrawnUnder() {
        XCTAssertEqual(drawnSurface(scheme: .dark, accessibility: .init()),
                       StockbarSurfaceStyle.resolve(.card, scheme: .dark))
        XCTAssertEqual(drawnSurface(scheme: .light, accessibility: .init(increasedContrast: true)),
                       StockbarSurfaceStyle.resolve(.card, scheme: .light, accessibility: .init(increasedContrast: true)))
        let solid = drawnSurface(scheme: .light, accessibility: .init(reduceTransparency: true))
        XCTAssertEqual(solid?.drawnOpacity ?? 0, 1, accuracy: 0.001)
    }

    func testGainAndLossDeepenOnlyInLightModeAndTheSystemColoursStay() throws {
        XCTAssertEqual(StockbarPalette.signed(1), .green, "menu-bar titles, popovers and chart series keep the system green")
        XCTAssertEqual(StockbarPalette.signed(-1), .red)
        XCTAssertEqual(StockbarPalette.signedOnSurface(0, neutral: .primary), .primary)
        XCTAssertEqual(StockbarPalette.signedOnSurface(.nan), .secondary)

        let lightGain = try components(StockbarPalette.signedOnSurface(2), in: .aqua)
        let darkGain = try components(StockbarPalette.signedOnSurface(2), in: .darkAqua)
        let systemGreen = try components(Color(nsColor: .systemGreen), in: .darkAqua)
        XCTAssertEqual(darkGain.green, systemGreen.green, accuracy: 0.01)
        XCTAssertLessThan(lightGain.green, darkGain.green, "a darker green on a light card")
        let lightLoss = try components(StockbarPalette.signedOnSurface(-2), in: .aqua)
        XCTAssertLessThan(lightLoss.red, 0.9)
        XCTAssertGreaterThan(lightLoss.red, lightLoss.green * 3)
    }

    private func alpha(_ color: Color) -> CGFloat {
        NSColor(color).usingColorSpace(.sRGB)?.alphaComponent ?? 0
    }

    private func components(_ color: Color, in appearance: NSAppearance.Name) throws -> (red: CGFloat, green: CGFloat) {
        var result: (CGFloat, CGFloat)?
        try XCTUnwrap(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
            if let rgb = NSColor(color).usingColorSpace(.sRGB) { result = (rgb.redComponent, rgb.greenComponent) }
        }
        return try XCTUnwrap(result)
    }

    /// The surface a card's content is drawn on, read from a real hosting view.
    private func drawnSurface(scheme: ColorScheme, accessibility: StockbarSurfaceAccessibility?) -> StockbarSurfaceStyle? {
        let seen = SurfaceSeen()
        let host = NSHostingView(
            rootView: SurfaceProbe(seen: seen)
                .stockbarCard()
                .environment(\.stockbarSurfaceAccessibilityOverride, accessibility)
                .environment(\.colorScheme, scheme)
        )
        host.frame = NSRect(x: 0, y: 0, width: 80, height: 40)
        host.layoutSubtreeIfNeeded()
        return seen.value
    }
}

@MainActor
private final class SurfaceSeen {
    var value: StockbarSurfaceStyle?
}

private struct SurfaceProbe: View {
    @Environment(\.stockbarSurface) private var surface
    let seen: SurfaceSeen

    var body: some View {
        let _ = (seen.value = surface)
        Color.clear
    }
}

// MARK: - Range switch

@MainActor
final class StockbarSegmentedControlTests: XCTestCase {
    func testTheArrowKeysStepThroughTheOptionsAndStopAtEitherEnd() {
        let options = TestRange.allCases
        XCTAssertEqual(StockbarSegmentedControl<TestRange>.step(from: .day, by: 1, in: options), .week)
        XCTAssertEqual(StockbarSegmentedControl<TestRange>.step(from: .month, by: -1, in: options), .week)
        XCTAssertNil(StockbarSegmentedControl<TestRange>.step(from: .month, by: 1, in: options))
        XCTAssertNil(StockbarSegmentedControl<TestRange>.step(from: .day, by: -1, in: options))
    }

    func testItExposesOneLabelledGroupWithEachSegmentsSelectedState() {
        let exposure = StockbarSegmentedControl<TestRange>.accessibility(
            label: "Time range", options: TestRange.allCases, selection: .week, title: \.rawValue
        )
        XCTAssertEqual(exposure.label, "Time range")
        XCTAssertEqual(exposure.segments.map(\.label), ["1D", "1W", "1M"])
        XCTAssertEqual(exposure.segments.map(\.isSelected), [false, true, false])
    }
}

private enum TestRange: String, CaseIterable {
    case day = "1D", week = "1W", month = "1M"
}

// MARK: - Settings sections

/// Settings' tabs are Glass cards that run the full width of the page, with
/// macOS's grouped rows' arrangement: title and explanation on the left,
/// the control at its natural width on the right.
@MainActor
final class StockbarSettingsLayoutTests: XCTestCase {
    private let space = "settings-layout-test"

    /// Lays `view` out at `size` in a real hosting view and returns the
    /// frames its probes were given, in the root's coordinates.
    private func frames<V: View>(of view: V, size: CGSize) -> [String: CGRect] {
        let seen = SettingsFramesSeen()
        let host = NSHostingView(
            rootView: view
                .environment(\.settingsFramesSeen, seen)
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .coordinateSpace(name: space)
        )
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        return seen.frames
    }

    func testEveryTabsPageRunsTheFullWidthInsideThePagePadding() throws {
        for width in [1_000.0, 1_400.0] {
            let seen = frames(of: StockbarSettingsPage {
                Color.clear.frame(height: 20).settingsProbe("content", in: space)
            }, size: CGSize(width: width, height: 300))
            let content = try XCTUnwrap(seen["content"])
            XCTAssertEqual(content.minX, StockbarLayout.pagePadding, accuracy: 0.5)
            XCTAssertEqual(content.width, width - 2 * StockbarLayout.pagePadding, accuracy: 0.5,
                           "No cap: the content takes the page's whole width at \(width) points")
        }
        // A page taller than the window ends with the bottom inset every page has.
        let tall = frames(of: StockbarSettingsPage {
            Color.clear.frame(height: 900).settingsProbe("content", in: space)
        }, size: CGSize(width: 1_000, height: 300))
        let content = try XCTUnwrap(tall["content"])
        XCTAssertEqual(content.minY, 12, accuracy: 0.5, "Close under the tab bar")
        XCTAssertEqual(StockbarSettingsPage<EmptyView>.contentInsets.bottom, StockbarLayout.pageInsets.bottom)
    }

    func testASectionsCardFillsItsWidthAndCarriesItsTitle() throws {
        let seen = frames(of: StockbarSettingsSection("Portfolio", footer: "A footer.") {
            StockbarSettingsRow("Color Coding") {
                Toggle("Color Coding", isOn: .constant(true))
            }
            .settingsProbe("row", in: space)
        }
        .settingsProbe("card", in: space), size: CGSize(width: 900, height: 300))
        let card = try XCTUnwrap(seen["card"])
        let row = try XCTUnwrap(seen["row"])
        XCTAssertEqual(card.width, 900, accuracy: 0.5)
        // The card's own padding on both sides, and the row below the title.
        XCTAssertEqual(row.minX, 18, accuracy: 0.5)
        XCTAssertEqual(row.width, 900 - 36, accuracy: 0.5)
        XCTAssertGreaterThan(row.minY, card.minY + 18 + 10, "The title comes first")
    }

    func testAPickerOrToggleKeepsItsNaturalWidthAtTheRowsRightEdge() throws {
        let seen = frames(of: VStack(spacing: 0) {
            StockbarSettingsRow("Market Indicators", detail: "Show pre-market, after-hours and closed-market indicators.") {
                Toggle("Market Indicators", isOn: .constant(false))
                    .toggleStyle(StockbarSettingsSwitchStyle())
                    .settingsProbe("toggle", in: space)
            }
            .settingsProbe("toggleRow", in: space)
            StockbarSettingsRow("Measure P&L Against", detail: longExplanation) {
                basisPicker
                    .settingsProbe("picker", in: space)
            }
            .settingsProbe("pickerRow", in: space)
        }, size: CGSize(width: 700, height: 300))
        for name in ["toggle", "picker"] {
            let control = try XCTUnwrap(seen[name])
            let row = try XCTUnwrap(seen[name + "Row"])
            XCTAssertEqual(control.maxX, row.maxX, accuracy: 0.5, "\(name) sits at the row's right edge")
            XCTAssertLessThan(control.width, 200, "\(name) does not stretch")
            XCTAssertGreaterThan(control.width, 10)
        }
        // Its label is hidden from sight (VoiceOver still reads it), and a long
        // explanation beside it does not squeeze it, even in a narrow row.
        let natural = NSHostingView(rootView: basisPicker.labelsHidden()).fittingSize.width
        XCTAssertEqual(try XCTUnwrap(seen["picker"]).width, natural, accuracy: 1)
        let narrow = frames(of: StockbarSettingsRow("Measure P&L Against", detail: longExplanation) {
            basisPicker.settingsProbe("picker", in: space)
        }, size: CGSize(width: 320, height: 600))
        XCTAssertEqual(try XCTUnwrap(narrow["picker"]).width, natural, accuracy: 1)
    }

    private var basisPicker: some View {
        Picker("Measure P&L Against", selection: .constant("Cost of Current Holdings")) {
            ForEach(["Net Deposits", "Cost of Current Holdings"], id: \.self) { Text($0).tag($0) }
        }
    }

    private var longExplanation: String {
        String(repeating: "Net deposits are the money you paid in less what you took out, as Folync reports them. ", count: 4)
    }

    func testATextFieldStretchesAcrossTheRestOfItsRow() throws {
        let seen = frames(of: StockbarSettingsRow("Custom Template", stretchesControl: true) {
            TextField("Custom Template", text: .constant(""))
                .settingsProbe("field", in: space)
        }
        .settingsProbe("row", in: space), size: CGSize(width: 800, height: 100))
        let field = try XCTUnwrap(seen["field"])
        let row = try XCTUnwrap(seen["row"])
        XCTAssertEqual(field.maxX, row.maxX, accuracy: 0.5)
        XCTAssertGreaterThan(field.width, 550, "The field takes what the title leaves")
        XCTAssertGreaterThan(field.minX, 100, "The title keeps its own width on the left")
    }

    func testTheExplanationSitsUnderItsTitleOnTheLeft() throws {
        let seen = frames(of: StockbarSettingsRow("Logs") {
            Button("Open Diagnostics") {}
                .settingsProbe("button", in: space)
        } detail: {
            Text("View, refresh and clear Stockbar's log. Credentials are redacted.")
                .settingsProbe("detail", in: space)
        }
        .settingsProbe("row", in: space), size: CGSize(width: 700, height: 100))
        let detail = try XCTUnwrap(seen["detail"])
        let button = try XCTUnwrap(seen["button"])
        let row = try XCTUnwrap(seen["row"])
        XCTAssertEqual(detail.minX, row.minX, accuracy: 0.5)
        XCTAssertGreaterThan(detail.minY, row.minY + 8, "Under the title, not beside it")
        XCTAssertLessThan(detail.maxX, button.minX, "The explanation stays clear of the control")
    }

    func testTheTabsKeepTheirNamesAndOrder() {
        let titles = SettingsTab.allCases.map(\.title)
        XCTAssertEqual(titles.first, "General")
        let expectedOrder = ["General", "Menu Bar", "Appearance", "Connections", "Refresh", "Advanced"]
        XCTAssertEqual(titles.filter(expectedOrder.contains), expectedOrder)
        XCTAssertEqual(SettingsTab.dataSources.title, "Connections")
        XCTAssertTrue(SettingsTab.allCases.allSatisfy { !$0.subtitle.isEmpty })
    }
}

@MainActor
private final class SettingsFramesSeen {
    var frames: [String: CGRect] = [:]
}

private struct SettingsFramesSeenKey: EnvironmentKey {
    static let defaultValue: SettingsFramesSeen? = nil
}

private extension EnvironmentValues {
    var settingsFramesSeen: SettingsFramesSeen? {
        get { self[SettingsFramesSeenKey.self] }
        set { self[SettingsFramesSeenKey.self] = newValue }
    }
}

/// Records the frame it is laid out at, as layout happens.
private struct SettingsFrameProbe: View {
    @Environment(\.settingsFramesSeen) private var seen
    let name: String
    let space: String

    var body: some View {
        GeometryReader { proxy in
            let _ = seen?.frames[name] = proxy.frame(in: .named(space))
            Color.clear
        }
    }
}

private extension View {
    func settingsProbe(_ name: String, in space: String) -> some View {
        background(SettingsFrameProbe(name: name, space: space))
    }
}
