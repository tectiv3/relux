# Building a signed build and restarting the running Relux locally

Verified 2026-12-24 on macOS 27.3.1 (26C91). The agent `bash` shell is sandboxed: it cannot read system logs via `log show` (`log: Cannot run while sandboxed`), cannot run `sudo` (EPERM), and cannot modify/delete `/Applications/Relux.app` (`rm`/`mv` → `Operation not permitted`). That sandbox also breaks `hdiutil create -srcfolder` (`hdiutil: create failed - Directory not empty`) and `diskutil image create` (`OSStatus error 1`), so `make dist` always fails at the DMG step — but only AFTER archive + export succeeded.

## Signed app without `make dist` succeeding

- All three `NOTARY_*` env vars (`NOTARY_TEAM_ID`, `NOTARY_APPLE_ID`, `NOTARY_PASSWORD`) are already set in the shell environment; no need to source anything.
- Run `make dist` (`RELUX_DIST_ONLY=1 bash scripts/deploy.sh`) in the background (`bg_run`, ~30–45 s). It archives with `Developer ID Application: KINCHAKU INC. (69223SG96S)`, exports, then fails at `hdiutil create`. Ignore the exit 2 once the log shows `==> Creating DMG`.
- The usable artifact is `build/release/export/Relux.app` (universal, hardened runtime, Developer ID signed, timestamped). Verify with:
  - `codesign --verify --strict build/release/export/Relux.app`
  - `codesign -dv --verbose=2 ...` (Authority = Developer ID Application: KINCHAKU INC.)
  - `strings -a build/release/export/Relux.app/Contents/MacOS/Relux | grep <new symbol>` to confirm the export actually contains the new code (e.g. `MTTGestureBackEnd`, `setFourFingerHorizSwipe:`).
- `make dist` NEVER publishes (publication is the default branch of `deploy.sh` without `RELUX_DIST_ONLY=1`; `RELUX_DIST_ONLY=1` skips GitHub/Homebrew). Never run bare `make release` from an agent shell — it would push to GitHub and the Homebrew tap.
- `make build` (Debug, ad-hoc signed `-`) is for compile checks only; TCC/Input Monitoring/Accessibility and the signed release identity need the Developer ID app.

## Restarting the running instance

1. `pgrep -x Relux` → note the old pid(s); `kill <pid>`, wait 1 s, `kill -9` if still alive.
2. `open -n /Users/fenrir/code/relux/build/release/export/Relux.app` — running from the export path works for local testing; same bundle id `com.relux.app`, so gestures/TCC settings apply.
3. Confirm the new binary is the one running: `pgrep -fl Relux` and `lsof -p <pid> | awk '$4=="txt" && $5=="REG" {print $NF}' | grep relux`.

## Caveats

- The installed `/Applications/Relux.app` cannot be overwritten from the sandbox; ask the user to drag the exported app over it in Finder when they want it installed.
- TCC (Input Monitoring / Accessibility) can key on the binary path; the export path differs from `/Applications` — if gestures stop working after switching to the export copy, check/re-grant the permission for the export-path app.
- Local screen capture of the whole display is disallowed on this Mac; the user is the observation channel for visible UI effects (e.g. whether a Space switch leaves ghost windows).
