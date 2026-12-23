# Clipboard Retention & Search

State at `c8d792e` (2026-10-31). Row-rate numbers measured on a copy of the live DB.

## Retention
- Setting `clipboardRetentionMonths` (persisted as 6 on the author's machine; code default 3 in `SettingsStore`).
- `AppState.setup()` computes the cutoff with `Calendar.current.date(byAdding: .month, value: -n, to: Date())` and calls `ClipboardStore.deleteExpired(before:)`.
- Expiry predicate: `MAX(COALESCE(created_at,0), COALESCE(updated_at,0)) < ? AND pinned_at IS NULL`. It used to key on `created_at` alone, which deleted re-copied entries 6 months after *first sighting*; changed in `3526b9c`.
- PNG unlink runs before the DELETE, outside a transaction (deliberate, unchanged).
- Retention is **time**-based, not row-count based. The table runs well past the 500-row page (`fetchAll(limit: 500)` ≈ 9.7 days at 51.1 rows/day), which is why the page filter alone could not cover the window and why dropping FTS would shrink the searchable horizon again.

## Schema
- `user_version` 4. External-content FTS5 `clipboard_fts` over `clipboard_history`, columns `text_content` + `source_name` + `label` (v4 added the `label` column and rebuilt the index), `content_rowid='id'`, `tokenize='trigram remove_diacritics 1'`.
- Migration v2→v3 drops the v2 table and its three triggers and rebuilds inside the version's transaction, ending with `'rebuild'`. `CREATE VIRTUAL TABLE` failure is rethrown with the tokenizer named; `migrate(_:ftsTokenizer:)` exists so the "SQLite without trigram" failure path is testable with a fake tokenizer name.
- Triggers: `ai`, `ad`, and `au` **narrowed to `AFTER UPDATE OF` the indexed columns**, so `bumpTimestamp` and `pin` no longer re-tokenize the document.
- Trigram needs SQLite ≥ 3.34; the system library here is 3.54.

## Query path
- `ClipboardStore.search(matching:type:limit:)`: `MATCH` over `{text_content source_name label}`, each term quoted with `"` doubled, joined by AND. **No `*`** — trigram has no prefix operator.
- Any term under 3 characters (or containing NUL) returns `nil` → caller falls back to the 500-row page filter. Short terms are not dropped partially; falling back whole is deliberate.
- `nil` means "could not answer"; `[]` means "no match". Do not collapse them — that conflation was bug C1 in `_code-review.md`.
- **Ordering: `pinned?0:1, pinned_at, updated_at DESC, id DESC`, the same as the unfiltered page. `bm25` is deliberately gone.** Relevance order interleaved dates, and the panel groups by day, so sections got duplicate `ForEach` ids and SwiftUI mislaid rows / painted stale selections. `MATCH` is a filter only.
- Empty query still uses the page path.

## Semantics
- Substring matching now, not fuzzy subsequence. `rdp` → "remote desktop" does **not** match in clipboard search (it does in app search). Trigram does match mid-word (`esktop`) and sub-word CJK (`語のテ`).
- Images and other text-less entries have no indexed content, so a text query under the Images filter legitimately returns nothing. `ClipboardEmptyState` says "Images have no text to search" rather than "No images in history".

## List grouping
- `ClipboardListModel.sections(for:calendar:)` is `nonisolated static` and testable; `SectionID` is `.pinned` or `.day(Date)` (`startOfDay`), never the formatted label. Grouping sorts days descending, so a non-chronological input still produces one heading per day.
- Selection is re-anchored on the previously selected entry id in `recomputeFilteredEntries` and clamped, so no index outlives a shortened list. `selectionOrigin` distinguishes arrow-key moves (animated scroll) from typing (no animation).

## Test-suite timing
- Suite runs ~6 s. The 104 s outlier seen once was `LogCapture.waitForError` (`Tests/ReluxTests/LogCapture.swift:31`), a 50 ms `OSLogStore` poll with a 2 s cap, which degenerates when log reads are slow. `TranslateStoreTests` and `ClipboardStoreTests` "logs the cause when the table is missing" dominate normal runtime (~4.7 s of 6 s).
- Pinned is always the first section, filtered or not: the selection is an index into the store order, so drawn order must equal it.
- Row ids are `ClipboardRowID` (section + entry). Entry id alone leaves stale rows when pinning moves one between sections.

## Testing notes
- Tests that write images fail in the agent sandbox (`Application Support/Relux` is not writable). Run them with `CFFIXED_USER_HOME=<temp dir> xcrun xctest <bundle>`. Use the bundle in DerivedData; `build/Debug` holds a stale one.
- For live checks on another Mac: `CFFIXED_USER_HOME` isolates the database but not preferences, so also change the bundle id and re-sign ad hoc.
