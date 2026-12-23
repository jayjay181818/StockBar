import Foundation
import Security

/// Only the locally packaged app can opt in. A preference written by a
/// personal copy must never change a public build's credential backend.
enum PersonalRelease {
    static var isPersonal: Bool {
        Bundle.main.object(forInfoDictionaryKey: "StockbarPersonalRelease") as? Bool == true
    }

    static var canSync: Bool {
        guard isPersonal, !StockbarRuntimeStorage.acceptance.isEnabled,
              let task = SecTaskCreateFromSelf(nil),
              let team = SecTaskCopyValueForEntitlement(task, "com.apple.developer.team-identifier" as CFString, nil) as? String,
              let app = SecTaskCopyValueForEntitlement(task, "com.apple.application-identifier" as CFString, nil) as? String,
              let bundle = Bundle.main.bundleIdentifier else { return false }
        // Some older Apple accounts have an App ID prefix distinct from
        // their team ID. macOS verifies the exact entitlement against the profile.
        return !team.isEmpty && app.count == 11 + bundle.count && app.hasSuffix(".\(bundle)")
    }
}

/// Keychain synchronizes one item at a time. Keep each credential pair
/// together, but never rewrite another provider's item on a save or removal.
enum CredentialGroup: Hashable, Sendable {
    case folync
    case trading(Trading212Environment)
    case market(MarketDataAPIKey)

    static let all: [Self] = [.folync] + Trading212Environment.allCases.map(Self.trading)
        + MarketDataAPIKey.allCases.map(Self.market)

    var account: String {
        switch self {
        case .folync: "folync"
        case .trading(let environment): "trading212.\(environment.rawValue)"
        case .market(let key): "marketdata.\(key.rawValue)"
        }
    }

    var keys: Set<String> {
        switch self {
        case .folync: ["folync.token", "folync.server"]
        case .trading: ["\(account).apiKey", "\(account).apiSecret"]
        case .market: [account]
        }
    }

    func validated(_ values: [String: String]) throws -> [String: String] {
        if self == .folync, values["folync.server"] == nil { throw CredentialSyncError.unboundServer }
        guard Set(values.keys) == keys,
              values.values.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw CredentialVaultError.unreadableContents
        }
        if self == .folync {
            guard let server = values["folync.server"], server.hasPrefix("https://"),
                  FolyncCredentialStore.server(of: server) == server else { throw CredentialSyncError.unboundServer }
        }
        return values
    }
}

enum CredentialSyncError: Error, LocalizedError {
    case conflict, unboundServer, unavailable

    var errorDescription: String? {
        switch self {
        case .conflict:
            "This Mac and iCloud have different credentials for the same connection. To use the iCloud copy, remove the conflicting local key while sync is off and try again."
        case .unboundServer:
            "Save the Folync token with its HTTPS server address before turning on sync."
        case .unavailable:
            "Stockbar couldn’t verify the Keychain change. Check Keychain access and try again. Some credentials may already have been copied."
        }
    }
}

struct SyncedCredential: Codable, Equatable, Sendable {
    let values: [String: String]
    let endpoint: String?

    init(group: CredentialGroup, values: [String: String], endpoint: String? = nil) throws {
        self.values = try group.validated(values)
        // The original HTTPS path is useful for servers behind a proxy. Never
        // copy a URL containing credentials, query parameters or a fragment.
        if group == .folync, let endpoint, let url = URL(string: endpoint),
           (try? FolyncEndpointPolicy.validate(url)) != nil,
           FolyncCredentialStore.server(of: endpoint) == values["folync.server"] {
            self.endpoint = endpoint
        } else {
            self.endpoint = nil
        }
    }
}

protocol CredentialSyncStorage: Sendable {
    func read(_ group: CredentialGroup, interactive: Bool) throws -> SyncedCredential?
    func accounts() throws -> Set<String>
    func write(_ item: SyncedCredential, to group: CredentialGroup, insertOnly: Bool) throws
    func remove(_ group: CredentialGroup) throws
}

