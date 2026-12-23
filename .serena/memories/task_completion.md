# Task Completion Checklist

## Build
- Use the Makefile: `make generate` (xcodegen) then `make build`. A bare `xcodebuild` fails on the macro plugin sandbox — see `toolchain/precommit-and-xcodebuild-gotchas.md`.

## Lint & Format
- A pre-commit hook (`.git/hooks/pre-commit`) already runs `swiftformat` + `swiftlint --fix` on staged Swift files. Manual formatting is normally unnecessary.
- **SwiftLint**: Config `.swiftlint.yml` (safety rules; style delegated to SwiftFormat). Baseline `.swiftlint.baseline` (60 pre-existing violations quarantined) — use `swiftlint lint --baseline .swiftlint.baseline --quiet` to see only new violations.
- **SwiftFormat**: There is **no** `.swiftformat` config file in the repo (an earlier version of this memory claimed one existed — it does not; a bare `swiftformat .` applies defaults and reformats unrelated files). If run manually, scope it to changed files with explicit flags: `swiftformat --indent 4 --maxwidth 120 --importgrouping alpha <paths>`.
- Swift version: `.swift-version` (6.1).
- Verify localized strings keys if UI text changes (en/ja).

## IMPORTANT
- Always run this workflow before declaring a task complete. Never skip any step.
