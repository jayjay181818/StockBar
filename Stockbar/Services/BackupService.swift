//
//  BackupService.swift
//  Stockbar
//
//  Created for v2.2.10
//  Automatic portfolio backup and restore functionality
//

import Cocoa
import Foundation

/// Service for managing automatic portfolio backups
@MainActor
class BackupService {
    static let shared = BackupService()

    // MARK: - Configuration
    private let backupDirectoryName = "Backups"
    private let backupFilePrefix = "portfolio_backup_"
    private let backupFileExtension = "json"
    /// The newest backups are always kept, whatever their age.
    private let minimumBackupsKept = 5

    /// Default retention period in days
    var retentionDays: Int {
        get { StockbarRuntimeStorage.userDefaults.integer(forKey: "backupRetentionDays") == 0 ? 30 : StockbarRuntimeStorage.userDefaults.integer(forKey: "backupRetentionDays") }
        set { StockbarRuntimeStorage.userDefaults.set(newValue, forKey: "backupRetentionDays") }
    }

    /// Last successful backup date
    var lastBackupDate: Date? {
        get { StockbarRuntimeStorage.userDefaults.object(forKey: "lastBackupDate") as? Date }
        set { StockbarRuntimeStorage.userDefaults.set(newValue, forKey: "lastBackupDate") }
    }

    private let logger = Logger.shared
    private let fileManager = FileManager.default

    private let clock: () -> Date
    private let store: SettingsTransferStoreHost
    private let recoveryRoot: URL?

    init(clock: @escaping () -> Date = Date.init,
         store: SettingsTransferStoreHost = CoreDataStack.shared, recoveryRoot: URL? = nil) {
        self.clock = clock
        self.store = store
        self.recoveryRoot = recoveryRoot
    }

    // MARK: - Backup Directory Management

    /// Returns the backup directory URL, creating it if needed
    func getBackupDirectory() throws -> URL {
        let stockbarDir = StockbarRuntimeStorage.stockbarApplicationSupportDirectory(fileManager: fileManager)
        let backupDir = stockbarDir.appendingPathComponent(backupDirectoryName)

        if !fileManager.fileExists(atPath: backupDir.path) {
            try fileManager.createDirectory(at: backupDir, withIntermediateDirectories: true)
            Task { await logger.info("Created backup directory at: \(backupDir.path)") }
        }

        return backupDir
    }

