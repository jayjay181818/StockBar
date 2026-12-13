# XCTest

- Add Swift test files explicitly to `Stockbar.xcodeproj/project.pbxproj`. Keep `ProjectTestTargetMembershipTests` passing.
- Use injected mocks, isolated defaults suites and temporary/in-memory Core Data stores. Never use `UserDefaults.standard` with teardown cleanup as isolation.
- Never use the system notification centre. `StockbarNotificationCenters.current` is inert under XCTest. Inject `RecordingNotificationCenter` (`NotificationCenterSeamTests.swift`) to check calls.
- Name defaults suites with `TestDefaultsSuite.makeName`; remove them with `TestDefaultsSuite.remove`. If a test replaces or removes a value and reads it back, use `InMemoryTestDefaults(suiteName:)`, not `UserDefaults(suiteName:)`: on busy CI runners, real suites have returned the replaced value. It has no registered defaults, change notifications or second instance.
- `StockbarRuntimeStorage` isolates the XCTest process. For isolation between tests, inject a store or restore changed defaults.
- Mark UI-facing tests `@MainActor`; await side effects and use controlled clocks instead of sleeps where possible.
- Test one coherent behavior with enough assertions to establish it. Follow nearby naming/Arrange-Act-Assert style without mandatory boilerplate comments. Use tolerances for floating-point comparisons.
- Run the affected class/method first with `bash script/develop.sh test StockbarTests/ClassName[/methodName]`; broaden for shared behavior changes. Tests must not contact live providers.
