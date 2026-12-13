import Foundation

/// Names and removes the throwaway `UserDefaults` suites that tests create.
///
/// A suite named by an absolute path is stored at that path, so test suites
/// live in a temporary folder instead of `~/Library/Preferences`. There,
/// macOS keeps an empty `<suite>.plist` after the domain is removed, and
/// cfprefsd can write it back after it is deleted; test runs used to leave
/// hundreds of these behind.
enum TestDefaultsSuite {
    static let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("StockbarTestDefaults-\(UUID().uuidString)", isDirectory: true)

    /// A unique suite name stored under `directory`, for example
    /// `.../StockbarTestDefaults-<UUID>/CurrencyRetry-<UUID>`.
    static func makeName(_ prefix: String) -> String {
        directory.appendingPathComponent("\(prefix)\(UUID().uuidString)").path
    }

    static func remove(_ name: String) {
        guard isTestSuite(name) else {
            assertionFailure("Refusing to remove \(name): not a suite from TestDefaultsSuite.makeName")
            return
        }
        UserDefaults.standard.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(atPath: "\(name).plist")
    }

    static func isTestSuite(_ name: String) -> Bool {
        name.hasPrefix(directory.path + "/")
    }
}

/// `UserDefaults` kept in a dictionary, so a test reads back exactly what was
/// last written. Use it, with a name from `TestDefaultsSuite.makeName`, where
/// a test replaces a value and then checks what is read: a suite named by a
/// path goes through cfprefsd, which on a busy CI runner has handed back the
/// value a test had just replaced (twice in the settings-transfer tests, once
/// in the Folync menu chart test), and never locally.
///
/// The typed getters and setters (`bool`, `string`, `data`, `set(_:forKey:)`
/// with an `Int`, and so on) go through these overrides. The suite name only
/// backs anything this class does not override, so nothing reaches the
/// standard domain. Like the real thing, it accepts only property-list values.
final class InMemoryTestDefaults: UserDefaults {
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private var writes = 0
    var writeCount: Int { lock.withLock { writes } }

    override func object(forKey defaultName: String) -> Any? {
        lock.withLock { values[defaultName] }
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        guard let value else { return removeObject(forKey: defaultName) }
        precondition(
            PropertyListSerialization.propertyList(value, isValidFor: .binary),
            "UserDefaults accepts only property-list values; \(defaultName) is \(type(of: value))"
        )
        lock.withLock {
            values[defaultName] = value
            writes += 1
        }
    }

    override func removeObject(forKey defaultName: String) {
        lock.withLock { _ = values.removeValue(forKey: defaultName) }
    }

    override func dictionaryRepresentation() -> [String: Any] {
        lock.withLock { values }
    }
}
