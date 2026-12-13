#!/bin/bash
set -euo pipefail
command -v rg >/dev/null 2>&1 || { echo "ripgrep (rg) is required: brew install ripgrep" >&2; exit 1; }

# Enforces invariants that CLAUDE.md states but that were previously only
# convention. Each of these had at least one real violation in the codebase;
# a written rule that nothing checks does not stay true.

status=0

fail() {
  echo "❌ $1"
  status=1
}

# 1. Logging must go through Logger (which applies LogRedactor). Bare print()
#    bypasses redaction and writes to the unified log in release builds.
print_calls="$(
  rg -n '(^|[^A-Za-z0-9_.])print\(' Stockbar -g '*.swift' \
    -g '!Stockbar/Utilities/Logger.swift' || true
)"
if [[ -n "$print_calls" ]]; then
  fail "print() found in app code; use await Logger.shared.debug/info/warning/error instead:"
  echo "$print_calls"
fi

# 2. Core Data writes belong on background contexts, not viewContext.
view_context_writes="$(
  rg -n 'save\(context: viewContext\)|viewContext\.save\(\)|viewContext\.delete\(' Stockbar -g '*.swift' \
    -g '!Stockbar/Data/CoreData/CoreDataStack.swift' || true
)"
if [[ -n "$view_context_writes" ]]; then
  fail "Core Data write on viewContext; use a background context:"
  echo "$view_context_writes"
fi

# 3. Every file that performs live network I/O must gate on the provider access
#    policy, so acceptance runs (STOCKBAR_DISABLE_LIVE_PROVIDERS=1) stay offline.
network_files="$(
  rg -l 'session\.data\(|URLSession\.shared\.dataTask|session\.dataTask' Stockbar -g '*.swift' || true
)"
for file in $network_files; do
  if ! rg -q 'authorize\(\.' "$file"; then
    fail "Live network call without StockbarProviderAccessPolicy.authorize: $file"
  fi
done

# 4. Internal agent documentation must not ship inside the app bundle.
if ! rg -q 'PBXFileSystemSynchronizedBuildFileExceptionSet' Stockbar.xcodeproj/project.pbxproj; then
  fail "Markdown exclusion missing from project.pbxproj; internal docs would ship in the app bundle"
fi

# 5. Stale Python bytecode must not sit in the resource folder, because the
#    folder-synced build copies whatever is there into the bundle.
if [[ -d "Stockbar/Resources/__pycache__" ]] || compgen -G "Stockbar/Resources/*.pyc" >/dev/null; then
  fail "Python bytecode present in Stockbar/Resources; it would be copied into the app bundle"
fi

# 6. App defaults go through StockbarRuntimeStorage so acceptance runs stay
#    isolated. @AppStorage without store: silently uses UserDefaults.standard.
unscoped_app_storage="$(
  rg -n '@AppStorage\(' Stockbar -g '*.swift' | rg -v 'store: StockbarRuntimeStorage\.userDefaults' || true
)"
if [[ -n "$unscoped_app_storage" ]]; then
  fail "@AppStorage without store: StockbarRuntimeStorage.userDefaults:"
  echo "$unscoped_app_storage"
fi

# 7. Dictionary(uniqueKeysWithValues:) traps on a repeated key. Keys built from
#    holdings or provider data can repeat, so use Dictionary(firstValuesFor:).
trapping_dictionaries="$(
  rg -n 'Dictionary\(uniqueKeysWithValues:' Stockbar -g '*.swift' || true
)"
if [[ -n "$trapping_dictionaries" ]]; then
  fail "Dictionary(uniqueKeysWithValues:) traps on duplicate keys; use Dictionary(firstValuesFor:):"
  echo "$trapping_dictionaries"
fi

# 8. Test files are not picked up automatically. One that is not in the test
#    target compiles nowhere and its tests silently never run.
for test_file in StockbarTests/*.swift; do
  name="$(basename "$test_file")"
  if ! rg -q -F "$name in Sources" Stockbar.xcodeproj/project.pbxproj; then
    fail "$test_file is not a member of the StockbarTests target; its tests would never run"
  fi
done

# 9. Figures roll through stockbarRollingDigits(), which Settings → Advanced →
#    Memory can turn off. The transition written anywhere else ignores it.
direct_rolling_digits="$(
  rg -n 'contentTransition\(\.numericText' Stockbar -g '*.swift' \
    | rg -v '^Stockbar/Views/StockbarDesign\.swift:[0-9]+: +content\.contentTransition' || true
)"
if [[ -n "$direct_rolling_digits" ]]; then
  fail "contentTransition(.numericText()) used directly; use stockbarRollingDigits():"
  echo "$direct_rolling_digits"
fi

# 10. Surfaces (cards, panels, pills, notices, rows, callouts) come from
#     Stockbar/Views/StockbarDesign.swift, which honours light and dark mode,
#     Increase Contrast and Reduce Transparency. A view that fills a surface
#     from a raw system colour or material bypasses all of that. A line that is
#     not a surface, or must keep its colour, ends with the comment
#     "// stockbar-surface-allow: <reason>".
raw_surface_pattern='Color\.gray\.opacity|(control|window|text|underPage)BackgroundColor|\b(ultraThin|thin|regular|thick|ultraThick|bar)Material\b|StockbarPalette\.(panelFill|subtleFill|faintFill|sheetHeaderFill)\b|\.background\([^{]*\.opacity\(|\.background\(\s*Color\.[A-Za-z]+\s*[,)]'
raw_surfaces="$(
  rg -n "$raw_surface_pattern" Stockbar -g '*.swift' -g '!Stockbar/Views/StockbarDesign.swift' \
    | rg -v '// stockbar-surface-allow: \S' || true
)"
if [[ -n "$raw_surfaces" ]]; then
  fail "Surface drawn from a raw colour or material; use stockbarCard(), stockbarSurface(_:) or a component in StockbarDesign.swift:"
  echo "$raw_surfaces"
fi

# 11. The system notification centre is reached only through
#     Stockbar/Utilities/StockbarNotificationCenter.swift, whose inert centre
#     is used under XCTest and in acceptance copies. Tests run inside the app on
#     a real Mac, so a test that reached the system centre could put a real
#     permission prompt or notification on the screen.
direct_notification_centers="$(
  rg -n 'UNUserNotificationCenter' Stockbar StockbarTests -g '*.swift' \
    -g '!Stockbar/Utilities/StockbarNotificationCenter.swift' || true
)"
if [[ -n "$direct_notification_centers" ]]; then
  fail "UNUserNotificationCenter named outside Stockbar/Utilities/StockbarNotificationCenter.swift; use StockbarNotificationCentering:"
  echo "$direct_notification_centers"
fi

if [[ "$status" -eq 0 ]]; then
  echo "Invariant validation passed"
fi
exit "$status"
