# Dock Wakelock Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Keep the Pixel's screen awake while 6-7 is docked (landscape), so a docked robot's face stays lit and — since WS20 — it keeps listening for its name.

**Architecture:** A pure predicate `shouldKeepScreenAwake({required Orientation orientation})` decides; a single `_syncWakelock()` in `_Home67State` is the only caller of `WakelockPlus.enable()/disable()`. Sync is driven from `didChangeMetrics()` (rotation) and `didChangeDependencies()` (startup), never from `build()`.

**Tech Stack:** Flutter, `wakelock_plus` (Android `FLAG_KEEP_SCREEN_ON`), `flutter_test`.

## Global Constraints

- Branch `ws21-dock-wakelock` is stacked on `ws20-wake-word-screen-on`. PR #7 must merge before this targets `main`.
- "Docked" means `Orientation.landscape`. No charging or dock-hardware detection.
- Do NOT call the wakelock from `build()` — that method must stay side-effect free.
- `_syncWakelock()` must be the only caller of `WakelockPlus.enable()/disable()`.
- Wakelock failures must never break the app: fire-and-forget with `catchError` + `debugPrint`.
- Follow the repo's seam pattern — the pure decision is unit-tested; the platform channel is not.
- Do not hold the wakelock through a portrait conversation (explicit non-goal).
- Run `flutter test` and `flutter analyze` before each commit; `analyze` has 13 pre-existing issues, so compare against that baseline rather than expecting zero.

---

### Task 1: The `shouldKeepScreenAwake` predicate

**Files:**
- Modify: `lib/wake_word.dart` — NO. Create the predicate in its own file: `lib/screen_wake.dart`
- Create: `lib/screen_wake.dart`
- Test: `test/screen_wake_test.dart`

**Interfaces:**
- Consumes: nothing.
- Produces: `bool shouldKeepScreenAwake({required Orientation orientation})` from `package:robot67/screen_wake.dart`. Task 2 calls this.

Rationale for a new file rather than adding to `main.dart`: `main.dart` is already ~900 lines and is the integration seam. A pure rule with its own test file belongs beside `speech.dart` and `stt_turn.dart`, which follow exactly this shape.

- [ ] **Step 1: Write the failing test**

Create `test/screen_wake_test.dart`:

```dart
import 'package:flutter/widgets.dart' show Orientation;
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/screen_wake.dart';

void main() {
  // 6-7's dock holds the phone in landscape — main.dart's build() already
  // treats landscape as "docked" and gives it the full-screen face. Keeping
  // that rule in one pure function means the dock definition is testable
  // without a platform channel, the same reason shouldWakeWordListen exists.
  group('shouldKeepScreenAwake', () {
    test('keeps the screen awake in landscape, because that is docked', () {
      expect(shouldKeepScreenAwake(orientation: Orientation.landscape), isTrue);
    });

    test('lets the screen time out normally in portrait', () {
      expect(
        shouldKeepScreenAwake(orientation: Orientation.portrait),
        isFalse,
        reason:
            'handheld portrait use must keep normal Android timeout '
            'behaviour — only a dock earns a wakelock',
      );
    });
  });
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/screen_wake_test.dart`
Expected: FAIL — `Error: Method not found: 'shouldKeepScreenAwake'` (and `screen_wake.dart` does not exist).

- [ ] **Step 3: Write minimal implementation**

Create `lib/screen_wake.dart`:

```dart
import 'package:flutter/widgets.dart' show Orientation;

/// Whether the screen should be held awake right now.
///
/// "Docked" means landscape. That is not a new convention: `main.dart`'s
/// `build()` already gives landscape the full-screen face under the comment
/// "Landscape (docked)", and `main()` locks orientation to portraitUp,
/// landscapeLeft and landscapeRight.
///
/// This matters more than keeping the face lit. Since WS20 the wake-word
/// detector runs only while the app is `AppLifecycleState.resumed`, so a
/// screen timeout also stops 6-7 answering to its name — keeping a docked
/// robot awake is what keeps it listening.
///
/// Kept as a pure function so the dock rule is unit-testable without a
/// platform channel, the same seam pattern as [shouldWakeWordListen].
bool shouldKeepScreenAwake({required Orientation orientation}) {
  return orientation == Orientation.landscape;
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `flutter test test/screen_wake_test.dart`
Expected: PASS, 2 tests.

- [ ] **Step 5: Run the full suite and analyzer**

Run: `flutter test` — expected: 149 passing (147 from WS20 + 2 new).
Run: `flutter analyze` — expected: 13 issues, all pre-existing. No new ones.

- [ ] **Step 6: Commit**

```bash
git add lib/screen_wake.dart test/screen_wake_test.dart
git commit -m "feat(ws21): add shouldKeepScreenAwake predicate