    /// Opens the backup directory in Finder
    func openBackupDirectory() {
        do {
            let backupDir = try getBackupDirectory()
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: backupDir.path)
        } catch {
            Task { await logger.error("Failed to open backup directory: \(error.localizedDescription)") }
        }
    }

    // MARK: - Backup Operations

    /// Performs automatic daily backup if needed
    func performAutomaticBackupIfNeeded(trades: [RealTimeTrade]) async -> Bool {
        // Check if backup was already done today
        if let lastBackup = lastBackupDate,
           Calendar.current.isDateInToday(lastBackup) {
            await logger.debug("Backup already performed today, skipping")
            return true
        }

        return await performBackup(trades: trades, automatic: true) != .failed
    }

    /// Performs manual backup
    func performManualBackup(trades: [RealTimeTrade]) async -> Bool {
        return await performBackup(trades: trades, automatic: false) == .saved
    }

    /// Manual backup that tells an empty portfolio apart from a failed write,
    /// so the app does not report "failed" when there was nothing to save.
    func performManualBackupReportingOutcome(trades: [RealTimeTrade]) async -> BackupOutcome {
        return await performBackup(trades: trades, automatic: false)
    }

    /// If the model could not read the holdings, preserve the entire open
    /// SQLite store, including its WAL, before allowing a replacement.
    func performPreRestoreBackup(
        trades: [RealTimeTrade], loadFailed: Bool, keeping restoreURL: URL
    ) async throws -> URL? {
        if loadFailed {
            return try await Self.copyUnreadablePortfolio(store: store, recoveryRoot: recoveryRoot)
        }
        guard await performBackup(trades: trades, automatic: false, keeping: restoreURL) != .failed else {
            throw BackupRestoreError.safetyBackupFailed
        }
        return nil
    }

    private nonisolated static func copyUnreadablePortfolio(
        store: SettingsTransferStoreHost, recoveryRoot: URL?
    ) async throws -> URL {
        guard let source = store.transferStoreURL else { throw BackupRestoreError.safetyBackupFailed }
        let recovery = CoreDataStoreRecovery(recoveryRoot: recoveryRoot)
        let directory = try recovery.makeBackupDirectory(prefix: "pre-restore")
        let destination = directory.appendingPathComponent(source.lastPathComponent)
        try CoreDataStoreTransfer.copyStore(from: source, to: destination, model: store.transferModel)
        _ = try CoreDataStoreTransfer.validateStore(at: destination, model: store.transferModel)
        return destination
    }

    /// Backup taken before a settings import replaces the portfolio database.
    func performPreImportBackup(trades: [RealTimeTrade]) async -> Bool {
        return await performBackup(trades: trades, automatic: false) != .failed
    }

    /// Core backup implementation
    private func performBackup(trades: [RealTimeTrade], automatic: Bool, keeping keptURL: URL? = nil) async -> BackupOutcome {
        do {
            let backupDir = try getBackupDirectory()

            // Generate filename with today's date
            // A fixed locale: a non-Gregorian system calendar would otherwise
            // change the year in the name and the order the files sort in.
            let dateFormatter = DateFormatter()
            dateFormatter.locale = Locale(identifier: "en_US_POSIX")
            dateFormatter.dateFormat = "yyyy-MM-dd"
            let now = clock()
            let dateString = dateFormatter.string(from: now)

            // Add time suffix for manual backups (allow multiple per day)
            let timeFormatter = DateFormatter()
            timeFormatter.locale = Locale(identifier: "en_US_POSIX")
            timeFormatter.dateFormat = "HHmmss"
            let timeString = automatic ? "" : "_\(timeFormatter.string(from: now))_\(UUID().uuidString)"

            let filename = "\(backupFilePrefix)\(dateString)\(timeString).\(backupFileExtension)"
            let backupURL = backupDir.appendingPathComponent(filename)

            let nonEmptyTrades = trades.filter { !$0.trade.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

            // Convert user portfolio trades to exportable format. Benchmarks are internal rows.
            let exportData = nonEmptyTrades.filter { trade in
                !SymbolMetadata.isBenchmarkSymbol(trade.trade.name)
            }.map { trade in
                PortfolioExportData(from: trade.trade)
            }

            guard !exportData.isEmpty else {
                if nonEmptyTrades.isEmpty {
                    await logger.debug("Backup skipped because no portfolio rows were present")
                } else {
                    await logger.debug("Backup skipped because only internal benchmark rows were present")
                }
                return .nothingToBackUp
            }

            // Encode to JSON
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            encoder.nonConformingFloatEncodingStrategy = PortfolioExportData.nonFiniteEncoding

            let jsonData = try encoder.encode(exportData)
            if automatic {
                try jsonData.write(to: backupURL, options: .atomic)
            } else {
                // Publish only a complete file. The move refuses to replace
                // an existing destination, even on a filename collision.
                let staging = backupDir.appendingPathComponent(".\(UUID().uuidString).tmp")
                try jsonData.write(to: staging, options: .withoutOverwriting)
                defer { try? fileManager.removeItem(at: staging) }
                try fileManager.moveItem(at: staging, to: backupURL)
            }

            // Update last backup date
            lastBackupDate = now
            // An open Settings or Backups page read the date before this backup ran.
            await MainActor.run { NotificationCenter.default.post(name: .stockbarBackupDidComplete, object: nil) }

            // Cleanup old backups
            try await cleanupOldBackups(keeping: keptURL)

            await logger.info("Backup successful: \(filename)")
            return .saved
        } catch {
            await logger.error("Backup failed: \(error.localizedDescription)")
            return .failed
        }
    }

    // MARK: - Restore Operations

    /// Lists all available backup files
    func listAvailableBackups() -> [BackupInfo] {
        do {
            let backupDir = try getBackupDirectory()
            let contents = try fileManager.contentsOfDirectory(at: backupDir, includingPropertiesForKeys: [.creationDateKey, .fileSizeKey], options: .skipsHiddenFiles)

            let backups = contents
                .filter { $0.pathExtension == backupFileExtension && $0.lastPathComponent.starts(with: backupFilePrefix) }
                .compactMap { url -> BackupInfo? in
                    guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
                          let creationDate = attributes[.creationDate] as? Date,
                          let fileSize = attributes[.size] as? Int64 else {
                        return nil
                    }

                    return BackupInfo(url: url, date: creationDate, size: fileSize)
                }
                .sorted { $0.date > $1.date } // Most recent first

            return backups
        } catch {
            Task { await logger.error("Failed to list backups: \(error.localizedDescription)") }
            return []
        }
    }

    /// Restores portfolio from a backup file
    func restoreFromBackup(backupURL: URL) async throws -> [Trade] {
        await logger.info("Restoring from backup: \(backupURL.lastPathComponent)")

        let data = try Data(contentsOf: backupURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.nonConformingFloatDecodingStrategy = PortfolioExportData.nonFiniteDecoding

        let exportData = try decoder.decode([PortfolioExportData].self, from: data)
        let trades = exportData
            .map { $0.toTrade() }
            .filter { !SymbolMetadata.isBenchmarkSymbol($0.name) }

        guard !trades.isEmpty || exportData.isEmpty else {
            throw BackupRestoreError.noRestorablePortfolioTrades
        }

        await logger.info("Successfully restored \(trades.count) trades from backup")
        return trades
    }

    /// Preview backup contents without restoring
    func previewBackup(backupURL: URL) throws -> [PortfolioExportData] {
        let data = try Data(contentsOf: backupURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.nonConformingFloatDecodingStrategy = PortfolioExportData.nonFiniteDecoding

        return try decoder.decode([PortfolioExportData].self, from: data)
            .filter { !SymbolMetadata.isBenchmarkSymbol($0.symbol) }
    }

    // MARK: - Cleanup

    static func retentionCutoff(days: Int, now: Date) -> Date? {
        guard days > 0 else { return nil }
        return Calendar.current.date(byAdding: .day, value: -days, to: now)
    }

    /// Removes backups older than retention period
    private func cleanupOldBackups(keeping keptURL: URL? = nil) async throws {
        let backupDir = try getBackupDirectory()
        let contents = try fileManager.contentsOfDirectory(at: backupDir, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles)

        guard let cutoffDate = Self.retentionCutoff(days: retentionDays, now: clock()) else {
            await logger.warning("Skipping backup cleanup because the retention cutoff is invalid")
            return
        }

        var dated: [(url: URL, created: Date)] = []
        for fileURL in contents where fileURL.pathExtension == backupFileExtension
            && fileURL.lastPathComponent.starts(with: backupFilePrefix) {
            let attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
            dated.append((fileURL, attributes[.creationDate] as? Date ?? .distantPast))
        }

        var deletedCount = 0
        for fileURL in Self.backupsToDelete(dated, cutoff: cutoffDate, minimumKept: minimumBackupsKept, keeping: keptURL) {
            try fileManager.removeItem(at: fileURL)
            deletedCount += 1
            await logger.debug("Deleted old backup: \(fileURL.lastPathComponent)")
        }

        if deletedCount > 0 {
            await logger.info("Cleaned up \(deletedCount) old backup(s)")
        }
    }

    /// Backups older than the cutoff, except the newest `minimumKept` (so a
    /// long gap between launches never deletes every backup) and `keptURL`.
    nonisolated static func backupsToDelete(
        _ backups: [(url: URL, created: Date)],
        cutoff: Date,
        minimumKept: Int,
        keeping keptURL: URL?
    ) -> [URL] {
        backups
            .sorted { $0.created > $1.created }
            .dropFirst(minimumKept)
            .filter { $0.created < cutoff && $0.url.standardizedFileURL != keptURL?.standardizedFileURL }
            .map(\.url)
    }
}

enum BackupRestoreError: LocalizedError {
    case noRestorablePortfolioTrades
    case safetyBackupFailed

    var errorDescription: String? {
        switch self {
        case .safetyBackupFailed:
            return "Stockbar could not save a safety copy of your current portfolio. Nothing was restored."
        case .noRestorablePortfolioTrades:
            return "This backup only contains internal benchmark rows and cannot restore a portfolio."
        }
    }
}

// MARK: - Supporting Types

/// Information about a backup file
struct BackupInfo: Identifiable {
    let id = UUID()
    let url: URL
    let date: Date
    let size: Int64

    var filename: String {
        url.lastPathComponent
    }

    var formattedDate: String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

/// What a backup attempt did.
enum BackupOutcome: Equatable, Sendable {
    case saved
    /// No holdings to save: not an error, and no file was written.
    case nothingToBackUp
    case failed

    /// The line shown to the user after "Back Up Now".
    var userMessage: String {
        switch self {
        case .saved: return "Backup completed."
        case .nothingToBackUp: return "Nothing to back up yet. Add a holding first."
        case .failed: return "Backup failed. See Diagnostics for details."
        }
    }
}

extension Notification.Name {
    /// Posted on the main actor after a backup file has been written.
    static let stockbarBackupDidComplete = Notification.Name("stockbarBackupDidComplete")
}
