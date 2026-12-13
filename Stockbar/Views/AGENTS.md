# Views

- `StockbarMainView` is the live sidebar/window; settings use `StockbarSettingsView`. Do not reintroduce a separate preferences popout.
- `StockbarMainSection.sidebarGroups` is the one list behind the sidebar, the View menu and the ⌘1–⌘9 shortcuts. Change pages there only, and never write into tests or documents how many entries it has.
- Keep UI state on `@MainActor`; route fetching through `DataModel` or services and calculations through Services/Analytics.
- SwiftUI views are value types: do not mechanically add `[weak self]`. Manage task cancellation and reference-type subscription lifetimes deliberately.
- Take every surface (cards, insets, pills, notices, in-page switches, settings rows) from `StockbarDesign.swift`, which handles light and dark, Increase Contrast and Reduce Transparency; `checks` fails on a raw system colour or material used for a surface elsewhere. Otherwise follow native styling and semantic colors. Verify affected UI through its real surface when practical, using isolated acceptance for data-sensitive changes.
- Glass effects off takes the Reduce Transparency path (`StockbarSurfaceAccessibility.resolved`). Apply `stockbarGlassEffectsSetting()` only at the main window root.
- Keep settings in `StockbarRuntimeStorage.userDefaults` or an injected store; a second `UserDefaults(suiteName:)` for one suite misses dotted-key changes.
- Reminders asks for notification permission only when a switch is turned on or "Allow Notifications…" is pressed.
