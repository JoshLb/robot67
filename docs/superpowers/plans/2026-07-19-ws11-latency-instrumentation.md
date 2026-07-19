# WS11 Latency Instrumentation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add timing instrumentation across the STT/agent-call/TTS-startup pipeline so it's possible to see where the "too slow" feeling actually comes from, and fix the one static cause already visible in the code (a hardcoded 3-second post-speech pause) without waiting for measurement to justify it.

**Architecture:** Three `Stopwatch` fields on `_Home67State`, started/stopped at the three existing pipeline boundaries (`_stt.listen()` → final `onResult`; before/after `await _agent.ask()`; `_tts.speak()` → a newly-wired `setStartHandler`), logged as one consolidated `debugPrint` line per turn. The hardcoded `pauseFor: const Duration(seconds: 3)` becomes a named, documented constant dropped to 1500ms.

**Tech Stack:** Flutter, `dart:core` `Stopwatch` — no new dependency.

## Global Constraints

- SDK: Dart ≥ 3.12.1
- No new pub.dev dependencies
- No automated tests for this plan — this is debug instrumentation over already-tested logic (`Agent67`/`ClaudeClient` have unit tests from WS10; timing calls around them doesn't change their behavior). Verification is manual, on-device.
- **This plan assumes WS13 (emoji stripping) has already landed** — see Sequencing Note.

## Sequencing Note

**Prerequisite: WS13 must be merged before this plan is dispatched.** WS13 changes `_sendToClaude`'s TTS call from `_tts.speak(_toSpeech(reply))` to `_tts.speak(prepareForSpeech(reply))`, and this plan's Task 1 edits that exact line. If WS13 has not landed, Task 1 Step 3's "before" snippet will not match the actual file — stop and re-check rather than guessing at how to reconcile it (same rule as any other old_string mismatch).

Do not dispatch this plan concurrently with WS12 either — both touch `_onMicTap`. Recommended order: WS13 → **WS11 (this plan)** → WS12.

---

## File Map

| File | Action | Responsibility |
|------|--------|-----------------|
| `lib/main.dart` | Modify | Add timing instrumentation around STT/agent/TTS stages; extract `pauseFor` to a named constant |

---

## Task 1: Timing instrumentation + `pauseFor` fix

**Files:**
- Modify: `lib/main.dart`

**Interfaces:**
- None produced for other tasks — this is a leaf change, self-contained.

- [ ] **Step 1: Add the `_sttPauseFor` constant**

Near the top of `lib/main.dart`, after the `_apiKey` constant:

```dart
const String _apiKey = String.fromEnvironment('CLAUDE_API_KEY');

// How long to wait after the kid stops talking before treating speech as
// final. Too short cuts them off mid-thought; too long adds dead air.
// 1500ms is a starting point — tune against real conversations using the
// [Latency] stt= numbers this file now prints.
const Duration _sttPauseFor = Duration(milliseconds: 1500);
```

- [ ] **Step 2: Add Stopwatch and timing fields to `_Home67State`**

Find this block of fields:

```dart
  AppState _state = AppState.idle;
  String _transcript = '';
  String _response = '';
  bool _sttAvailable = false;
  bool _resultSent = false;
  late final Agent67 _agent;
```

Replace with:

```dart
  AppState _state = AppState.idle;
  String _transcript = '';
  String _response = '';
  bool _sttAvailable = false;
  bool _resultSent = false;
  late final Agent67 _agent;

  // Latency instrumentation (WS11) — timed per turn, printed once TTS starts.
  final Stopwatch _sttStopwatch = Stopwatch();
  final Stopwatch _agentStopwatch = Stopwatch();
  final Stopwatch _ttsStopwatch = Stopwatch();
  int _sttMs = 0;
  int _agentMs = 0;
```

- [ ] **Step 3: Wire the TTS start handler and print the consolidated line**

In `_initTts`, find:

```dart
    _tts.setCompletionHandler(() {
      if (mounted) setState(() => _state = AppState.idle);
    });
    _tts.setCancelHandler(() {
      if (mounted) setState(() => _state = AppState.idle);
    });
```

Add a start handler immediately after it:

```dart
    _tts.setCompletionHandler(() {
      if (mounted) setState(() => _state = AppState.idle);
    });
    _tts.setCancelHandler(() {
      if (mounted) setState(() => _state = AppState.idle);
    });
    _tts.setStartHandler(() {
      _ttsStopwatch.stop();
      final ttsMs = _ttsStopwatch.elapsedMilliseconds;
      debugPrint(
        '[Latency] stt=${_sttMs}ms agent=${_agentMs}ms tts_start=${ttsMs}ms '
        'total=${_sttMs + _agentMs + ttsMs}ms',
      );
    });
```

- [ ] **Step 4: Time the STT stage in `_onMicTap`**

Find:

```dart
    setState(() {
      _state = AppState.listening;
      _transcript = '';
      _response = '';
      _resultSent = false;
    });

    await _stt.listen(
      onResult: (result) {
        debugPrint('[STT] result: "${result.recognizedWords}" final=${result.finalResult}');
        if (!mounted) return;
        setState(() => _transcript = result.recognizedWords);
        if (result.finalResult && result.recognizedWords.isNotEmpty && !_resultSent) {
          _resultSent = true;
          _sendToClaude(result.recognizedWords);
        }
      },
      listenFor: const Duration(seconds: 20),
      pauseFor: const Duration(seconds: 3),
      cancelOnError: true,
    );
```

Replace with:

```dart
    setState(() {
      _state = AppState.listening;
      _transcript = '';
      _response = '';
      _resultSent = false;
    });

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

- [ ] **Step 5: Time the agent call and TTS-issue in `_sendToClaude`**

This step assumes WS13 has already landed, so the TTS call is `prepareForSpeech(reply)`, not `_toSpeech(reply)` — see the Sequencing Note at the top of this plan. Find:

```dart
  Future<void> _sendToClaude(String text) async {
    await _stt.stop();
    setState(() => _state = AppState.processing);

    try {
      final reply = await _agent.ask(text);
      if (!mounted) return;
      await _applyVoiceSettings();
      setState(() {
        _response = reply;
        _state = AppState.speaking;
      });
      await _tts.speak(prepareForSpeech(reply));
    } catch (e) {
      _setError('Connection error — check internet.');
    }
  }
```

Replace with:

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
      await _tts.speak(prepareForSpeech(reply));
    } catch (e) {
      _setError('Connection error — check internet.');
    }
  }
```

- [ ] **Step 6: Static-analyze and run the full test suite**

```
flutter analyze
flutter test
```

Expected: no new analyzer issues, all existing tests still pass (this change adds no new automated tests — see Global Constraints).

- [ ] **Step 7: Commit**

```bash
git add lib/main.dart
git commit -m "feat: add per-stage latency instrumentation, drop pauseFor to 1500ms"
```

- [ ] **Step 8: Run on device — capture real latency data**

```
flutter run --dart-define-from-file=dart_defines.env
```

Manual check on Pixel 7a:

| What to do | What to see |
|---|---|
| Have 4-5 real conversation turns | A `[Latency] stt=...ms agent=...ms tts_start=...ms total=...ms` line prints for each turn |
| Deliberately pause mid-sentence at least once | Speech isn't cut off prematurely at 1500ms — if it is, note this as a concern rather than silently shipping it |
| Review the printed lines together | Identify which stage (`stt`, `agent`, `tts_start`) dominates `total` — this decides whether a model swap (Gemini) is worth pursuing next, per the WS11 design spec |

---

## Self-Review Checklist

- [x] **Spec coverage:** all three pipeline stages instrumented (Step 3 TTS start handler, Step 4 STT timing, Step 5 agent timing), `pauseFor` extracted to a documented 1500ms constant (Step 1, applied in Step 4), no `GeminiClient` built (none referenced anywhere in this plan) — matches the design spec's explicit out-of-scope list.
- [x] **No placeholders:** every step has literal, complete code.
- [x] **Type consistency:** `_sttMs`/`_agentMs` are `int` (from `Stopwatch.elapsedMilliseconds`, which returns `int`) throughout; the debugPrint string interpolation in Step 3 matches the fields declared in Step 2.
