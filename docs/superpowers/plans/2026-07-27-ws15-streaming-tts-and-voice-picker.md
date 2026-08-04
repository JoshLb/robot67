# WS15: Streaming speech + voice picker — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make 6-7 start speaking the first sentence of a plain-text reply while the rest is still generating (lower perceived latency), and fix + improve the settings voice picker (locale bug, local-first ordering, persistence).

**Architecture:** Two independent parts over the existing `STT → Agent67 → TTS` loop. Part A adds a pure `classifyVoices` helper and voice-settings persistence, then wires them into `main.dart`'s picker. Part B adds a streaming seam (`askStream`) to `LlmClient` with real SSE parsing in both provider clients, a pure `SentenceChunker`, an `Agent67.requestReplyStream`, and rewires `main.dart`'s turn handler to speak sentence-by-sentence.

**Tech Stack:** Flutter/Dart, `flutter_tts`, `http` (streamed requests + `package:http/testing.dart` `MockClient.streaming`), `shared_preferences`, Anthropic Messages API (SSE), Gemini `streamGenerateContent` (SSE).

## ✅ Execution status (completed 2026-07-28) — all code tasks done

**Branch:** `ws15-streaming-tts-voice-picker`. **Full suite: 89/89 passing** (78 prior + 11 new). `flutter analyze`: no errors (only the pre-existing `_transcript`/`_response`/deprecated-STT warnings noted below).

**Done (9 of 9 tasks), each committed:**
- ✅ Task 1 — `classifyVoices` + `VoiceOption` (`lib/voice_options.dart`) — commit `884afe0`
- ✅ Task 2 — voice-settings persistence helpers (`lib/voice_settings.dart`) — commit `0bae5fd`
- ✅ Task 3 — wire Part A into `lib/main.dart` (real-locale setVoice, local-first `(online)` picker, persistence) — commit `e1334f4`
- ✅ Task 4 — `AgentEvent`/`TextDelta`/`ToolCallEvent` + default `askStream` on `LlmClient` — commit `5268601`
- ✅ Task 5 — `ClaudeClient.askStream` SSE streaming — commit `41ca314`
- ✅ Task 6 — `GeminiClient.askStream` SSE streaming — commit `481aba5`
- ✅ Task 7 — `SentenceChunker` (`lib/sentence_chunker.dart`) — commit `974fe18`
- ✅ Task 8 — `Agent67.requestReplyStream` — commit `8977bf1`
- ✅ Task 9 — wire streaming into `main.dart` `_sendToClaude` (sentence-by-sentence speech, barge-in, tool turns non-streamed) — commit `107b33b`

**Still requires the physical Pixel (deferred — no device in this session):**
- ⬜ Task 3 Step 7 — manual voice-picker check (local-first ordering, `(online)` tags, selection persists across restart).
- ⬜ Task 9 Step 6 — manual streaming check (first sentence spoken sooner; music request runs the tool + speaks one templated confirmation; barge-in stops immediately; returns to idle + wake word re-arms).

**Deviation from plan (applied in Task 4, carried through):** `ClaudeClient` and `GeminiClient` `implements LlmClient` → `extends LlmClient` — required once `LlmClient` gained the concrete default `askStream`.

**⚠ Working-directory note:** the main repo dir `C:\Users\joshu\projects\robot67` was checked out to a different branch (`ws18-wake-word-model`) by a concurrent session mid-execution. All WS15 work therefore lives on branch `ws15-streaming-tts-voice-picker`, worked via an isolated git worktree at `C:\Users\joshu\projects\robot67-ws15`. **To resume:** use that worktree (or `git worktree add <path> ws15-streaming-tts-voice-picker`), then continue from Task 6. Do NOT `git checkout ws15…` inside the shared main dir while another session may be using it.

**Deferred / open items for the final whole-branch review:**
- Task 3 Step 7 manual on-device voice-picker check (needs the physical Pixel + `dart_defines.env`).
- Minor (Task 1): network-name heuristic uses `contains('network')` rather than a suffix-anchored check (plan-inherited); `VoiceOption` has no `==`/`hashCode` (Task 3 matches by name+locale fields, so currently N/A).
- Task 9's queue/idle/barge-in behavior and `awaitSpeakCompletion` ordering need on-device confirmation.

## Global Constraints

- Streaming applies to **plain-text replies only**. Tool-call turns keep today's behavior: run the tool, speak an **app-templated** confirmation built after the tool result exists.
- Streaming must be **cost-neutral and latency-reducing** — one HTTP connection with `stream: true` / `alt=sse`. Never add round-trips.
- Voice picker: **local voices first, network voices below and tagged `(online)`** — shown, not hidden.
- Voice selection, rate, and pitch **persist** across restarts (mirror the existing `_llmProviderPrefKey` flow).
- Keep the repo **seam pattern**: pure functions / fakeable interfaces, unit-tested without real ONNX/TTS/HTTP.
- Model IDs stay as-is: `claude-haiku-4-5-20251001`, `gemini-3.5-flash-lite`. Output cap stays `max_tokens` / `maxOutputTokens` = `120`.
- Run on device: `flutter run --dart-define-from-file=dart_defines.env`. Tests: `flutter test`. Analysis: `flutter analyze`.
- On-device neural TTS (Piper / `sherpa_onnx`) is **out of scope** — separate later spec.
- Work happens on branch `ws15-streaming-tts-voice-picker` (already created; spec already committed there).

---

## Task 1: `classifyVoices` pure helper (Part A)

**Files:**
- Create: `lib/voice_options.dart`
- Test: `test/voice_options_test.dart`

**Interfaces:**
- Produces:
  - `class VoiceOption { final String name; final String locale; final bool isNetwork; const VoiceOption({required this.name, required this.locale, required this.isNetwork}); }`
  - `List<VoiceOption> classifyVoices(List<Map<String, String>> englishVoices)` — input is the already-English-filtered raw voice maps; output sorted local-first then by name.

