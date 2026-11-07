# Tabs, Targets & Extension Architecture

Verified 2026-10-30 against the tree (three targets: `Relux`, `ReluxCore`, `ReluxTests`). The previous version of this note was wrong on two points, corrected below.

## Targets (`project.yml` is the only source of truth)
- `Relux` — application, `Sources/Relux`, deps: `KeyboardShortcuts` SPM package + `ReluxCore`.
- `ReluxCore` — framework, `com.relux.core`, `Sources/ReluxCore`: only pure, SwiftUI/SQLite-free code. As of this writing exactly 5 files: `Search/SearchItem.swift`, `Search/FuzzyMatch.swift`, `Search/ResultGrouping.swift`, `Util/Formatting.swift`, `JWT/JWTParser.swift`. Needs `DYLIB_INSTALL_NAME_BASE: @rpath` — XcodeGen does not emit Xcode's framework default, so the install name otherwise becomes `/Library/Frameworks/...` and loading fails.
- `ReluxTests` — `bundle.unit-test`, `com.relux.tests`, no `TEST_HOST`: runs host-free against `ReluxCore`, never launches the app. 41 tests / 4 suites, listed in the shared `Relux` scheme's `test.targets`.
- `Package.swift` was deleted (dead second build definition that could not link the ObjC sources). Do not recreate it.
- Debug-only `ONLY_ACTIVE_ARCH: "YES"`: SPM builds `KeyboardShortcuts` for the active arch only, so a universal Debug build cannot resolve its x86_64 module.

## Tabs
- Tabs exist only in `Sources/Relux/UI/SettingsView.swift` (`TabView` with `.tabItem`). The search panel has no tabs; results are grouped by kind.
- Panel modes are `PanelMode` (`.search`, `.clipboard`, `.translate`) on `AppState`; `AppDelegate.toggleClipboardHistory()` routes on it.

## Extension system — what actually exists
There is **no plugin protocol**. `grep -rn "\bprotocol " Sources` returns zero Swift declarations (the only hits are ObjC in `SpaceSwitch.m`). An "extension" is a string id + a closure: `ExtensionRegistry` holds `id/name/icon/isEnabled`, and five extensions are registered inline in `AppState.setup()` (`AppState.swift:70-81`). Enablement persists in UserDefaults under `extension.<id>.enabled`.
`Sources/Relux/Extensions/ExtensionProtocol.swift` was deleted; the `SearchItem`/`SearchItemKind` types moved to `ReluxCore/Search/SearchItem.swift` (app files `import ReluxCore`).

## Consequences worth remembering
- Adding pure logic: put it in `ReluxCore` and cover it in `Tests/ReluxTests`; anything touching AppKit/SwiftUI/SQLite stays in `Relux` and cannot be host-free tested.
- `fetchAll` on `ClipboardStore` selects literal `NULL` for `raw_data` (lazy by design) — the earlier claim that the 500-row fetch moves BLOBs on the main thread was false.
