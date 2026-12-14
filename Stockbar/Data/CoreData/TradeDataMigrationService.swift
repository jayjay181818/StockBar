@preconcurrency import CoreData
@preconcurrency import Foundation

/// Errors that can occur during trade data migration
enum TradeDataMigrationError: Error {
    case decodingFailed(Error)
    case validationFailed
    case migrationIncomplete
    case coreDataError(Error)
}

enum CoreDataPortfolioMigrationSafety {
    static let establishedKey = DataModel.coreDataPortfolioEstablishedKey

    /// Retained UserDefaults trades are a first-run recovery source only. Once
    /// Core Data has held a portfolio, an empty store can be intentional.
    static func shouldMigrateLegacyTrades(in defaults: UserDefaults) -> Bool {
        !defaults.bool(forKey: establishedKey)
    }
}

/// Service responsible for migrating trade data from UserDefaults to Core Data
final class TradeDataMigrationService: @unchecked Sendable {
    
    private let tradeDataService = TradeDataService()
    private let decoder = JSONDecoder()
    private let logger = Logger.shared
    private let migrationKey = "TradeDataMigrationCompleted"
    
    // MARK: - Migration Status
    
    /// Check if trades have been migrated from UserDefaults to Core Data
    func areTradesMigrated() async -> Bool {
        return await tradeDataService.areTradesMigrated()
    }
    
    /// Check if trading info has been migrated from UserDefaults to Core Data
    func isTradingInfoMigrated() async -> Bool {
        return await tradeDataService.isTradingInfoMigrated()
    }
    
    // MARK: - Migration Methods
    
    /// Migrate all trade data from UserDefaults to Core Data
    func migrateAllData() async throws {
        Task { await logger.info("🔄 MIGRATION: Starting trade data migration from UserDefaults to Core Data") }
        let defaults = StockbarRuntimeStorage.userDefaults
        let portfolioEstablished = defaults.bool(forKey: CoreDataPortfolioMigrationSafety.establishedKey)
        
        // Check if migration has already been completed
        if defaults.bool(forKey: migrationKey) {
            if portfolioEstablished {
                Task { await logger.info("✅ MIGRATION: Portfolio was already established; retained legacy trades will not be imported") }
                return
            }
            let hasLegacyTrades = defaults.data(forKey: "usertrades") != nil
            let hasCoreDataTrades = await tradeDataService.areTradesMigrated()
            if !hasLegacyTrades || hasCoreDataTrades {
                Task { await logger.info("✅ MIGRATION: Trade data migration already completed") }
                return
            }

            Task { await logger.warning("⚠️ MIGRATION: Migration was marked complete but Core Data has no trades; rerunning from UserDefaults") }
        }
        
        do {
            if CoreDataPortfolioMigrationSafety.shouldMigrateLegacyTrades(in: defaults) {
                try await migrateTradesFromUserDefaults()
            } else {
                Task { await logger.info("⏭️ MIGRATION: Skipping retained legacy trades because the Core Data portfolio was already established") }
            }
            
            try await migrateTradingInfoFromUserDefaults()
            
            if try await validateMigration() {
                Task { await logger.info("✅ MIGRATION: Successfully migrated trades to Core Data") }
            } else {
                Task { await logger.error("❌ MIGRATION: Failed to migrate trades") }
                throw TradeDataMigrationError.validationFailed
            }
        } catch {
            Task { await logger.error("❌ MIGRATION: Failed to migrate trades: \(error)") }
            throw error
        }
        
        if defaults.object(forKey: "usertrades") == nil && defaults.object(forKey: "tradingInfoData") == nil {
            Task { await logger.info("⏭️ MIGRATION: Trades already migrated, skipping") }
        }
        
        try await migrateAndValidateTradingInfo()

        // Mark migration as completed
        if !portfolioEstablished && hasNonEmptyLegacyPortfolioTrades(defaults: defaults) {
            defaults.set(true, forKey: CoreDataPortfolioMigrationSafety.establishedKey)
        }
        defaults.set(true, forKey: migrationKey)
        Task { await logger.info("🎉 MIGRATION: Complete trade data migration successful") }
    }