- [ ] **Step 1: Write the failing test**

```dart
// test/voice_options_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/voice_options.dart';

void main() {
  group('classifyVoices', () {
    test('sorts local voices before network voices', () {
      final result = classifyVoices([
        {'name': 'en-us-x-sfg-network', 'locale': 'en-US'},
        {'name': 'en-us-x-iol-local', 'locale': 'en-US'},
      ]);
      expect(result.map((v) => v.name).toList(),
          ['en-us-x-iol-local', 'en-us-x-sfg-network']);
      expect(result.first.isNetwork, isFalse);
      expect(result.last.isNetwork, isTrue);
    });

    test('detects network from an explicit flag key when present', () {
      final result = classifyVoices([
        {'name': 'voiceA', 'locale': 'en-GB', 'network_required': 'true'},
      ]);
      expect(result.single.isNetwork, isTrue);
    });

    test('falls back to the name heuristic when no flag is present', () {
      final result = classifyVoices([
        {'name': 'en-gb-x-gba-local', 'locale': 'en-GB'},
      ]);
      expect(result.single.isNetwork, isFalse);
    });

    test('reads locale from the language key when locale is absent', () {
      final result = classifyVoices([
        {'name': 'voiceA', 'language': 'en-AU'},
      ]);
      expect(result.single.locale, 'en-AU');
    });

    test('sorts by name within the same network group', () {
      final result = classifyVoices([
        {'name': 'zeta-local', 'locale': 'en-US'},
        {'name': 'alpha-local', 'locale': 'en-US'},
      ]);
      expect(result.map((v) => v.name).toList(), ['alpha-local', 'zeta-local']);
    });
  });
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/voice_options_test.dart`
Expected: FAIL — `Error: Not found: 'package:robot67/voice_options.dart'`.

- [ ] **Step 3: Write minimal implementation**

```dart
// lib/voice_options.dart

/// One selectable TTS voice, classified by whether it needs the network
/// (cloud voices add latency, so the picker orders them last and labels them).
class VoiceOption {
  const VoiceOption({
    required this.name,
    required this.locale,
    required this.isNetwork,
  });

  final String name;
  final String locale;
  final bool isNetwork;
}

/// Classifies and orders the already-English-filtered raw voice maps returned
/// by `FlutterTts.getVoices`. Local (on-device) voices come first, then network
/// voices; each group is sorted by name. Network detection prefers an explicit
/// flag key if the platform provides one, else falls back to Google's voice
/// name convention (`…-network` vs `…-local`).
List<VoiceOption> classifyVoices(List<Map<String, String>> englishVoices) {
  const networkFlagKeys = [
    'network_required',
    'requiresNetwork',
    'is_network_connection_required',
  ];

  final options = englishVoices.map((v) {
    final name = v['name'] ?? '';
    final locale = v['locale'] ?? v['language'] ?? '';
    String? flag;
    for (final key in networkFlagKeys) {
      if (v.containsKey(key)) {
        flag = v[key];
        break;
      }
    }
    final isNetwork = flag != null
        ? flag.toLowerCase() == 'true'
        : name.toLowerCase().contains('network');
    return VoiceOption(name: name, locale: locale, isNetwork: isNetwork);
  }).toList();

  options.sort((a, b) {
    if (a.isNetwork != b.isNetwork) return a.isNetwork ? 1 : -1;
    return a.name.compareTo(b.name);
  });
  return options;
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `flutter test test/voice_options_test.dart`
Expected: PASS (5 tests).

- [ ] **Step 5: Commit**

```bash
git add lib/voice_options.dart test/voice_options_test.dart
git commit -m "feat(voice): add classifyVoices — local-first voice ordering"
```

---

## Task 2: Voice-settings persistence helpers (Part A)

**Files:**
- Create: `lib/voice_settings.dart`
- Test: `test/voice_settings_test.dart`

**Interfaces:**
- Produces:
  - `const String kVoicePrefKey = 'tts_voice';`
  - `const String kRatePrefKey = 'tts_rate';`
  - `const String kPitchPrefKey = 'tts_pitch';`
  - `String encodeVoice(String name, String locale)` — JSON string for prefs.
  - `({String name, String locale})? decodeVoice(String? raw)` — null on absent/malformed.

- [ ] **Step 1: Write the failing test**

```dart
// test/voice_settings_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/voice_settings.dart';

