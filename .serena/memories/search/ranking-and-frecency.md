# Search Ranking & Frecency

State at commit `1d9d34e` (2026-10-30). Verified by unit tests + the user's real `frecency.json` (a copy).

## Score model
- Pure ranker in `ReluxCore/Search/AppRanking.swift`; `AppSearcher` applies it with a candidate window of 50, `AppState` applies the final `prefix(maxSearchResults)`.
- Name tiers (folded with `.caseInsensitive` + `.diacriticInsensitive`): exact 1000, name prefix 900, **initials prefix 800** (`vsc` → Visual Studio Code), word prefix 700, substring 500, in-order subsequence `max(1, 300 − gaps*8)`. Tiers subtract `min(name.count, 60)`; the subsequence does not.
- App rows then add `+50` if newly detected and the usage bonus.
- Usage bonus: `min(200, 20*opens) * 0.5^((now − lastUsed)/30d)` + `300` if this app was the last pick for that folded query. The pick expires after **90 days** (inclusive boundary).
- `opens` is capped at 10 by the formula, so counts above 10 are only distinguishable by recency.
- Constants: `halfLifeDays = 30.0`, `lastPickTTLDays = 90.0`.

## Storage (`Sources/Relux/Search/FrecencyTracker.swift`)
- `usage: [identity: {opens, lastUsed}]`, `learned: [foldedQuery: {path, pickedAt}]`. App identity = app **path**; scripts/settings/translate keep their item id.
- Legacy shape (`"<4-char prefix>:<id>": {count, lastUsed}`) migrates by summing counts per id and taking `max(lastUsed)` — the real reference-date timestamps are preserved, not re-stamped. `learned` seeds empty (a 4-char prefix is not a folded query).
- Every scoring/model function takes an injected `now: Date`; only the app call site passes `Date()`. Tests depend on this — do not reintroduce `Date()` inside the model.
- Atomic writes. `learned` entries are pruned on load and before each write.

## Known gaps (deliberate)
- **No `NSWorkspace` launch observation**: only overlay selections are recorded. Launches from Dock/Finder/Spotlight teach nothing. This is the biggest remaining accuracy gap, bigger than tuning.
- Web search and calculator selections are not recorded (no stable identity).
- Whole-bonus decay means frequency is not preserved: after ~2 idle months a 139-open app scores ~50, after 6 months ~3. One open resets the multiplier to 1, so a single launch can jump an entry by several rows.
- The 90-day pick TTL is a hard cliff: stop typing a query for 91 days and the +300 vanishes abruptly.

## History worth not repeating
The model previously had no decay, `opens` was keyed by a 4-character query bucket (splitting `rem`/`remo`), truncation happened before the boost, and the write path used the untrimmed query while reads trimmed. All four are fixed; do not reintroduce them.
