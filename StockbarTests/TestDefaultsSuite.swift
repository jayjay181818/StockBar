import Foundation
import XCTest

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

extension XCTestCase {
    /// Lets queued work run until `condition` holds; fails after `timeout`.
    ///
    /// The limit is a time, not a number of `Task.yield()` calls. On a busy CI
    /// runner a count ran out before the work had its turn, and a correct test
    /// failed (2026-12-14). The limit is only reached when the test fails, so
    /// it can be generous.
    @nonobjc func settle(
        _ condition: () async -> Bool, timeout: Duration = .seconds(10),
        isolation: isolated (any Actor)? = #isolation, file: StaticString = #filePath, line: UInt = #line
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var turns = 0
        while await !condition() {
            guard clock.now < deadline else {
                return XCTFail("The condition did not hold within \(timeout)", file: file, line: line)
            }
            turns += 1
            if turns < 100 { await Task.yield() } else { try? await Task.sleep(for: .milliseconds(1)) }
        }
    }

    /// Gives stray work plenty of turns to run, before checking that none did.
    @MainActor
    func drain() async {
        for _ in 0..<200 { await Task.yield() }
    }
}