void main() {
  group('voice_settings', () {
    test('encode then decode round-trips name and locale', () {
      final raw = encodeVoice('en-us-x-iol-local', 'en-US');
      final decoded = decodeVoice(raw);
      expect(decoded, isNotNull);
      expect(decoded!.name, 'en-us-x-iol-local');
      expect(decoded.locale, 'en-US');
    });

    test('decode returns null for null input', () {
      expect(decodeVoice(null), isNull);
    });

    test('decode returns null for malformed json', () {
      expect(decodeVoice('not json'), isNull);
    });

    test('decode returns null when required keys are missing', () {
      expect(decodeVoice('{"name":"only-name"}'), isNull);
    });
  });
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/voice_settings_test.dart`
Expected: FAIL — `Not found: 'package:robot67/voice_settings.dart'`.

- [ ] **Step 3: Write minimal implementation**

```dart
// lib/voice_settings.dart
import 'dart:convert';

/// SharedPreferences keys for the persisted TTS voice settings.
const String kVoicePrefKey = 'tts_voice';
const String kRatePrefKey = 'tts_rate';
const String kPitchPrefKey = 'tts_pitch';

/// Serializes a selected voice (name + locale) for storage.
String encodeVoice(String name, String locale) =>
    jsonEncode({'name': name, 'locale': locale});

/// Parses a stored voice string back into name + locale, or null if the value
/// is absent or malformed (e.g. an old/corrupt pref, or a key that changed).
({String name, String locale})? decodeVoice(String? raw) {
  if (raw == null) return null;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return null;
    final name = decoded['name'];
    final locale = decoded['locale'];
    if (name is! String || locale is! String) return null;
    return (name: name, locale: locale);
  } catch (_) {
    return null;
  }
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `flutter test test/voice_settings_test.dart`
Expected: PASS (4 tests).

- [ ] **Step 5: Commit**

```bash
git add lib/voice_settings.dart test/voice_settings_test.dart
git commit -m "feat(voice): add voice-settings persistence helpers"
```

---

## Task 3: Wire Part A into the settings picker (`main.dart`)

This task has no new unit test (it is widget/integration wiring over already-tested pure helpers); it is verified with `flutter analyze`, the full `flutter test` suite, and manual on-device checks. **Note:** the locale bug fix (storing the selected voice's real locale) is already applied in the working tree; the code below is its finished form and supersedes it.

**Files:**
- Modify: `lib/main.dart`
- Add import: `package:collection/collection.dart` is NOT available; use a manual match (shown below) — do not add new dependencies.

**Interfaces:**
- Consumes: `VoiceOption`, `classifyVoices` (Task 1); `kVoicePrefKey`, `kRatePrefKey`, `kPitchPrefKey`, `encodeVoice`, `decodeVoice` (Task 2).

- [ ] **Step 1: Add imports and change the voice-settings fields**

At the top of `lib/main.dart` with the other project imports, add:

```dart
import 'voice_options.dart';
import 'voice_settings.dart';
```

Replace the current voice-settings fields:

```dart
  // Voice settings
  List<Map<String, String>> _voices = [];
  // The full selected voice map (name + locale), not just the name: Android's
  // setVoice needs the voice's real locale, which varies (en-GB, en-AU, …).
  Map<String, String>? _selectedVoice;
  double _rate = 0.45;
  double _pitch = 1.1;
```

with:

```dart
  // Voice settings
  List<VoiceOption> _voices = [];
  VoiceOption? _selectedVoice;
  double _rate = 0.45;
  double _pitch = 1.1;
  // A persisted selection is read before the voice list loads; it's matched to
  // a real VoiceOption once _initTts has the list (name+locale must both match).
  ({String name, String locale})? _savedVoice;
```

- [ ] **Step 2: Load persisted settings before loading voices, and classify the list**

Replace the voice-loading portion of `_initTts` (the block from `// Load available voices` through the `setState(() => _voices = all);` close) with:

```dart
    // Restore persisted rate/pitch/voice before applying them.
    await _loadVoiceSettings();
    await _tts.setSpeechRate(_rate);
    await _tts.setPitch(_pitch);

    // Load available voices, keep English ones, classify local-vs-network.
    final raw = await _tts.getVoices;
    debugPrint('[TTS] getVoices raw: $raw');
    if (raw != null && mounted) {
      final english = (raw as List)
          .map((v) =>
              (v as Map).map((k, val) => MapEntry(k.toString(), val.toString())))
          .where((v) {
            final locale = (v['locale'] ?? v['language'] ?? '').toLowerCase();
            return locale.startsWith('en');
          })
          .toList();
      final classified = classifyVoices(english);
      debugPrint('[TTS] voices loaded: ${classified.length}');

      // Re-attach a persisted selection now that we have real VoiceOptions.
      VoiceOption? restored;
      final saved = _savedVoice;
      if (saved != null) {
        for (final v in classified) {
          if (v.name == saved.name && v.locale == saved.locale) {
            restored = v;
            break;
          }
        }
      }
      setState(() {
        _voices = classified;
        _selectedVoice = restored ?? _selectedVoice;
      });
    }
```

- [ ] **Step 3: Add persistence load/save methods**

Add these methods next to `_loadLlmProvider` in `_Home67State`:

```dart
  Future<void> _loadVoiceSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final rate = prefs.getDouble(kRatePrefKey);
    final pitch = prefs.getDouble(kPitchPrefKey);
    final voice = decodeVoice(prefs.getString(kVoicePrefKey));
    if (!mounted) return;
    setState(() {
      if (rate != null) _rate = rate;
      if (pitch != null) _pitch = pitch;
      _savedVoice = voice;
    });
  }

  Future<void> _saveVoiceSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(kRatePrefKey, _rate);
    await prefs.setDouble(kPitchPrefKey, _pitch);
    final voice = _selectedVoice;
    if (voice != null) {
      await prefs.setString(kVoicePrefKey, encodeVoice(voice.name, voice.locale));
    }
  }
```

- [ ] **Step 4: Update `_applyVoiceSettings` to use the selected voice's real locale**

Replace `_applyVoiceSettings` with:

```dart
  Future<void> _applyVoiceSettings() async {
    await _tts.setSpeechRate(_rate);
    await _tts.setPitch(_pitch);
    final voice = _selectedVoice;
    if (voice != null) {
      await _tts.setVoice({'name': voice.name, 'locale': voice.locale});
    }
  }
```

- [ ] **Step 5: Update the picker list to use VoiceOption + `(online)` label, and persist on change**

In `_openVoiceSettings`, replace the `ListView.builder`'s `itemBuilder` body with:

```dart
                            itemBuilder: (_, i) {
                              final v = _voices[i];
                              final selected = _selectedVoice != null &&
                                  _selectedVoice!.name == v.name &&
                                  _selectedVoice!.locale == v.locale;
                              return ListTile(
                                dense: true,
                                title: Text(
                                  v.isNetwork ? '${v.name}  (online)' : v.name,
                                  style: TextStyle(
                                    color: selected
                                        ? Colors.white
                                        : (v.isNetwork
                                            ? Colors.white38
                                            : Colors.white54),
                                    fontSize: 13,
                                  ),
                                ),
                                trailing: selected
                                    ? const Icon(Icons.check,
                                        color: Colors.white, size: 16)
                                    : null,
                                onTap: () {
                                  setSheet(() => _selectedVoice = v);
                                  setState(() => _selectedVoice = v);
                                  _saveVoiceSettings();
                                },
                              );
                            },
```

Also persist rate/pitch when their sliders change: in both the SPEED and PITCH `Slider`'s `onChanged`, add `_saveVoiceSettings();` after the two `setState`/`setSheet` calls. For example the SPEED slider becomes:

```dart
                    onChanged: (v) {
                      setSheet(() => _rate = v);
                      setState(() => _rate = v);
                      _saveVoiceSettings();
                    },
```

(and the same added line for the PITCH slider).

- [ ] **Step 6: Verify analysis and the full suite pass**

Run: `flutter analyze`
Expected: no new errors (pre-existing warnings about `_transcript`/`_response`/deprecated STT options are unrelated; note `_transcript`/`_response` are still used by the UI/streaming path).

Run: `flutter test`
Expected: PASS (all existing tests plus Tasks 1–2).

- [ ] **Step 7: Manual on-device verification**

Run: `flutter run --dart-define-from-file=dart_defines.env`
Check: open settings → the VOICE list shows local voices first with cloud voices tagged `(online)`; tapping a voice + Preview actually changes the voice; kill and relaunch the app → the previously chosen voice, speed, and pitch are still selected.

- [ ] **Step 8: Commit**

```bash
git add lib/main.dart
git commit -m "feat(voice): local-first picker, real-locale setVoice, persistence"
```

---

## Task 4: Streaming event types + default `askStream` adapter (Part B)

**Files:**
- Modify: `lib/agent.dart`
- Modify: `test/agent_test.dart` (switch the two fakes from `implements` to `extends`)
- Test: `test/agent_stream_test.dart` (new)

**Interfaces:**
- Produces:
  - `sealed class AgentEvent {}`
  - `class TextDelta extends AgentEvent { final String text; TextDelta(this.text); }`
  - `class ToolCallEvent extends AgentEvent { final String name; final Map<String, dynamic> args; ToolCallEvent(this.name, this.args); }`
  - `Stream<AgentEvent> LlmClient.askStream(String systemPrompt, List<ChatMessage> history, {List<ToolDef> tools})` — concrete default that adapts `ask()`; provider clients override it (Tasks 5–6).

- [ ] **Step 1: Write the failing test**

```dart
// test/agent_stream_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/agent.dart';

// A fake that only implements the non-streaming ask(); it inherits LlmClient's
// default askStream() adapter (the behavior under test here).
class _TextOnlyFake extends LlmClient {
  _TextOnlyFake(this.reply);
  final AgentReply reply;
  @override
  Future<AgentReply> ask(String systemPrompt, List<ChatMessage> history,
          {List<ToolDef> tools = const []}) async =>
      reply;
}

void main() {
  group('LlmClient.askStream default adapter', () {
    test('adapts a TextReply into a single TextDelta', () async {
      final llm = _TextOnlyFake(TextReply('hello world'));
      final events =
          await llm.askStream('sys', [(role: 'user', content: 'hi')]).toList();
      expect(events.length, 1);
      expect(events.single, isA<TextDelta>());
      expect((events.single as TextDelta).text, 'hello world');
    });

    test('adapts a ToolCallReply into a single ToolCallEvent', () async {
      final llm = _TextOnlyFake(ToolCallReply('play_music', {'query': 'jazz'}));
      final events = await llm.askStream('sys', const []).toList();
      expect(events.single, isA<ToolCallEvent>());
      final e = events.single as ToolCallEvent;
      expect(e.name, 'play_music');
      expect(e.args, {'query': 'jazz'});
    });
  });
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/agent_stream_test.dart`
Expected: FAIL — `AgentEvent`/`TextDelta`/`askStream` undefined.

- [ ] **Step 3: Add the event types and the default adapter**

In `lib/agent.dart`, after the `AgentReply` sealed types (after the `ToolCallReply` class), add:

```dart
// ── Streaming events — what askStream yields over one turn ────────────────────

/// One event in a streamed turn: a chunk of spoken text, or a tool call.
sealed class AgentEvent {}

class TextDelta extends AgentEvent {
  TextDelta(this.text);
  final String text;
}

class ToolCallEvent extends AgentEvent {
  ToolCallEvent(this.name, this.args);
  final String name;
  final Map<String, dynamic> args;
}
```

Then change `abstract class LlmClient` to add a concrete default `askStream`:

```dart
abstract class LlmClient {
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  });

  /// Streams a turn as [AgentEvent]s. The default runs the non-streaming [ask]
  /// and emits its result as one event, so any client (and test fake) works
  /// without change. [ClaudeClient] and [GeminiClient] override this with true
  /// token streaming so speech can begin before the whole reply is generated.
  Stream<AgentEvent> askStream(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async* {
    final reply = await ask(systemPrompt, history, tools: tools);
    switch (reply) {
      case TextReply(:final text):
        yield TextDelta(text);
      case ToolCallReply(:final name, :final args):
        yield ToolCallEvent(name, args);
    }
  }
}
```

- [ ] **Step 4: Switch the existing test fakes to `extends`**

In `test/agent_test.dart`, change:

```dart
class _FakeLlm implements LlmClient {
```
to
```dart
class _FakeLlm extends LlmClient {
```

and

```dart
class _FailingLlm implements LlmClient {
```
to
```dart
class _FailingLlm extends LlmClient {
```

(They now inherit the concrete `askStream`; with `implements` they would fail to compile because they don't declare it.)

- [ ] **Step 5: Run tests to verify they pass**

Run: `flutter test test/agent_stream_test.dart test/agent_test.dart`
Expected: PASS (new adapter tests + all existing agent tests).

- [ ] **Step 6: Commit**

```bash
git add lib/agent.dart test/agent_test.dart test/agent_stream_test.dart
git commit -m "feat(agent): AgentEvent types + default askStream adapter"
```

---

## Task 5: `ClaudeClient.askStream` — real SSE streaming (Part B)

**Files:**
- Modify: `lib/agent.dart`
- Test: `test/agent_stream_test.dart` (add a group)

**Interfaces:**
- Consumes: `AgentEvent`/`TextDelta`/`ToolCallEvent` (Task 4).
- Produces: `ClaudeClient.askStream` override yielding `TextDelta`s for a text reply and one `ToolCallEvent` for a tool call.

- [ ] **Step 1: Write the failing test**

Add to `test/agent_stream_test.dart` (add imports `dart:convert`, `package:http/http.dart as http`, `package:http/testing.dart` at the top):

```dart
  group('ClaudeClient.askStream', () {
    test('emits text deltas for a text reply', () async {
      final sse = [
        'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}',
        '',
        'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}',
        '',
        'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":" there."}}',
        '',
        'data: {"type":"content_block_stop","index":0}',
        '',
      ].join('\n');
      final client = ClaudeClient(
        apiKey: 'k',
        httpClient: MockClient.streaming((req, body) async =>
            http.StreamedResponse(Stream.value(utf8.encode(sse)), 200)),
      );
      final events = await client
          .askStream('sys', [(role: 'user', content: 'hi')]).toList();
      expect(events.whereType<TextDelta>().map((e) => e.text).toList(),
          ['Hello', ' there.']);
    });

    test('emits a tool call event assembled from input_json deltas', () async {
      final sse = [
        'data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"play_music","input":{}}}',
        '',
        'data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\\"query\\":"}}',
        '',
        'data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"\\"jazz\\"}"}}',
        '',
        'data: {"type":"content_block_stop","index":0}',
        '',
      ].join('\n');
      final client = ClaudeClient(
        apiKey: 'k',
        httpClient: MockClient.streaming((req, body) async =>
            http.StreamedResponse(Stream.value(utf8.encode(sse)), 200)),
      );
      final events = await client.askStream('sys', const []).toList();
      final tool = events.whereType<ToolCallEvent>().single;
      expect(tool.name, 'play_music');
      expect(tool.args, {'query': 'jazz'});
    });
  });
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/agent_stream_test.dart --name ClaudeClient`
Expected: FAIL — the default adapter calls `ask()`, which posts non-streaming and doesn't match these SSE-driven expectations (or errors on the mock).

- [ ] **Step 3: Implement the override**

Add `import 'dart:convert';` at the top of `lib/agent.dart` if not present (it already imports `dart:convert`). Inside `class ClaudeClient`, add this method (e.g. after `ask`):

```dart
  @override
  Stream<AgentEvent> askStream(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async* {
    final request =
        http.Request('POST', Uri.parse('https://api.anthropic.com/v1/messages'))
          ..headers.addAll({
            'Content-Type': 'application/json',
            'x-api-key': apiKey,
            'anthropic-version': '2023-06-01',
          })
          ..body = jsonEncode({
            'model': model,
            'max_tokens': 120,
            'stream': true,
            'system': systemPrompt,
            'messages': history
                .map((m) => {'role': m.role, 'content': m.content})
                .toList(),
            if (tools.isNotEmpty) 'tools': _toolsJson(tools),
          });

    final res = await _http.send(request);
    if (res.statusCode != 200) {
      final body = await res.stream.bytesToString();
      throw Exception('Claude API ${res.statusCode}: $body');
    }

    String? toolName;
    final toolJson = StringBuffer();
    var inToolBlock = false;

    await for (final line
        in res.stream.transform(utf8.decoder).transform(const LineSplitter())) {
      if (!line.startsWith('data:')) continue;
      final data = line.substring(5).trim();
      if (data.isEmpty) continue;
      final evt = jsonDecode(data) as Map<String, dynamic>;
      switch (evt['type']) {
        case 'content_block_start':
          final block = evt['content_block'] as Map<String, dynamic>;
          if (block['type'] == 'tool_use') {
            inToolBlock = true;
            toolName = block['name'] as String;
            toolJson.clear();
          }
          break;
        case 'content_block_delta':
          final delta = evt['delta'] as Map<String, dynamic>;
          if (delta['type'] == 'text_delta') {
            yield TextDelta(delta['text'] as String);
          } else if (delta['type'] == 'input_json_delta') {
            toolJson.write(delta['partial_json'] as String);
          }
          break;
        case 'content_block_stop':
          if (inToolBlock && toolName != null) {
            final argsStr = toolJson.toString();
            final args = argsStr.isEmpty
                ? <String, dynamic>{}
                : (jsonDecode(argsStr) as Map).cast<String, dynamic>();
            yield ToolCallEvent(toolName, args);
            inToolBlock = false;
          }
          break;
      }
    }
  }
```

- [ ] **Step 4: Run test to verify it passes**

Run: `flutter test test/agent_stream_test.dart --name ClaudeClient`
Expected: PASS (2 tests).

- [ ] **Step 5: Commit**

```bash
git add lib/agent.dart test/agent_stream_test.dart
git commit -m "feat(agent): ClaudeClient.askStream SSE streaming"
```

---

## Task 6: `GeminiClient.askStream` — real SSE streaming (Part B)

**Files:**
- Modify: `lib/agent.dart`
- Test: `test/agent_stream_test.dart` (add a group)

**Interfaces:**
- Consumes: `AgentEvent`/`TextDelta`/`ToolCallEvent` (Task 4).
- Produces: `GeminiClient.askStream` override.

- [ ] **Step 1: Write the failing test**

Add to `test/agent_stream_test.dart`:

```dart
  group('GeminiClient.askStream', () {
    test('emits text deltas for a text reply', () async {
      final sse = [
        'data: {"candidates":[{"content":{"parts":[{"text":"Hi"}]}}]}',
        '',
        'data: {"candidates":[{"content":{"parts":[{"text":" friend."}]}}]}',
        '',
      ].join('\n');
      final client = GeminiClient(
        apiKey: 'k',
        httpClient: MockClient.streaming((req, body) async =>
            http.StreamedResponse(Stream.value(utf8.encode(sse)), 200)),
      );
      final events = await client
          .askStream('sys', [(role: 'user', content: 'hi')]).toList();
      expect(events.whereType<TextDelta>().map((e) => e.text).toList(),
          ['Hi', ' friend.']);
    });

    test('emits a tool call event for a functionCall part', () async {
      final sse = [
        'data: {"candidates":[{"content":{"parts":[{"functionCall":{"name":"play_music","args":{"query":"jazz"}}}]}}]}',
        '',
      ].join('\n');
      final client = GeminiClient(
        apiKey: 'k',
        httpClient: MockClient.streaming((req, body) async =>
            http.StreamedResponse(Stream.value(utf8.encode(sse)), 200)),
      );
      final events = await client.askStream('sys', const []).toList();
      final tool = events.whereType<ToolCallEvent>().single;
      expect(tool.name, 'play_music');
      expect(tool.args, {'query': 'jazz'});
    });
  });
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/agent_stream_test.dart --name GeminiClient`
Expected: FAIL — default adapter path doesn't match SSE expectations.

- [ ] **Step 3: Implement the override**

Inside `class GeminiClient`, add (e.g. after `ask`):

```dart
  @override
  Stream<AgentEvent> askStream(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async* {
    final request = http.Request(
      'POST',
      Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/$model:streamGenerateContent?alt=sse',
      ),
    )
      ..headers.addAll({
        'Content-Type': 'application/json',
        'x-goog-api-key': apiKey,
      })
      ..body = jsonEncode({
        'systemInstruction': {
          'parts': [
            {'text': systemPrompt},
          ],
        },
        'contents': history
            .map((m) => {
                  'role': m.role == 'assistant' ? 'model' : 'user',
                  'parts': [
                    {'text': m.content},
                  ],
                })
            .toList(),
        'generationConfig': {'maxOutputTokens': 120},
        if (tools.isNotEmpty)
          'tools': [
            {'functionDeclarations': _functionDeclarations(tools)},
          ],
      });

    final res = await _http.send(request);
    if (res.statusCode != 200) {
      final body = await res.stream.bytesToString();
      throw Exception('Gemini API ${res.statusCode}: $body');
    }

    await for (final line
        in res.stream.transform(utf8.decoder).transform(const LineSplitter())) {
      if (!line.startsWith('data:')) continue;
      final data = line.substring(5).trim();
      if (data.isEmpty) continue;
      final chunk = jsonDecode(data) as Map<String, dynamic>;
      final candidates = chunk['candidates'] as List?;
      if (candidates == null || candidates.isEmpty) continue;
      final content = candidates.first['content'] as Map<String, dynamic>?;
      if (content == null) continue;
      final parts =
          (content['parts'] as List?)?.cast<Map<String, dynamic>>() ?? const [];
      for (final part in parts) {
        if (part['functionCall'] != null) {
          final fc = part['functionCall'] as Map<String, dynamic>;
          yield ToolCallEvent(
            fc['name'] as String,
            ((fc['args'] as Map?) ?? const {}).cast<String, dynamic>(),
          );
        } else if (part['text'] != null) {
          yield TextDelta(part['text'] as String);
        }
      }
    }
  }
```

- [ ] **Step 4: Run test to verify it passes**

Run: `flutter test test/agent_stream_test.dart --name GeminiClient`
Expected: PASS (2 tests).

- [ ] **Step 5: Commit**

```bash
git add lib/agent.dart test/agent_stream_test.dart
git commit -m "feat(agent): GeminiClient.askStream SSE streaming"
```

---

## Task 7: `SentenceChunker` (Part B)

**Files:**
- Create: `lib/sentence_chunker.dart`
- Test: `test/sentence_chunker_test.dart`

**Interfaces:**
- Produces:
  - `class SentenceChunker { List<String> add(String delta); String? flush(); }`
  - `add` returns complete sentences newly available; `flush` returns the trailing partial sentence (or null) at stream end.

- [ ] **Step 1: Write the failing test**

```dart
// test/sentence_chunker_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/sentence_chunker.dart';

void main() {
  group('SentenceChunker', () {
    test('emits a sentence when a boundary is followed by whitespace', () {
      final c = SentenceChunker();
      expect(c.add('Hello there. How'), ['Hello there.']);
    });

    test('buffers the remainder until the next boundary', () {
      final c = SentenceChunker();
      c.add('Hello there. How');
      expect(c.add(' are you? Yes '), ['How are you?']);
    });

    test('splits multiple sentences within one delta', () {
      final c = SentenceChunker();
      expect(c.add('One. Two. Three'), ['One.', 'Two.']);
    });

    test('flush returns the trailing partial sentence', () {
      final c = SentenceChunker();
      c.add('All done');
      expect(c.flush(), 'All done');
    });

    test('flush returns null when nothing is buffered', () {
      final c = SentenceChunker();
      c.add('Done. ');
      expect(c.flush(), isNull);
    });

    test('does not split the robot name 6-7', () {
      final c = SentenceChunker();
      expect(c.add('I am 6-7! Cool. '), ['I am 6-7!', 'Cool.']);
    });

    test('does not split a decimal number', () {
      final c = SentenceChunker();
      expect(c.add('It is 3.5 degrees. Ok '), ['It is 3.5 degrees.']);
    });
  });
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/sentence_chunker_test.dart`
Expected: FAIL — `Not found: 'package:robot67/sentence_chunker.dart'`.

- [ ] **Step 3: Write minimal implementation**

```dart
// lib/sentence_chunker.dart

/// Accumulates streamed text deltas and hands back complete sentences as soon
/// as they finish, so speech can begin before the whole reply has generated.
///
/// A sentence ends at `.`/`!`/`?` **only when the next character is
/// whitespace** — this both waits for more input when a boundary char is the
/// last thing seen so far, and avoids splitting inside numbers like `3.5` or
/// the robot's own written name. The trailing partial sentence is returned by
/// [flush] when the stream ends.
class SentenceChunker {
  final StringBuffer _buffer = StringBuffer();

  List<String> add(String delta) {
    _buffer.write(delta);
    final text = _buffer.toString();
    final out = <String>[];
    var start = 0;
    for (var i = 0; i < text.length; i++) {
      final c = text[i];
      if ((c == '.' || c == '!' || c == '?') &&
          i + 1 < text.length &&
          _isWhitespace(text[i + 1])) {
        final sentence = text.substring(start, i + 1).trim();
        if (sentence.isNotEmpty) out.add(sentence);
        start = i + 1;
      }
    }
    final remainder = text.substring(start);
    _buffer
      ..clear()
      ..write(remainder);
    return out;
  }

  String? flush() {
    final remainder = _buffer.toString().trim();
    _buffer.clear();
    return remainder.isEmpty ? null : remainder;
  }

  bool _isWhitespace(String c) =>
      c == ' ' || c == '\n' || c == '\t' || c == '\r';
}
```

- [ ] **Step 4: Run test to verify it passes**

Run: `flutter test test/sentence_chunker_test.dart`
Expected: PASS (7 tests).

- [ ] **Step 5: Commit**

```bash
git add lib/sentence_chunker.dart test/sentence_chunker_test.dart
git commit -m "feat(speech): add SentenceChunker for streamed TTS"
```

---

## Task 8: `Agent67.requestReplyStream` (Part B)

**Files:**
- Modify: `lib/agent.dart`
- Test: `test/agent_stream_test.dart` (add a group)

**Interfaces:**
- Consumes: `askStream` (Tasks 4–6).
- Produces: `Stream<AgentEvent> Agent67.requestReplyStream(String userText)` — forwards the LLM event stream with the tentative turn history; does **not** touch stored history (same contract as `requestReply`).

- [ ] **Step 1: Write the failing test**

Add to `test/agent_stream_test.dart`:

```dart
class _EventFake extends LlmClient {
  _EventFake(this.events);
  final List<AgentEvent> events;
  List<ChatMessage>? lastHistory;
  @override
  Future<AgentReply> ask(String systemPrompt, List<ChatMessage> history,
          {List<ToolDef> tools = const []}) async =>
      TextReply('unused');
  @override
  Stream<AgentEvent> askStream(String systemPrompt, List<ChatMessage> history,
      {List<ToolDef> tools = const []}) async* {
    lastHistory = history;
    for (final e in events) {
      yield e;
    }
  }
}

// ... inside main():
  group('Agent67.requestReplyStream', () {
    test('forwards events and sends the new user message as history', () async {
      final llm = _EventFake([TextDelta('Hi'), TextDelta(' there.')]);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);
      final events = await agent.requestReplyStream('hello').toList();
      expect(events.whereType<TextDelta>().map((e) => e.text).toList(),
          ['Hi', ' there.']);
      expect(llm.lastHistory, [(role: 'user', content: 'hello')]);
    });

    test('does not record history on its own', () async {
      final llm = _EventFake([TextDelta('Hi')]);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);
      await agent.requestReplyStream('hello').toList();
      expect(agent.history, isEmpty);
    });
  });
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/agent_stream_test.dart --name requestReplyStream`
Expected: FAIL — `requestReplyStream` undefined.

- [ ] **Step 3: Implement the method**

In `class Agent67`, add after `requestReply`:

```dart
  /// Streaming counterpart to [requestReply]: forwards the model's [AgentEvent]
  /// stream for the tentative turn history, so the caller can speak sentences
  /// as they arrive. Does not touch stored history — call [completeTurn] once
  /// the actual spoken text is known.
  Stream<AgentEvent> requestReplyStream(String userText) {
    final turnHistory = [..._history, (role: 'user', content: userText)];
    return llm.askStream(systemPrompt, turnHistory, tools: tools);
  }
```

- [ ] **Step 4: Run test to verify it passes**

Run: `flutter test test/agent_stream_test.dart --name requestReplyStream`
Expected: PASS (2 tests).

- [ ] **Step 5: Commit**

```bash
git add lib/agent.dart test/agent_stream_test.dart
git commit -m "feat(agent): Agent67.requestReplyStream"
```

---

## Task 9: Wire streaming speech into the turn handler (`main.dart`)

This task is widget/integration wiring (no unit test — verified by `flutter analyze`, `flutter test`, and manual on-device checks). It replaces the whole-reply `speak()` with sentence-by-sentence speech and reworks idle handling.

**Files:**
- Modify: `lib/main.dart`

**Interfaces:**
- Consumes: `SentenceChunker` (Task 7); `Agent67.requestReplyStream`, `TextDelta`, `ToolCallEvent` (Tasks 4–8); existing `_runTool`, `spotifyConfirmation`, `prepareForSpeech`, `_applyVoiceSettings`, `_goIdle`, `_setError`.

- [ ] **Step 1: Add imports and a barge-in flag**

Add near the other project imports in `lib/main.dart`:

```dart
import 'sentence_chunker.dart';
```

Add a field next to the other `_Home67State` state fields:

```dart
  // Set true by a barge-in tap during a turn so the streaming loop stops
  // speaking/consuming instead of continuing to the next queued sentence.
  bool _turnCancelled = false;
```

- [ ] **Step 2: Stop the per-utterance completion handler from forcing idle**

In `_initTts`, replace the completion handler so idle is driven explicitly by the streaming loop (a per-sentence completion must NOT flip the app back to idle mid-reply):

```dart
    _tts.setCompletionHandler(() {
      // Idle is now driven explicitly at the end of a turn in `_sendToClaude`
      // (a streamed reply speaks several utterances, each of which fires this).
    });
```

Leave the existing `setCancelHandler(() { if (mounted) _goIdle(); })` and `setStartHandler(...)` as they are.

- [ ] **Step 3: Set barge-in flag when tapping during speech**

In `_onMicTap`, update the `speaking` case:

```dart
      case AppState.speaking:
        _turnCancelled = true;
        await _tts.stop();
        _goIdle();
        return;
```

- [ ] **Step 4: Replace `_sendToClaude` with the streaming version**

Replace the entire `_sendToClaude` method with:

```dart
  Future<void> _sendToClaude(String text) async {
    await _stt.stop();
    setState(() => _state = AppState.processing);
    _turnCancelled = false;

    try {
      await _applyVoiceSettings();
      // Each sentence is spoken with its own awaited speak() call; awaiting
      // completion serializes them so they play in natural order.
      await _tts.awaitSpeakCompletion(true);

      _agentStopwatch
        ..reset()
        ..start();

      final chunker = SentenceChunker();
      final spoken = StringBuffer();
      var spokeAnything = false;

      await for (final event in _agent.requestReplyStream(text)) {
        if (_turnCancelled || !mounted) return;

        if (event is ToolCallEvent) {
          // Tool turn: stop streaming text; run the tool and speak the
          // app-templated confirmation built from its result (WS15: tool turns
          // are not streamed).
          if (_agentStopwatch.isRunning) {
            _agentStopwatch.stop();
            _agentMs = _agentStopwatch.elapsedMilliseconds;
          }
          final confirmation = await _runTool(event.name, event.args);
          if (_turnCancelled || !mounted) return;
          setState(() {
            _response = confirmation;
            _state = AppState.speaking;
          });
          _agent.completeTurn(text, confirmation);
          _ttsStopwatch
            ..reset()
            ..start();
          await _tts.speak(prepareForSpeech(confirmation));
          if (_turnCancelled || !mounted) return;
          _goIdle();
          return;
        }

        // Text turn: feed the delta into the chunker and speak whole sentences.
        final delta = (event as TextDelta).text;
        if (_agentStopwatch.isRunning) {
          _agentStopwatch.stop();
          _agentMs = _agentStopwatch.elapsedMilliseconds;
        }
        for (final sentence in chunker.add(delta)) {
          spokeAnything =
              await _speakStreamedSentence(sentence, spoken, spokeAnything);
          if (_turnCancelled || !mounted) return;
        }
      }

      // Stream ended: speak the final partial sentence, if any.
      final tail = chunker.flush();
      if (tail != null) {
        spokeAnything =
            await _speakStreamedSentence(tail, spoken, spokeAnything);
        if (_turnCancelled || !mounted) return;
      }

      _agent.completeTurn(text, spoken.toString());
      _goIdle();
    } catch (e) {
      _setError('Connection error — check internet.');
    }
  }

  /// Speaks one streamed sentence, flipping to the speaking state and starting
  /// the TTS latency stopwatch on the first one. Returns the updated
  /// "have we spoken anything yet" flag.
  Future<bool> _speakStreamedSentence(
    String sentence,
    StringBuffer spoken,
    bool spokeAnything,
  ) async {
    if (!spokeAnything) {
      _ttsStopwatch
        ..reset()
        ..start();
      setState(() => _state = AppState.speaking);
    }
    if (spoken.isNotEmpty) spoken.write(' ');
    spoken.write(sentence);
    setState(() => _response = spoken.toString());
    await _tts.speak(prepareForSpeech(sentence));
    return true;
  }
```

- [ ] **Step 5: Verify analysis and the full suite pass**

Run: `flutter analyze`
Expected: no new errors. (`_transcript`/`_response` remain used by the UI.)

Run: `flutter test`
Expected: PASS — the whole suite (Tasks 1–8 plus all pre-existing tests).

- [ ] **Step 6: Manual on-device verification**

Run: `flutter run --dart-define-from-file=dart_defines.env`
Check, watching `[Latency]` logs:
- A normal question: 6-7 starts speaking the first sentence noticeably sooner than before, and the rest follows smoothly without gaps or repeats.
- A music request ("play some jazz"): the tool still runs and the templated confirmation is spoken once (not streamed).
- Barge-in: tapping the face while 6-7 is talking stops it immediately and does not resume the next sentence.
- After a turn finishes, the app returns to idle (and the wake word re-arms).

- [ ] **Step 7: Commit**

```bash
git add lib/main.dart
git commit -m "feat(speech): stream plain-text replies sentence-by-sentence to TTS"
```

---

## Self-review notes (for the executor)

- **Spec coverage:** locale fix (Task 3 Step 4), local-first + `(online)` labels (Tasks 1, 3), persistence (Tasks 2, 3), `askStream` seam + both clients (Tasks 4–6), `SentenceChunker` (Task 7), `requestReplyStream` (Task 8), streaming consumer + idle/barge-in/latency-mark (Task 9), tool turns non-streamed (Task 9 Step 4). All covered.
- **Known v1 limitation (matches spec):** if a provider emits leading text *before* a `tool_use` block, those sentences are spoken but only the tool confirmation is recorded in history. This app's prompts/tools don't do that; streamed spoken-preamble-plus-tool is explicitly out of scope.
- **On-device caveats to watch:** the exact network-flag key(s) from `FlutterTts.getVoices` are unverified — the `[TTS] getVoices raw:` log confirms them; the name heuristic is the fallback. `awaitSpeakCompletion(true)` + queued `speak()` ordering should be confirmed on the Pixel during Task 9 Step 6.
```