Docked means landscape, reusing the convention main.dart's build() already
uses. Pure function so the rule is testable without a platform channel."
```

---

### Task 2: Add the dependency and wire the wakelock

**Files:**
- Modify: `pubspec.yaml` — add `wakelock_plus` to `dependencies:` after `path_provider: ^2.1.0`
- Modify: `lib/main.dart` — import, `_syncWakelock()`, `didChangeMetrics()`, `didChangeDependencies()`
- Test: none new. This task is the platform-channel half and is verified on device in Task 3.

**Interfaces:**
- Consumes: `shouldKeepScreenAwake({required Orientation orientation})` from `package:robot67/screen_wake.dart` (Task 1).
- Produces: `void _syncWakelock()` on `_Home67State` — private, no later task calls it.

- [ ] **Step 1: Add the dependency**

Run: `flutter pub add wakelock_plus`

Verify `pubspec.yaml` gained a `wakelock_plus:` line under `dependencies:`. If the command is unavailable offline, add the line by hand and run `flutter pub get`.

- [ ] **Step 2: Add the imports**

In `lib/main.dart`, alongside the existing local imports (`import 'wake_word.dart';` is at line 13):

```dart
import 'screen_wake.dart';
```

And with the package imports:

```dart
import 'package:wakelock_plus/wakelock_plus.dart';
```

- [ ] **Step 3: Add `_syncWakelock()` to `_Home67State`**

Place it directly after the existing `_syncWakeWord()` method so the two sync
methods sit together:

```dart
  /// Brings the screen wakelock in line with whether 6-7 is docked. The only
  /// caller of enable/disable, so the orientation and the flag cannot drift
  /// apart — the same single-decision-point pattern as [_syncWakeWord].
  ///
  /// Deliberately not called from `build()`: that method must stay free of
  /// side effects and runs far more often than the orientation changes.
  void _syncWakelock() {
    if (!mounted) return;
    final awake = shouldKeepScreenAwake(
      orientation: MediaQuery.of(context).orientation,
    );
    // Fire-and-forget: a wakelock that fails to apply must never break the
    // app. Worst case the screen times out exactly as it does today.
    unawaited(
      (awake ? WakelockPlus.enable() : WakelockPlus.disable()).catchError(
        (Object e) => debugPrint('[Wakelock] sync to $awake failed: $e'),
      ),
    );
  }
```

Note: `unawaited` is already available — `lib/main.dart` imports `dart:async` at line 1 and already uses `unawaited(...)` for the journal barge-in call.

- [ ] **Step 4: Call it on rotation and at startup**

Add both overrides to `_Home67State`, next to the existing
`didChangeAppLifecycleState` (line ~248):

```dart
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Initial orientation at startup, and any MediaQuery change.
    _syncWakelock();
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    // Fires on rotation — the dock going in or out of landscape.
    _syncWakelock();
  }
```

- [ ] **Step 5: Verify it compiles and nothing regressed**

Run: `flutter analyze`
Expected: 13 issues, all pre-existing. If a new `unused_import` or
`undefined_identifier` appears, fix it before continuing.

Run: `flutter test`
Expected: 149 passing.

- [ ] **Step 6: Commit**

```bash
git add pubspec.yaml pubspec.lock lib/main.dart
git commit -m "feat(ws21): hold a wakelock while docked in landscape

