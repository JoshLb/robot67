# WS12 — Wake Word ("Hey 67"): Design Spec

**Date:** 2026-07-19 (revised same day — see Revision Note)
**Status:** Approved
**Depends on:** WS10 (memory & single adaptive agent, complete)

---

## Revision Note

The first version of this spec targeted Porcupine (Picovoice). While acting on it, the user hit a business-account requirement. Investigating found the real cause: **Picovoice discontinued their Free Tier entirely on June 30, 2026** — existing free AccessKeys stop working, and the entry paid plan requires a sales conversation for what one user described as "wanting to use only Porcupine wake word service rather than requiring the $6,000 Foundation Plan." The original recommendation was built on a free tier that no longer exists. This revision pivots to **openWakeWord**, per the user's explicit direction, accepting that it is a meaningfully larger and less-certain workstream than the plugin-based approach would have been.

---

## Goal

Let the kid say "Hey 67" to start listening, instead of only being able to tap the face. Explicitly deferred out of WS6 ("Wake word (Porcupine) is explicitly out of scope — deferred to a follow-on session after WS8") — this is that follow-on session.

---

## Why openWakeWord, and the honest cost of it

Free forever, no account, no business tier — directly solves the blocker that killed the Porcupine approach. But there is no official Flutter plugin. Porcupine would have handled microphone capture and a trained, optimized native detection engine behind one polished API call; openWakeWord means building that pipeline ourselves:

1. **Raw audio capture** — a Flutter plugin that streams raw PCM from the mic (`record` package — has a documented `startStream()` API for exactly this; not yet verified against current docs, see below).
2. **A three-stage ONNX inference pipeline**, run continuously on ~80ms audio frames: a melspectrogram model, a shared audio-embedding model (both pretrained, shipped by openWakeWord itself — not something we train), and the custom "Hey 67" classifier (which we do train — see Prerequisite).
3. **An ONNX runtime Flutter plugin** to actually execute those models on-device (`flutter_onnxruntime` is the more actively-maintained-looking option per current search results; `fonnx` is a fallback if it doesn't pan out).

**Real, named risk this introduces that Porcupine wouldn't have:** Porcupine is a purpose-built, highly optimized native wake-word engine designed for always-on low-power listening. Running three ONNX models continuously every ~80ms is meaningfully more CPU work. For a device that's meant to sit idle on a shelf for hours, battery/thermal impact is a genuine open question this spec cannot answer from research alone — it needs to be measured once built (see Testing).

This is why the recommendation earlier in this conversation was to treat WS12 as its own dedicated effort rather than bundling it into the same parallel-dispatch batch as WS11/WS13. The user has explicitly chosen to proceed anyway, accepting a thinner, higher-uncertainty spec.

---

## Prerequisite (human, not code)

Training the "Hey 67" classifier is openWakeWord's own Python training pipeline (their GitHub, run offline, one-time) — a different kind of manual step than Porcupine's web console, but still not something a subagent can do. The implementer needs, before starting:

1. The trained "Hey 67" classifier model file (`.onnx`, from openWakeWord's training pipeline).
2. openWakeWord's pretrained `melspectrogram.onnx` and `embedding_model.onnx` files (shipped in their repo — no training needed, just need to be obtained and bundled).

All three model files must exist before an implementer subagent starts this workstream.

> **Update (2026-07-27, WS18):** all three files are now bundled under `assets/wake_word/` and committed. Producing the trained classifier was substantially larger than "run their pipeline offline" implies — the upstream notebook needs nine fixes to run at all, the free-tier GPU is reclaimed mid-run, and the exported model is not self-contained (the weights land in a `.onnx.data` sidecar that passes validation on the training machine and fails on the phone). See **`docs/superpowers/plans/ws18-model-training-findings.md`** before attempting a retrain. The classifier currently loads and fires on device but its recall is poor (~4/10 in real use); that document explains why and what is being done about it.

---

## Architecture

### Files

**`pubspec.yaml`** (modified):
- New dependencies: `record` (raw PCM audio capture) and `flutter_onnxruntime` (ONNX model execution).
- New assets: `assets/wake_word/melspectrogram.onnx`, `assets/wake_word/embedding_model.onnx`, `assets/wake_word/hey_67.onnx`, declared under `flutter: assets:`.

**`lib/wake_word.dart`** (new) — isolates the entire capture-buffer-infer pipeline behind a small interface, the same "pull complex logic out of main.dart into its own file" pattern established by `agent.dart` (WS10) and `speech.dart` (WS13):
- Owns the `record` audio stream subscription.
- Buffers incoming PCM into ~80ms frames.
- Runs each frame through the three-stage ONNX pipeline.
- Applies a detection threshold to the classifier's confidence score and calls a `VoidCallback` when "Hey 67" is detected.
- Exposes `start()`/`stop()`/`dispose()` so `main.dart` can pause it during `listening`/`processing`/`speaking` the same way WS12's original Porcupine design would have.

**`lib/main.dart`** (modified):
- `_Home67State` owns a `WakeWordDetector` instance (or equivalent name — finalized in the plan) alongside its existing `_stt`/`_tts` lifecycle: initialized in `initState`, disposed in `dispose`.

### Behavior

- The detector runs continuously whenever the app is in `AppState.idle`.
- On "Hey 67" detected, call `_onMicTap()` — the exact same entry point a tap on the face uses. No new state, no new `FaceVisualState`.
- **Mic coordination:** the wake-word audio stream and `speech_to_text` cannot use the microphone at once. Stop the wake-word stream right before `_stt.listen(...)` starts, restart once `_state` returns to `AppState.idle` — same requirement as the Porcupine version, same reason (avoid 67 hearing its own TTS voice as a false trigger).
- **Detection threshold:** the classifier outputs a confidence score per frame; a starting threshold (documented as a tunable starting point, the same way WS11 treated `pauseFor`) gates whether a frame counts as a detection, plus basic debounce so sustained speech doesn't fire repeatedly.
- **Graceful degradation:** if any model asset is missing or the ONNX runtime fails to initialize, set `_wakeWordAvailable = false`, `debugPrint` the reason, and continue — tap-to-listen keeps working exactly as it does today.

### What this spec deliberately does not pin down

More is left open here than in a typical spec, because the underlying tooling is less certain than an official, documented plugin:

- Exact `record` package API for streaming (`startStream()` signature, format/sample-rate configuration).
- Exact `flutter_onnxruntime` API for loading and running the three ONNX models in sequence.
- The precise frame-buffering/windowing relationship between openWakeWord's models (how many 80ms frames of context the classifier needs — the general shape is documented, but exact call-level detail should come from the models' own metadata/openWakeWord's reference implementation, not be guessed here).
- The starting detection threshold value.

All of these must be resolved by reading current docs/source at plan-writing time, not transcribed from memory in this document. This spec establishes the architecture (capture → buffer → 3-stage inference → threshold → callback) and the file/interface boundaries; the plan fills in verified, literal code.

---

## Testing

Manual, on-device — same reasoning as the original spec, this is inherently a hardware/audio-hardware behavior:

| What to do | What to see |
|---|---|
| App idle, say "Hey 67" from a normal speaking distance | Face transitions to listening, same as a tap |
| App idle, say something that isn't "Hey 67" | No trigger |
| 67 is mid-response (speaking) | Wake word does not trigger on 67's own voice |
| Remove/corrupt a model asset | App still starts, tap-to-listen still works, wake word silently unavailable (check `debugPrint` log) |
| Say "Hey 67" while a full conversation turn is in flight | No double-trigger; wake word only re-arms once back at idle |
| Leave the app idle and listening for an extended period (30+ min) | **New, specific to this approach:** check battery drain and device temperature — this is the named risk from continuous ONNX inference that Porcupine wouldn't have had. If this is a real problem, it's grounds to revisit the engine choice, not just tune the threshold. |

No automated tests for the detection behavior itself. The frame-buffering logic in `lib/wake_word.dart` (accumulating raw PCM into correctly-sized frames) is pure and mechanical enough to warrant a unit test once the exact buffering approach is finalized in the plan — noted as a candidate, not committed here since the exact shape isn't pinned down yet.

---

## Out of scope (WS12)

- Voice barge-in — separate workstream, real audio-engineering problem in its own right.
- Real music streaming — separate workstream, licensing/business decision.
- Any UI indicator that wake word is listening — not requested, not needed for the core behavior.
- livekit-wakeword (the newer, lower-false-positive alternative to openWakeWord found during research) — same integration profile and cost as openWakeWord, no reason to evaluate both before building either; noted here in case openWakeWord's false-positive rate turns out to be a real problem on-device, as a documented fallback to try next.

---

## Success signal

Put the Pixel in the shell, don't touch it, say "Hey 67" from across the room. It wakes and starts listening — same as WS6's original "does the kid talk *to* it" test, but hands-free — **and** an extended idle period doesn't produce a noticeably hot phone or unreasonable battery drain.
