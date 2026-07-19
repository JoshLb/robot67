# WS12 — Wake Word ("Hey 67"): Design Spec

**Date:** 2026-07-19
**Status:** Approved
**Depends on:** WS10 (memory & single adaptive agent, complete)

---

## Goal

Let the kid say "Hey 67" to start listening, instead of only being able to tap the face. Explicitly deferred out of WS6 ("Wake word (Porcupine) is explicitly out of scope — deferred to a follow-on session after WS8") — this is that follow-on session.

---

## Why Porcupine (Picovoice), not an alternative

Considered against openWakeWord (free/open-source, no official Flutter plugin, requires building your own training pipeline and ONNX platform-channel integration) and a couple of smaller newer players (Azure Custom Keyword — locked to Microsoft's ecosystem; Outspoken — newer, less proven).

Porcupine wins for where this project is right now: an official, maintained Flutter plugin (`porcupine_flutter`), no ML pipeline to build, and a free tier that covers personal/development use (a handful of monthly active users) at $0 — which is exactly this project's current phase (one family testing).

The honest trade-off, written down so it isn't forgotten: Picovoice's commercial pricing at scale runs $6K+/year, which matters once 67 is a paid product for many families, not now. A wake-word engine is a naturally swappable, isolated component (same shape as the `LlmClient` seam from WS10) — if that cost becomes real, migrating to openWakeWord later is a contained, self-scoped piece of work, not a rewrite. Paying the DIY-integration cost of openWakeWord today, before there's a scale problem to justify it, would be premature.

---

## Prerequisite (human, not code)

"Hey 67" is a custom keyword, not one of Porcupine's built-in generic keywords ("Computer", "Bumblebee", etc.). It must be trained via Picovoice's web console before implementation can target it. **This is on the human, not a subagent** — the implementer needs:

1. A Picovoice AccessKey (from a Picovoice account).
2. The trained Android keyword file for "Hey 67" (a `.ppn` file, versioned to match the `porcupine_flutter` package version used).

Both must exist before an implementer subagent starts this workstream.

---

## Architecture

### Files

**`lib/main.dart`** (modified):
- New dependency: `porcupine_flutter` in `pubspec.yaml`.
- New config, following the exact existing `_apiKey` pattern:
  ```dart
  const String _picovoiceAccessKey = String.fromEnvironment('PICOVOICE_ACCESS_KEY');
  ```
  with `PICOVOICE_ACCESS_KEY=...` added to `dart_defines.env` (already gitignored — see WS10-era security check, this file has never been committed).
- New asset: the trained `.ppn` file bundled under `assets/wake_word/`, declared in `pubspec.yaml`'s `flutter: assets:` section.
- `_Home67State` owns the Porcupine listener lifecycle alongside its existing `_stt`/`_tts` lifecycle: initialized in `initState`, disposed in `dispose`.

### Behavior

- The listener runs continuously whenever the app is in `AppState.idle` (including the face's internal `sleep` state — WS6's sleep is face-internal, not a separate `AppState`, so no interaction there beyond continuing to listen).
- On "Hey 67" detected, call `_onMicTap()` — the exact same entry point a tap on the face uses. No new state, no new `FaceVisualState`; wake-word and tap are two triggers into one flow.
- **Mic coordination:** Porcupine and `speech_to_text` cannot use the microphone at once. Stop the Porcupine listener right before `_stt.listen(...)` starts (i.e. on entering `listening`), restart it once `_state` returns to `AppState.idle`. Without this, 67 could pick up its own TTS voice mid-sentence as a false trigger.
- **Graceful degradation:** if `_picovoiceAccessKey` is empty, the keyword asset is missing, or the engine fails to initialize, set `_wakeWordAvailable = false`, `debugPrint` the reason, and continue — tap-to-listen keeps working exactly as it does today. This mirrors how `_sttAvailable` already degrades.

### What this spec deliberately does not pin down

The exact `porcupine_flutter` method signatures (manager construction, start/stop/dispose calls) are **not** specified here. I'm not confident enough in the current API shape of a plugin I haven't used directly to write literal code now — asserting a plausible-but-wrong signature would produce a plan with code that doesn't compile. The implementation plan for this spec must verify the current `porcupine_flutter` API against its actual docs/pub.dev page before writing task code, rather than transcribing from this document.

---

## Testing

Manual, on-device — this is fundamentally a hardware/audio-hardware behavior, same as WS6's on-device checklist:

| What to do | What to see |
|---|---|
| App idle, say "Hey 67" from a normal speaking distance | Face transitions to listening, same as a tap |
| App idle, say something that isn't "Hey 67" | No trigger |
| 67 is mid-response (speaking) | Wake word does not trigger on 67's own voice |
| Remove/blank the AccessKey | App still starts, tap-to-listen still works, wake word silently unavailable (check `debugPrint` log) |
| Say "Hey 67" while a full conversation turn is in flight (listening/processing/speaking) | No double-trigger; wake word only re-arms once back at idle |

No automated tests — there is no meaningful way to unit-test "does the on-device microphone correctly detect a spoken keyword."

---

## Out of scope (WS12)

- Voice barge-in (interrupting 67 mid-sentence by talking over it) — separate workstream, real audio-engineering problem (feedback/false-trigger risk from 67's own speaker).
- Real music streaming — separate workstream, licensing/business decision.
- Any UI indicator that wake word is listening (e.g. a subtle idle-state animation change) — not requested, not needed for the core behavior to work.
- Migrating to openWakeWord — not until Picovoice's free tier is actually outgrown.

---

## Success signal

Put the Pixel in the shell, don't touch it, say "Hey 67" from across the room. It wakes and starts listening — same as WS6's original "does the kid talk *to* it" test, but hands-free.