    private func migrateAndValidateTradingInfo() async throws {
        do {
            try await migrateTradingInfoFromUserDefaults()
            if try await validateMigration() {
                Task { await logger.info("✅ MIGRATION: Successfully migrated trading info to Core Data") }
            } else {
                Task { await logger.error("❌ MIGRATION: Failed to migrate trading info") }
                throw TradeDataMigrationError.validationFailed
            }
        } catch {
            Task { await logger.error("❌ MIGRATION: Failed to migrate trading info: \(error)") }
            throw error
        }

        if StockbarRuntimeStorage.userDefaults.object(forKey: "tradingInfoData") == nil {
            Task { await logger.info("⏭️ MIGRATION: Trading info already migrated, skipping") }
        }
    }

    private func migrateTradesFromUserDefaults() async throws {
        Task { await logger.info("🔄 MIGRATION: Migrating trades from UserDefaults") }

        let defaults = StockbarRuntimeStorage.userDefaults
        guard CoreDataPortfolioMigrationSafety.shouldMigrateLegacyTrades(in: defaults) else {
            Task { await logger.info("⏭️ MIGRATION: Retained legacy trades were ignored because the Core Data portfolio was already established") }
            return
        }
        
        // Check if UserDefaults has trade data (using correct key)
        guard let tradesData = defaults.data(forKey: "usertrades") else {
            Task { await logger.info("ℹ️ MIGRATION: No trades found in UserDefaults, creating empty Core Data storage") }
            try backupUserDefaultsData()
            return
        }
        
        // Decode trades from UserDefaults
        let trades: [Trade]
        do {
            trades = try JSONDecoder().decode([Trade].self, from: tradesData)
                .filter { !SymbolMetadata.isBenchmarkSymbol($0.name) }
            Task { await logger.info("📊 MIGRATION: Found \(trades.count) portfolio trades in UserDefaults") }
        } catch {
            Task { await logger.error("❌ MIGRATION: Failed to decode trades from UserDefaults: \(error)") }
            throw TradeDataMigrationError.decodingFailed(error)
        }
        
        // Save trades to Core Data
        do {
            try await tradeDataService.saveAllTrades(trades)
            Task { await logger.info("💾 MIGRATION: Successfully saved \(trades.count) trades to Core Data") }
            
            // Verify the migration
            let migratedTrades = try await tradeDataService.loadAllTrades()
            Task { await logger.info("✅ MIGRATION: Verified \(migratedTrades.count) trades in Core Data") }
        } catch {
            Task { await logger.error("❌ MIGRATION: Failed to save trades to Core Data: \(error)") }
            throw error
        }
    }

    private func hasNonEmptyLegacyPortfolioTrades(defaults: UserDefaults) -> Bool {
        guard let data = defaults.data(forKey: "usertrades"),
              let trades = try? decoder.decode([Trade].self, from: data) else {
            return false
        }
        return trades.contains { !SymbolMetadata.isBenchmarkSymbol($0.name) }
    }
    
    private func migrateTradingInfoFromUserDefaults() async throws {
        Task { await logger.info("🔄 MIGRATION: Migrating trading info from UserDefaults") }
        
        // Check if UserDefaults has trading info data (using correct key)
        guard let tradingInfoData = StockbarRuntimeStorage.userDefaults.data(forKey: "tradingInfoData") else {
            Task { await logger.info("ℹ️ MIGRATION: No trading info found in UserDefaults, creating empty Core Data storage") }
            try backupUserDefaultsData()
            return
        }
        
        // Decode trading info from UserDefaults
        let tradingInfoDict: [String: TradingInfo]
        do {
            tradingInfoDict = try JSONDecoder().decode([String: TradingInfo].self, from: tradingInfoData)
            Task { await logger.info("📊 MIGRATION: Found trading info for \(tradingInfoDict.count) symbols in UserDefaults") }
        } catch {
            Task { await logger.error("❌ MIGRATION: Failed to decode trading info from UserDefaults: \(error)") }
            throw TradeDataMigrationError.decodingFailed(error)
        }
        
        // Save trading info to Core Data
        do {
            try await tradeDataService.saveAllTradingInfo(tradingInfoDict)
            Task { await logger.info("💾 MIGRATION: Successfully saved trading info for \(tradingInfoDict.count) symbols to Core Data") }
            
            // Verify the migration
            let migratedTradingInfo = try await tradeDataService.loadAllTradingInfo()
            Task { await logger.info("✅ MIGRATION: Verified trading info for \(migratedTradingInfo.count) symbols in Core Data") }
        } catch {
            Task { await logger.error("❌ MIGRATION: Failed to save trading info to Core Data: \(error)") }
            throw error
        }
    }
    