_syncWakelock() is the only caller of enable/disable, driven from
didChangeMetrics (rotation) and didChangeDependencies (startup) — never
from build(), which must stay side-effect free."
```

---

### Task 3: Verify on the Pixel

**Files:** none modified. This task is verification only.

**Interfaces:**
- Consumes: the installed debug APK from this branch.
- Produces: evidence for the PR body.

**Read this before starting.** The Pixel is shared with other concurrent Claude
sessions that `adb install` over each other. This invalidated ~20 minutes of
WS20 testing when 128 inference errors were wrongly attributed to the branch
under test. Before trusting any capture:

- Confirm the PID is stable across the whole capture. A changed PID means
  somebody reinstalled mid-run.
- Confirm a log line unique to this build is present.
- Re-install this branch's APK immediately before the run.

The device also re-locks whenever it sleeps, and 6-7 cannot listen behind the
keyguard by design. Unlock it before starting — and note that a successful
wakelock is exactly what stops it re-locking.

- [ ] **Step 1: Build and install**

```bash
flutter build apk --debug --dart-define-from-file=dart_defines.env
adb install -r build/app/outputs/flutter-apk/app-debug.apk
```

`dart_defines.env` is gitignored and does not exist in a fresh worktree. Copy it
from the main checkout first:

```bash
cp C:/Users/joshu/projects/robot67/dart_defines.env ./dart_defines.env
```

- [ ] **Step 2: Confirm the screen stays on while docked**

Rotate the device to landscape (or `adb shell settings put system user_rotation 1`),
then:

```bash
adb shell dumpsys power | grep -iE "mWakefulness=|Display Power"
```

Expected: `mWakefulness=Awake` and the display state ON, holding past the
normal screen timeout. Confirm the app holds the flag:

```bash
adb shell dumpsys window | grep -i "KEEP_SCREEN_ON"
```

Expected: the flag present on the robot67 window.

- [ ] **Step 3: Confirm portrait still times out**

Rotate to portrait. Re-run the `dumpsys window` check above and confirm
`KEEP_SCREEN_ON` is gone, then confirm the screen sleeps on the normal timeout.

- [ ] **Step 4: Confirm the wake word stays live while docked**

With the device docked in landscape, capture:

```bash
adb logcat -c
timeout 25 adb logcat -s flutter:V > /tmp/ws21-dock.log
grep -E "WakeWord|rec (start|stop)" /tmp/ws21-dock.log
```

Expected: no `AppLifecycleState.paused` transition, and no wake-word stop,
across the whole window — because the screen never sleeps, the app never
leaves `resumed`. Cross-check with:

```bash
adb shell dumpsys audio | grep -E "rec (start|stop|release).*joshlb" | tail -5
```

Expected: an open, `not silenced` recording session that is not stopped.

- [ ] **Step 5: Record the results and open the PR**

Write the observed output into the PR body — actual values, not "verified".
State plainly anything that could not be confirmed.

```bash
git push -u origin ws21-dock-wakelock
```

Open the PR with `--base ws20-wake-word-screen-on` while PR #7 is open; retarget
to `main` once #7 merges. Use `gh` from WSL with `--body-file` (not a heredoc),
run from the main repo directory, not a worktree.

---

## Self-Review

**Spec coverage:**

| Spec section | Task |
|---|---|
| `shouldKeepScreenAwake` predicate | Task 1 |
| Definition of docked = landscape | Task 1 (implementation + test) |
| `wakelock_plus` mechanism | Task 2, Step 1 |
| `_syncWakelock()` single caller | Task 2, Step 3 |
| `didChangeMetrics` + `didChangeDependencies`, never `build()` | Task 2, Step 4 |
| Error handling / fire-and-forget | Task 2, Step 3 |
| Unit tests for the predicate | Task 1, Steps 1–4 |
| On-device verification (4 steps) | Task 3, Steps 2–4 |
| Shared-Pixel warning | Task 3 preamble |
| Non-goals | Global Constraints |

No gaps.

**Placeholder scan:** none — every code step carries real code.

**Type consistency:** `shouldKeepScreenAwake({required Orientation orientation}) -> bool` is defined in Task 1 and consumed with that exact signature in Task 2, Step 3. `Orientation` comes from `package:flutter/widgets.dart` in both.
