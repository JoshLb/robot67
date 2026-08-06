# WS21 — Keep the screen awake while docked

**Date:** 2026-08-06
**Status:** Design approved, pending implementation
**Depends on:** WS20 (`ws20-wake-word-screen-on`, PR #7) — must merge first

## Problem

A docked 6-7 goes to sleep. The Pixel's normal screen timeout fires, the app
leaves the foreground, and the robot's face disappears until someone touches it.

Since WS20, this also silences the robot. The wake-word detector listens only
while `AppLifecycleState.resumed`, so a screen timeout stops it. That was the
correct fix — the app declares no foreground service, so Android revokes mic
access when 6-7 leaves the foreground regardless of what the app believes — but
it means a docked robot stops answering to its name after the timeout.

Confirmed on device 2026-08-06: the Pixel re-locked every time it slept during
WS20 testing, and 6-7 cannot listen behind the keyguard by design.

## Definition of "docked"

**Docked means landscape orientation.** This is not a new convention. The app
already treats landscape as docked — `lib/main.dart`'s `build()` gives landscape
a full-screen face under the comment "Landscape (docked)", and `main()` locks
orientation to `portraitUp`, `landscapeLeft`, `landscapeRight`.

Considered and rejected:

- **Charging state.** More literally "docked", but needs a new dependency
  (`battery_plus`) and a charging listener, and would keep the screen lit in
  portrait while a kid charges the phone in their room.
- **Landscape AND charging.** Strictest, but two signals to track and twice the
  ways to end up mysteriously asleep with no obvious cause.
- **Always while foreground.** Simplest, but flattens the battery whenever the
  app is left open off-dock.

The accepted cost: holding the phone in landscape also keeps it awake. For a
device whose job is to sit in a dock, that is the right trade.

## Design

### The predicate

A pure function, in the same seam pattern as `shouldWakeWordListen`:

```dart
bool shouldKeepScreenAwake({required Orientation orientation}) =>
    orientation == Orientation.landscape;
```

Trivial today. It exists as a named function because it is the single home for
"what counts as docked" — the rule most likely to grow conditions later — and
because it makes that rule unit-testable without a platform channel. This is the
same reason `WakeWordPipelineState` and `ClassifierSpec.fromInputInfo` are split
out: the concrete I/O around them cannot be tested, so the decision is separated
from the doing.

### Mechanism

`wakelock_plus`. On Android it sets the window's `FLAG_KEEP_SCREEN_ON`.

Because that is a *window* flag rather than a system wakelock, Android drops it
automatically whenever 6-7 is not the visible window. No lifecycle handling is
needed to release it on background, and it composes with WS20 without
interacting: WS20 governs the microphone, WS21 governs the screen, and both
independently stop mattering when the app is not in front.

Rejected: a custom platform channel setting the flag directly (new Kotlin plus a
method channel to maintain for behaviour a maintained package already provides),
and manifest `android:keepScreenOn` (cannot be conditional, so portrait would
never sleep either).

### Where it is called

`_Home67State` is already a `WidgetsBindingObserver` as of WS20. The sync runs
from:

- `didChangeMetrics()` — fires on rotation.
- `didChangeDependencies()` — once, for the orientation at startup.

Explicitly **not** from `build()`. That method must stay free of side effects,
and it runs far more often than the orientation actually changes.

A single `_syncWakelock()` method is the only caller of enable/disable, matching
the `_syncWakeWord()` pattern from WS20 — one place decides, so the orientation
and the flag cannot drift apart.

### Error handling

`WakelockPlus.enable()` returns a `Future` that can reject on an unsupported
platform. Calls are fire-and-forget with a `catchError` that logs via
`debugPrint`. A failed wakelock must never break the app; the screen simply
times out as it does today.

## Testing

Unit tests for `shouldKeepScreenAwake`, written test-first: landscape enables,
portrait does not.

The `WakelockPlus` call is a platform channel and will not be unit-covered —
the same acknowledged limit as `WakeWordDetector`, which `test/wake_word_test.dart`
already documents. It is verified on device instead.

On-device verification:

1. Dock (landscape) and confirm the screen does not sleep past the timeout.
2. Confirm via `adb shell dumpsys power | grep -i screen` that the screen stays on.
3. Rotate to portrait and confirm the screen resumes timing out normally.
4. Confirm the wake word still answers while docked — the WS20 detector should
   stay started, since the app never leaves `resumed`.

**Beware:** the Pixel is shared with other concurrent Claude sessions that
`adb install` over each other. Fingerprint the running build (stable PID across
the capture, plus a log line unique to this build) before trusting any capture.
This invalidated ~20 minutes of WS20 testing.

## Non-goals

- **Holding the wakelock through a conversation in portrait.** Handheld portrait
  use keeps normal Android timeout behaviour. The screen can therefore sleep
  mid-reply if nobody is touching it. That is a real gap, but it is a different
  problem from docking and is deliberately left out rather than smuggled in.
- **Charging or dock-hardware detection.** See "Definition of docked" above.
- **Wake-on-screen-off.** Still requires a foreground service plus a persistent
  notification, as recorded in `CLAUDE.md`. Out of scope.
