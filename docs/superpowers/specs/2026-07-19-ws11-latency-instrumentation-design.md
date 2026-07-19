# WS11 — Latency Instrumentation & Quick Wins: Design Spec

**Date:** 2026-07-19
**Status:** Approved
**Depends on:** WS10 (memory & single adaptive agent, complete)

---

## Goal

Find out where the "too slow" feeling actually comes from, fix the one static cause already visible in the code without needing to measure anything, and leave the model-swap question (Gemini) for a later workstream once there's real data to justify it.

No dashboard, no persistence, no new dependency — this is a debug aid for the next few real conversations.

---

## Instrumentation: three pipeline stages

The pipeline in `lib/main.dart` already has three natural boundaries:

| Stage | Starts | Ends |
|---|---|---|
| STT | `_stt.listen(...)` called | final `onResult` callback fires |
| Agent call | just before `await _agent.ask(text)` | it returns |
| TTS startup | `_tts.speak(...)` called | speech actually starts (new: `setStartHandler`) |

STT duration includes both how long the kid takes to talk *and* the `pauseFor` dead-air wait after they stop. Agent duration is network + Claude inference. TTS startup is local synthesis warm-up — `flutter_tts` has a `setStartHandler` callback for this that isn't wired up yet.

### Files

**`lib/main.dart`** (modified) — add three `Stopwatch` fields to `_Home67State`, plus two `int` fields to hold the completed stage durations:

```dart
final Stopwatch _sttStopwatch = Stopwatch();
final Stopwatch _agentStopwatch = Stopwatch();
final Stopwatch _ttsStopwatch = Stopwatch();
int _sttMs = 0;
int _agentMs = 0;
```

In `_initTts`, wire the start handler and print the consolidated line once TTS actually starts (this is the last stage, so it's the natural point to log the whole turn):

```dart
_tts.setStartHandler(() {
  _ttsStopwatch.stop();
  final ttsMs = _ttsStopwatch.elapsedMilliseconds;
  debugPrint(
    '[Latency] stt=${_sttMs}ms agent=${_agentMs}ms tts_start=${ttsMs}ms '
    'total=${_sttMs + _agentMs + ttsMs}ms',
  );
});
```

In `_onMicTap`, start the STT stopwatch right before `_stt.listen(...)`, and stop it in `onResult` when the final transcript arrives:

```dart
_sttStopwatch
  ..reset()
  ..start();

await _stt.listen(
  onResult: (result) {
    debugPrint('[STT] result: "${result.recognizedWords}" final=${result.finalResult}');
    if (!mounted) return;
    setState(() => _transcript = result.recognizedWords);
    if (result.finalResult && result.recognizedWords.isNotEmpty && !_resultSent) {
      _sttStopwatch.stop();
      _sttMs = _sttStopwatch.elapsedMilliseconds;
      _resultSent = true;
      _sendToClaude(result.recognizedWords);
    }
  },
  listenFor: const Duration(seconds: 20),
  pauseFor: _sttPauseFor,
  cancelOnError: true,
);
```

In `_sendToClaude`, wrap the agent call and start the TTS stopwatch right before speaking:

```dart
Future<void> _sendToClaude(String text) async {
  await _stt.stop();
  setState(() => _state = AppState.processing);

  try {
    _agentStopwatch
      ..reset()
      ..start();
    final reply = await _agent.ask(text);
    _agentStopwatch.stop();
    _agentMs = _agentStopwatch.elapsedMilliseconds;

    if (!mounted) return;
    await _applyVoiceSettings();
    setState(() {
      _response = reply;
      _state = AppState.speaking;
    });
    _ttsStopwatch
      ..reset()
      ..start();
    await _tts.speak(_toSpeech(reply));
  } catch (e) {
    _setError('Connection error — check internet.');
  }
}
```

---

## The one static fix that doesn't need measuring first

`lib/main.dart:332` — `pauseFor: const Duration(seconds: 3)`. After the kid stops talking, the app waits a full 3 seconds of silence before it starts processing, regardless of model or network. This is a fixed tax with nothing to do with which LLM is used.

Extract it to a named, documented constant and drop the value:

```dart
// How long to wait after the kid stops talking before treating speech as
// final. Too short cuts them off mid-thought; too long adds dead air.
// 1500ms is a starting point — tune against real conversations using the
// [Latency] stt= numbers above.
const Duration _sttPauseFor = Duration(milliseconds: 1500);
```

This is explicitly a starting point, not a claimed-correct final value — the right number is a real UX trade-off that needs tuning against actual kid conversations, not a one-shot code change.

---

## Gemini / model-swap readiness

Nothing to build here. `Agent67`/`LlmClient` (from WS10, `lib/agent.dart`) already is the swap point: a future `GeminiClient implements LlmClient` drops in without touching `Agent67` or `main.dart`'s conversation logic. This workstream's job is to gather the `agent=` timing data that would justify — or rule out — making that swap later, not to write a `GeminiClient` stub speculatively.

---

## Testing

Manual only, on-device. No automated tests — this is debug instrumentation over existing, already-tested logic (`Agent67`/`ClaudeClient` already have unit tests from WS10; adding timing around calling them doesn't change their behavior).

- Have several real conversation turns and read the printed `[Latency]` lines.
- Deliberately pause mid-sentence at least once to sanity-check `1500ms` isn't cutting the kid off.
- Note which stage (`stt`, `agent`, `tts_start`) dominates `total` — that's what decides whether a model swap (bucket 2's original ask) is even worth pursuing next.

---

## Out of scope (WS11)

- On-device Gemma — separate future research spike.
- Any actual model swap (Gemini or otherwise).
- Streaming responses.
- TTS provider changes.
- Persisting or displaying latency data anywhere beyond `debugPrint`.

---

## Success signal

A handful of real conversations produce `[Latency]` lines that clearly show which stage dominates, and `1500ms` doesn't visibly cut anyone off mid-sentence during those same conversations.