struct ICloudCredentialStorage: CredentialSyncStorage {
    static func query(_ group: CredentialGroup?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.stockbar.credentials.sync.v1",
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: true
        ]
        if let group { query[kSecAttrAccount as String] = group.account }
        return query
    }

    func accounts() throws -> Set<String> {
        var query = Self.query(nil)
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        query[kSecReturnAttributes as String] = true
        query[kSecUseAuthenticationContext as String] = KeychainQuery.silentContext()
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw CredentialVaultError(status: status) }
        guard let rows = result as? [[String: Any]] else { throw CredentialVaultError.unreadableContents }
        return Set(rows.compactMap { $0[kSecAttrAccount as String] as? String })
    }

    func read(_ group: CredentialGroup, interactive: Bool) throws -> SyncedCredential? {
        guard let data = try KeychainQuery.data(Self.query(group), allowUserInteraction: interactive) else { return nil }
        guard let value = try? JSONDecoder().decode(SyncedCredential.self, from: data) else {
            throw CredentialVaultError.unreadableContents
        }
        return try SyncedCredential(group: group, values: value.values, endpoint: value.endpoint)
    }

    func write(_ item: SyncedCredential, to group: CredentialGroup, insertOnly: Bool) throws {
        let query = Self.query(group)
        let attributes: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(item)]
        if !insertOnly {
            let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            if status == errSecSuccess { return }
            guard status == errSecItemNotFound else { throw CredentialVaultError(status: status) }
        }

        var add = query.merging(attributes) { _, new in new }
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        add[kSecAttrLabel as String] = "Stockbar – \(group.account)"
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem { throw CredentialSyncError.conflict }
        guard status == errSecSuccess else { throw CredentialVaultError(status: status) }
    }

    func remove(_ group: CredentialGroup) throws {
        try KeychainQuery.delete(Self.query(group))
    }
}

extension CredentialSyncStorage {
    /// Preflight *all* conflicts before adding any item. An insert racing
    /// another Mac must fail rather than replacing its credentials.
    func copyMissing(_ local: [String: String], endpoint: String?) throws {
        var additions: [(CredentialGroup, SyncedCredential)] = []
        for group in CredentialGroup.all {
            let values = local.filter { group.keys.contains($0.key) }
            guard !values.isEmpty else { continue }
            let item = try SyncedCredential(group: group, values: values, endpoint: endpoint)
            if let existing = try read(group, interactive: true) {
                guard existing.values == values else { throw CredentialSyncError.conflict }
            } else {
                additions.append((group, item))
            }
        }
        for (group, item) in additions {
            try write(item, to: group, insertOnly: true)
            guard try read(group, interactive: true) == item else { throw CredentialVaultError.writeNotVerified }
        }
    }

    func snapshot(interactive: Bool = true) throws -> [String: String] {
        var values: [String: String] = [:]
        for group in CredentialGroup.all {
            if let item = try read(group, interactive: interactive) {
                values.merge(item.values) { _, new in new }
            }
        }
        return values
    }
}

extension CredentialVault {
    /// Run the older local migrations before copying. Failure leaves sync
    /// disabled, so a legacy credential cannot leak on a later read.
    static func changeSyncSetting(to enabled: Bool) throws {
        guard shared.supportsSync else { throw CredentialSyncError.unavailable }
        guard enabled != shared.isSyncing else { return }
        let endpoint = FolyncSettingsStore.shared.load().baseURL
        if enabled {
            for key in MarketDataAPIKey.allCases {
                let stored = try ConfigurationManager.shared.storedAPIKey(key)
                guard try MarketDataKeyStore.shared.load(key) == stored else { throw CredentialSyncError.unavailable }
            }
            for environment in Trading212Environment.allCases {
                do {
                    _ = try Trading212CredentialStore.shared.load(environment: environment)
                } catch Trading212CredentialStoreError.missingCredentials {
                    continue
                }
            }
            _ = try FolyncCredentialStore.shared.savedServer()
        }
        try shared.setSyncEnabled(enabled, endpoint: endpoint)
    }
}
