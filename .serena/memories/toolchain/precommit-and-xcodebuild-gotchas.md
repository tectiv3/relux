# Build & Pre-Commit Hook Gotchas

Defects/gaps encountered while building Relux on the current toolchain (Xcode 27 / Swift 6).

## 1. Plain `xcodebuild` fails without the sandbox flag

`xcodebuild -project Relux.xcodeproj -scheme Relux -destination 'platform=macOS'` fails while compiling `KeyboardShortcuts`:

```
error: external macro implementation type 'SwiftUIMacros.StateMacro' could not be found for macro 'State()';
'/Applications/Xcode.app/.../swift-plugin-server' produced malformed response
```

Cause: the macro plugin sandbox. Fix: use the Makefile targets, which supply the flags:

```bash
make generate   # xcodegen generate
make build      # adds -skipPackageValidation? no: -skipPackageUpdates -skipMacroValidation + OTHER_SWIFT_FLAGS='$(inherited) -Xfrontend -disable-sandbox'
```

`scripts/deploy.sh`'s `xcodebuild archive` originally lacked them and failed with `PreviewsMacros.SwiftUIView could not be found` (18 errors). Fixed in `7325b8a`: the archive step now passes the same flags.

## 2. Pre-commit hook's `swiftlint --fix` can break the build

`.git/hooks/pre-commit` runs `swiftformat` + `swiftlint lint --fix` on staged Swift files and re-adds them (blocks only on remaining swiftlint **errors**). The `redundantSelf` fix strips explicit `self.` from escaping autoclosures. `os.Logger.error(_:)` takes its message as an autoclosure, so

```swift
log.error("Failed on device \(deviceID)")   // self. stripped -> build breaks
```

fails under Swift 6 with `reference to property 'deviceID' in closure requires explicit use of 'self'`. Workaround: bind a local before logging (`let device = deviceID; log.error("...\(device)")`).

## 3. Always rebuild the committed (post-hook) state

The hook mutates staged files, so the committed tree can differ from what was built. Verify with `make build` **after** the commit, on the committed tree.

## 4. New files require `xcodegen generate`

`Relux.xcodeproj` is gitignored and references sources explicitly. New files under `Sources/Relux/` do not compile until `make generate` runs. A stale project builds green while silently omitting the new code.

## 5. Only one process may run `xcodegen generate` + `xcodebuild` at a time

Two concurrent runs corrupt `Relux.xcodeproj` / fight over DerivedData. When several agents work in one tree, serialise with a `mkdir` lock:

```bash
LOCK=/tmp/relux-build.lock
for i in $(seq 1 240); do mkdir "$LOCK" 2>/dev/null && break; sleep 5; done
... build / test ...
rmdir "$LOCK"
```

Related, learned the hard way: never `git stash` another agent's in-flight work to get a clean build. Use `git worktree add` for an isolated build instead.

## 6. Unit tests never run through `xcodebuild test` on this box

The test runner dies with `Pseudo Terminal Setup Error ... Operation not permitted` (no free ptys). Build and run the bundle directly:

```bash
xcodebuild -project Relux.xcodeproj -scheme Relux -destination 'platform=macOS' build-for-testing \
  -skipPackageUpdates -skipMacroValidation OTHER_SWIFT_FLAGS='$(inherited) -Xfrontend -disable-sandbox'
DD=$(xcodebuild -project Relux.xcodeproj -scheme Relux -configuration Debug -showBuildSettings 2>/dev/null | awk -F'= ' '/ BUILT_PRODUCTS_DIR/{print $2; exit}')
xcrun xctest "$DD/ReluxTests.xctest"
```

## 7. A framework target breaks Developer ID export unless `SKIP_INSTALL: "YES"`

`make release` failed in `exportArchive` with a plist-shaped error that is actually about the archive:

```
error: exportArchive exportOptionsPlist error for key "method" expected one {} but found developer-id
```

`{}` is the **empty set of allowed distribution methods**, not a dictionary. Cause: without `SKIP_INSTALL`, `xcodebuild archive` installs `ReluxCore.framework` as a second root product and then writes no `ApplicationProperties` into the archive's `Info.plist`, so IDEDistribution offers no distribution method at all. Fix: `SKIP_INSTALL: "YES"` on the framework target (`7325b8a`). Diagnose via the archive's `Info.plist` (`.xcdistributionlogs` / `IDEDistribution.verbose.log`), not by editing the exportOptions plist — hand-adding `ApplicationProperties` does not help because the archive then has two root items.