    private func backupUserDefaultsData() throws {
        Task { await logger.info("💾 MIGRATION: Creating backup of UserDefaults trade data") }
        
        let backupDirectory = StockbarRuntimeStorage
            .bundleApplicationSupportDirectory()
            .appendingPathComponent("Migration Backups", isDirectory: true)
        try FileManager.default.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
        
        // Backup trades
        if let tradesData = StockbarRuntimeStorage.userDefaults.data(forKey: "usertrades") {
            let tradesBackupURL = backupDirectory.appendingPathComponent("trades_backup_\(Date().timeIntervalSince1970).json")
            try tradesData.write(to: tradesBackupURL)
            Task { await logger.info("💾 MIGRATION: Trades backup saved to \(tradesBackupURL.path)") }
        }
        
        // Backup trading info
        if let tradingInfoData = StockbarRuntimeStorage.userDefaults.data(forKey: "tradingInfoData") {
            let tradingInfoBackupURL = backupDirectory.appendingPathComponent("tradingInfo_backup_\(Date().timeIntervalSince1970).json")
            try tradingInfoData.write(to: tradingInfoBackupURL)
            Task { await logger.info("💾 MIGRATION: Trading info backup saved to \(tradingInfoBackupURL.path)") }
        }
        
        // Backup other user data
        let userDataDict = StockbarRuntimeStorage.userDefaults.dictionaryRepresentation()
        let userDataBackupURL = backupDirectory.appendingPathComponent("user_data_backup_\(Date().timeIntervalSince1970).plist")
        (userDataDict as NSDictionary).write(to: userDataBackupURL, atomically: true)
        Task { await logger.info("💾 MIGRATION: User data backup saved to \(userDataBackupURL.path)") }
    }
    
    func validateMigration() async throws -> Bool {
        Task { await logger.info("🔍 MIGRATION: Validating migration integrity") }
        
        // Compare retained trades only during the first migration. Afterwards,
        // they may be stale and must not repopulate an intentionally empty store.
        let defaults = StockbarRuntimeStorage.userDefaults
        if CoreDataPortfolioMigrationSafety.shouldMigrateLegacyTrades(in: defaults),
           let tradesData = defaults.data(forKey: "usertrades") {
            do {
                let userDefaultsTrades = try JSONDecoder().decode([Trade].self, from: tradesData)
                    .filter { !SymbolMetadata.isBenchmarkSymbol($0.name) }
                let coreDataTrades = try await tradeDataService.loadAllTrades()
                    .filter { !SymbolMetadata.isBenchmarkSymbol($0.name) }
                
                if userDefaultsTrades.count != coreDataTrades.count {
                    Task { await logger.error("❌ MIGRATION: Trade count mismatch - UserDefaults: \(userDefaultsTrades.count), Core Data: \(coreDataTrades.count)") }
                    return false
                } else {
                    Task { await logger.info("✅ MIGRATION: Trade counts match (\(userDefaultsTrades.count))") }
                }
                
                // Verify each trade exists in Core Data
                for userDefaultsTrade in userDefaultsTrades where !coreDataTrades.contains(where: { $0.name == userDefaultsTrade.name }) {
                    Task { await logger.error("❌ MIGRATION: Trade \(userDefaultsTrade.name) missing from Core Data") }
                    return false
                }
            } catch {
                Task { await logger.error("❌ MIGRATION: Failed to validate trades: \(error)") }
                return false
            }
        }
        
        // Compare UserDefaults trading info with Core Data trading info
        if let tradingInfoData = StockbarRuntimeStorage.userDefaults.data(forKey: "tradingInfoData") {
            do {
                let userDefaultsTradingInfo = try JSONDecoder().decode([String: TradingInfo].self, from: tradingInfoData)
                let coreDataTradingInfo = try await tradeDataService.loadAllTradingInfo()
                
                if userDefaultsTradingInfo.count != coreDataTradingInfo.count {
                    Task { await logger.error("❌ MIGRATION: Trading info count mismatch - UserDefaults: \(userDefaultsTradingInfo.count), Core Data: \(coreDataTradingInfo.count)") }
                    return false
                } else {
                    Task { await logger.info("✅ MIGRATION: Trading info counts match (\(userDefaultsTradingInfo.count))") }
                }
            } catch {
                Task { await logger.error("❌ MIGRATION: Failed to validate trading info: \(error)") }
                return false
            }
        }
        
        let validationPassed = true // If we reach here, all validations passed
        if validationPassed {
            Task { await logger.info("🎉 MIGRATION: Validation successful - all data migrated correctly") }
        }
        
                return validationPassed
    }
}
