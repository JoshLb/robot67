# WS17 — Feedback Loop (turn journal + insight digest): Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Give Josh an `adb pull`-able record of what E and Moo actually ask 6-7 — per-turn behavioural metadata plus LLM-derived aggregate pattern lines — without ever persisting a transcript.

**Architecture:** A new `lib/journal.dart` holds a `Journal` controller behind a `JournalSink` seam (same pattern as `LlmClient` / `SpotifyRemote`). Every turn appends metadata-only JSON to `turns.jsonl` and buffers the transcript **in RAM only**; every 10 turns a fire-and-forget rollup sends the buffered turns to a **pinned Haiku client** (independent of the Claude/Gemini toggle) and appends 3-6 sanitized pattern lines to `insights.jsonl`. The buffer is cleared the instant a rollup fires, so no failure path can leave transcripts in memory.

**Tech Stack:** Flutter / Dart 3, `http` (via existing `ClaudeClient`), new dependency `path_provider: ^2.1.0`. No platform-channel code, no manifest permissions.

**Spec:** `docs/superpowers/specs/2026-07-27-ws17-feedback-loop-design.md`

## Global Constraints

- **Transcripts never reach the sink.** Not in `turns.jsonl`, not in `insights.jsonl`, not on any error path. This is the core privacy property; every other decision falls out of it.
- **No retry queue of unsummarised transcripts.** A failed rollup retries **once in-flight**, then the batch is dropped forever. A queue would recreate the durable transcript store this design exists to avoid.
- **Journalling is strictly subordinate to the conversation.** No journal method may ever throw into `_sendToClaude`. No `setState` from any journal path. `Journal` holds no reference to the widget.
- **The rollup model is pinned to Haiku** (`claude-haiku-4-5-20251001`), constructed separately from `Agent67`'s swappable client. Flipping the settings-sheet toggle must not change what the digest looks like, or week-over-week comparisons stop meaning anything.
- **Append-only.** Nothing already written is ever rewritten.
- **Entries are unattributed** — no kid label anywhere.
- **Pure domain code never imports `package:flutter`.** `lib/journal.dart` may import `dart:io`, `dart:convert`, `dart:async`, `package:path_provider`, and `agent.dart` — but not `package:flutter/*`.
- **Insight line cap is 120 characters**, measured *after* quote-stripping.
- **Rollup fires every 10 turns** (`turnsPerRollup` default `10`).
- Run `flutter test` and `flutter analyze` before every commit. **`flutter test` must be fully green.** `flutter analyze` has a **pre-existing baseline of 13 issues** on `main` (in `lib/main.dart`, `lib/spotify.dart`, `test/agent_test.dart`, `test/face_test.dart`, `test/spotify_test.dart`) — these are out of scope for WS17. The bar is: **introduce no new analyzer issue, and none in a file you touched.** Do not "fix" the baseline; it is noise for a reviewer trying to see your diff.
- Follow the repo seam pattern: pure functions and fakeable interfaces, no mocking framework.

## File structure

**Create**

| File | Responsibility |
|---|---|
| `lib/journal.dart` | Everything WS17: rollup prompt constant, pure encoders/sanitizer, `JournalSink` seam, `Journal` controller, `FileJournalSink`. |
| `test/journal_test.dart` | All WS17 unit tests, against fakes. |

**Modify**

| File | Change |
|---|---|
| `lib/agent.dart` | `ClaudeClient` gains a `maxTokens` constructor param (default `120`). |
| `test/agent_test.dart` | One test that `maxTokens` reaches the wire body. |
| `lib/main.dart` | Build pinned Haiku client + `Journal`; call `recordTurn` / `recordBargeIn`; maintain turn counter and trigger source. |
| `pubspec.yaml` | Add `path_provider: ^2.1.0`. |

`journal.dart` stays one file: it is one responsibility (journalling), and it matches how `spotify.dart` already holds tool defs + controller + remote together.

## Task dependency order

Tasks 1 and 2 are independent of each other and of everything else. 3 needs 1. 4 needs 3. 5 is independent. 6 needs all.

---

### Task 1: Rollup prompt, sanitizer, and row encoders (pure)

Pure functions and constants only — no I/O, no LLM, no Flutter. Everything else in this plan builds on these names.

**Files:**
- Create: `lib/journal.dart`
- Test: `test/journal_test.dart`

**Interfaces:**
- Consumes: nothing.
- Produces:
  - `const String kRollupPrompt`
  - `const int kMaxInsightLineChars = 120`
  - `String? sanitizeInsightLine(String line)` — returns `null` to mean "reject this line"
  - `String encodeTurnRow({required DateTime at, required int index, required String trigger, required int sttMs, required int agentMs, required int ttsMs, String? tool, required String outcome, required int charsIn, required int charsOut, required bool repeat})`
  - `String encodeBargeInRow({required DateTime at, required int index})`
  - `String encodeInsightRow({required DateTime at, required int from, required int to, required List<String> lines})`

- [ ] **Step 1: Write the failing tests**

Create `test/journal_test.dart`:

```dart
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/journal.dart';

void main() {
  group('sanitizeInsightLine', () {
    test('passes an ordinary pattern line through unchanged', () {
      expect(
        sanitizeInsightLine('four science questions, two about sharks'),
        'four science questions, two about sharks',
      );
    });

    test('strips straight and curly quote characters', () {
      expect(
        sanitizeInsightLine('asked "why is the sky blue" twice'),
        'asked why is the sky blue twice',
      );
      expect(
        sanitizeInsightLine('“deep sea” came up in three turns'),
        'deep sea came up in three turns',
      );
      expect(
        sanitizeInsightLine("used the word 'gigantic' a lot"),
        'used the word gigantic a lot',
      );
    });

    test('rejects a line longer than the cap, measured after stripping', () {
      final long = 'x' * (kMaxInsightLineChars + 1);
      expect(sanitizeInsightLine(long), isNull);
    });

    test('accepts a line exactly at the cap', () {
      final atCap = 'x' * kMaxInsightLineChars;
      expect(sanitizeInsightLine(atCap), atCap);
    });

    test('measures length after stripping, not before', () {
      // 120 real chars plus 4 quotes = 124 raw, 120 stripped -> accepted.
      final padded = '""${'x' * kMaxInsightLineChars}""';
      expect(sanitizeInsightLine(padded), 'x' * kMaxInsightLineChars);
    });

    test('rejects a line that is empty or only whitespace/quotes', () {
      expect(sanitizeInsightLine(''), isNull);
      expect(sanitizeInsightLine('   '), isNull);
      expect(sanitizeInsightLine('""'), isNull);
    });

    test('trims surrounding whitespace', () {
      expect(sanitizeInsightLine('  two follow-ups  '), 'two follow-ups');
    });
  });

  group('row encoders', () {
    final at = DateTime.utc(2026, 7, 27, 14, 3, 12);

    test('encodeTurnRow emits the documented turn shape', () {
      final row = jsonDecode(encodeTurnRow(
        at: at,
        index: 42,
        trigger: 'tap',
        sttMs: 1800,
        agentMs: 900,
        ttsMs: 300,
        tool: 'play_music',
        outcome: 'ok',
        charsIn: 34,
        charsOut: 128,
        repeat: false,
      )) as Map<String, dynamic>;

      expect(row, {
        't': '2026-07-27T14:03:12Z',
        'i': 42,
        'trigger': 'tap',
        'stt_ms': 1800,
        'agent_ms': 900,
        'tts_ms': 300,
        'tool': 'play_music',
        'outcome': 'ok',
        'chars_in': 34,
        'chars_out': 128,
        'repeat': false,
      });
    });

    test('encodeTurnRow carries a null tool through as null', () {
      final row = jsonDecode(encodeTurnRow(
        at: at,
        index: 1,
        trigger: 'wake',
        sttMs: 0,
        agentMs: 0,
        ttsMs: 0,
        tool: null,
        outcome: 'error',
        charsIn: 0,
        charsOut: 0,
        repeat: true,
      )) as Map<String, dynamic>;

      expect(row['tool'], isNull);
      expect(row['trigger'], 'wake');
      expect(row['outcome'], 'error');
      expect(row['repeat'], isTrue);
    });

    test('encodeTurnRow normalises a local timestamp to UTC seconds', () {
      final local = DateTime.utc(2026, 7, 27, 14, 3, 12, 456).toLocal();
      final row = jsonDecode(encodeTurnRow(
        at: local,
        index: 1,
        trigger: 'tap',
        sttMs: 0,
        agentMs: 0,
        ttsMs: 0,
        outcome: 'ok',
        charsIn: 0,
        charsOut: 0,
        repeat: false,
      )) as Map<String, dynamic>;

      expect(row['t'], '2026-07-27T14:03:12Z');
    });

    test('encodeBargeInRow emits the correlated marker shape', () {
      final row = jsonDecode(encodeBargeInRow(at: at, index: 42))
          as Map<String, dynamic>;
      expect(row, {'t': '2026-07-27T14:03:12Z', 'i': 42, 'event': 'barge_in'});
    });

    test('encodeInsightRow emits the documented insight shape', () {
      final row = jsonDecode(encodeInsightRow(
        at: at,
        from: 40,
        to: 49,
        lines: ['four science questions', 'one five-turn chain'],
      )) as Map<String, dynamic>;

      expect(row, {
        't': '2026-07-27T14:03:12Z',
        'from': 40,
        'to': 49,
        'lines': ['four science questions', 'one five-turn chain'],
      });
    });

    test('every encoder emits exactly one line with no embedded newline', () {
      expect(encodeTurnRow(
        at: at, index: 1, trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0,
        outcome: 'ok', charsIn: 0, charsOut: 0, repeat: false,
      ), isNot(contains('\n')));
      expect(encodeBargeInRow(at: at, index: 1), isNot(contains('\n')));
      expect(
        encodeInsightRow(at: at, from: 0, to: 9, lines: ['a', 'b']),
        isNot(contains('\n')),
      );
    });
  });

  group('kRollupPrompt', () {
    test('carries the redaction rules the digest depends on', () {
      expect(kRollupPrompt, contains('Never quote the child'));
      expect(kRollupPrompt, contains('Never include names'));
      expect(kRollupPrompt, contains('Do not invent'));
    });
  });
}
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `flutter test test/journal_test.dart`
Expected: FAIL — `Error: Couldn't resolve the package 'robot67' ... journal.dart` / "Target of URI doesn't exist".

- [ ] **Step 3: Write the implementation**

Create `lib/journal.dart`:

```dart
import 'dart:convert';

/// WS17 — the turn journal and insight digest.
///
/// Two append-only JSONL files live under the app's external files dir so
/// `adb pull` can read them with no `run-as` and no root:
///
///   turns.jsonl    — one metadata row per turn, plus barge-in markers
///   insights.jsonl — one row per rollup, holding aggregate pattern lines
///
/// Neither file ever contains a transcript. Transcripts live in RAM for the
/// length of one rollup window and are discarded — on success and on failure.

// ── The rollup prompt — this is feature B; everything else is plumbing ───────
//
// Kept as a versioned constant so a change to the digest's character shows up
// in git history rather than being invisible.
const String kRollupPrompt = '''
You are analysing a batch of conversation turns between a voice robot and a
child, to help the robot's builder understand what kids ask it and how the
conversations go.

Output 3-6 short lines. Each line states an aggregate pattern across the batch.

Rules:
- Never quote the child. Never reproduce a question or statement verbatim.
- Never include names, places, schools, or anything identifying.
- Describe shape and topic, not content: how many questions, on what subjects,
  how deep the follow-ups went, where the robot clearly missed.
- Note engagement signals: did they go deeper, change subject, repeat
  themselves, or give up?
- If the batch shows nothing notable, say so in one line. Do not invent
  patterns to fill space.
- Output only the lines, one per line. No preamble, no numbering, no headers.
''';

/// Longest insight line kept, measured after quote-stripping. A genuine
/// pattern line is short; a smuggled verbatim quote is long.
const int kMaxInsightLineChars = 120;

/// Straight and curly quotes, plus backtick.
final RegExp _quoteChars = RegExp('["\'‘’“”`]');

/// Cheap backstop against a model that ignores the "never quote" rule.
///
/// This is a guard against model sloppiness, **not** against an adversarial
/// model — the model itself is the real redaction boundary, which is a soft
/// guarantee. Returns null for a line that should not be written at all.
String? sanitizeInsightLine(String line) {
  final stripped = line.replaceAll(_quoteChars, '').trim();
  if (stripped.isEmpty) return null;
  if (stripped.length > kMaxInsightLineChars) return null;
  return stripped;
}

/// UTC, second precision — `2026-07-27T14:03:12Z`.
String _isoSeconds(DateTime at) =>
    at.toUtc().toIso8601String().replaceFirst(RegExp(r'\.\d+'), '');

/// One completed turn. Metadata only — [charsIn]/[charsOut] are length
/// proxies, never content.
String encodeTurnRow({
  required DateTime at,
  required int index,
  required String trigger, // 'tap' | 'wake'
  required int sttMs,
  required int agentMs,
  required int ttsMs,
  String? tool, // 'play_music' | 'control_playback' | null
  required String outcome, // 'ok' | 'error'
  required int charsIn,
  required int charsOut,
  required bool repeat,
}) =>
    jsonEncode({
      't': _isoSeconds(at),
      'i': index,
      'trigger': trigger,
      'stt_ms': sttMs,
      'agent_ms': agentMs,
      'tts_ms': ttsMs,
      'tool': tool,
      'outcome': outcome,
      'chars_in': charsIn,
      'chars_out': charsOut,
      'repeat': repeat,
    });

/// A barge-in: the kid cut 6-7 off mid-sentence. Written as its own row
/// correlated by [index], because it happens *after* the turn row is written.
String encodeBargeInRow({required DateTime at, required int index}) =>
    jsonEncode({'t': _isoSeconds(at), 'i': index, 'event': 'barge_in'});

/// One rollup's worth of aggregate pattern lines, covering turns
/// [from]..[to] inclusive.
String encodeInsightRow({
  required DateTime at,
  required int from,
  required int to,
  required List<String> lines,
}) =>
    jsonEncode({
      't': _isoSeconds(at),
      'from': from,
      'to': to,
      'lines': lines,
    });
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `flutter test test/journal_test.dart`
Expected: PASS (all tests in the three groups).

- [ ] **Step 5: Verify analysis is clean**

Run: `flutter analyze`
Expected: no issue naming a file you touched. A pre-existing baseline of 13 issues in other files is expected and must be left alone.

- [ ] **Step 6: Commit**

```bash
git add lib/journal.dart test/journal_test.dart
git commit -m "feat(journal): rollup prompt, insight sanitizer, and JSONL row encoders"
```

---

### Task 2: `ClaudeClient` gains a configurable `maxTokens`

`ClaudeClient` hardcodes `'max_tokens': 120`, sized for a short spoken reply. The rollup expects ~150 output tokens across 3-6 lines and would be silently truncated mid-line. This task is independent of the rest of WS17.

**Files:**
- Modify: `lib/agent.dart` (the `ClaudeClient` constructor and its `ask` body)
- Test: `test/agent_test.dart`

**Interfaces:**
- Consumes: nothing.
- Produces: `ClaudeClient({required String apiKey, String model, int maxTokens, http.Client? httpClient})` with `maxTokens` defaulting to `120`, exposed as `final int maxTokens`.

- [ ] **Step 1: Write the failing test**

Append inside the existing top-level `void main() { ... }` in `test/agent_test.dart`, as a new group:

```dart
  group('ClaudeClient maxTokens', () {
    test('defaults to 120 on the wire', () async {
      late Map<String, dynamic> sent;
      final client = ClaudeClient(
        apiKey: 'k',
        httpClient: MockClient((req) async {
          sent = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'content': [
                {'type': 'text', 'text': 'hi'},
              ],
            }),
            200,
          );
        }),
      );

      await client.ask('sys', [(role: 'user', content: 'hello')]);

      expect(sent['max_tokens'], 120);
    });

    test('sends the configured maxTokens when overridden', () async {
      late Map<String, dynamic> sent;
      final client = ClaudeClient(
        apiKey: 'k',
        maxTokens: 300,
        httpClient: MockClient((req) async {
          sent = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'content': [
                {'type': 'text', 'text': 'hi'},
              ],
            }),
            200,
          );
        }),
      );

      await client.ask('sys', [(role: 'user', content: 'hello')]);

      expect(sent['max_tokens'], 300);
    });
  });
```

`test/agent_test.dart` already imports `dart:convert`, `package:http/http.dart as http`, and `package:http/testing.dart` — no new imports are needed.

- [ ] **Step 2: Run the test to verify it fails**

Run: `flutter test test/agent_test.dart --plain-name "sends the configured maxTokens when overridden"`
Expected: FAIL — "No named parameter with the name 'maxTokens'".

- [ ] **Step 3: Write the implementation**

In `lib/agent.dart`, change the `ClaudeClient` constructor and fields:

```dart
class ClaudeClient implements LlmClient {
  ClaudeClient({
    required this.apiKey,
    this.model = 'claude-haiku-4-5-20251001',
    this.maxTokens = 120,
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final String apiKey;
  final String model;

  /// Output cap. The conversational default is short on purpose; the WS17
  /// rollup client raises it, because a truncated digest line is worse than
  /// a slightly more expensive one.
  final int maxTokens;

  final http.Client _http;
```

and in `ask`'s `jsonEncode({...})` body, replace the hardcoded line:

```dart
        'max_tokens': maxTokens,
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `flutter test test/agent_test.dart`
Expected: PASS — the two new tests plus every pre-existing `agent_test.dart` test.

- [ ] **Step 5: Verify analysis is clean**

Run: `flutter analyze`
Expected: no issue naming a file you touched. A pre-existing baseline of 13 issues in other files is expected and must be left alone.

- [ ] **Step 6: Commit**

```bash
git add lib/agent.dart test/agent_test.dart
git commit -m "feat(agent): make ClaudeClient max_tokens configurable"
```

---

### Task 3: `JournalSink` seam, `recordTurn`, and `recordBargeIn`

Metadata journalling end to end, against a fake sink. The rollup is **not** built in this task — the RAM buffer simply accumulates. `turnsPerRollup` is still accepted and stored so Task 4 can act on it.

**Files:**
- Modify: `lib/journal.dart`
- Test: `test/journal_test.dart`

**Interfaces:**
- Consumes (Task 1): `encodeTurnRow`, `encodeBargeInRow`.
- Produces:
  - `abstract class JournalSink` with `Future<void> appendTurn(String jsonLine)` and `Future<void> appendInsight(String jsonLine)`
  - `class Journal` with constructor `Journal({required JournalSink sink, required LlmClient llm, int turnsPerRollup = 10})`
  - `Future<void> recordTurn({required int index, required String transcript, required String reply, required String trigger, required int sttMs, required int agentMs, required int ttsMs, String? tool, required String outcome})`
  - `Future<void> recordBargeIn(int turnIndex)`
  - `int get bufferedTurns` — visible for testing the privacy guarantee

- [ ] **Step 1: Write the failing tests**

Add these imports at the top of `test/journal_test.dart` (alongside the existing ones):

```dart
import 'package:robot67/agent.dart';
```

Add these fakes above `void main()` in `test/journal_test.dart`:

```dart
class FakeJournalSink implements JournalSink {
  final List<String> turns = [];
  final List<String> insights = [];

  /// All lines this sink has ever seen, for the "no transcript ever reaches
  /// the sink" assertion.
  List<String> get all => [...turns, ...insights];

  @override
  Future<void> appendTurn(String jsonLine) async => turns.add(jsonLine);

  @override
  Future<void> appendInsight(String jsonLine) async => insights.add(jsonLine);
}

class ThrowingJournalSink implements JournalSink {
  @override
  Future<void> appendTurn(String jsonLine) async => throw Exception('disk full');

  @override
  Future<void> appendInsight(String jsonLine) async =>
      throw Exception('disk full');
}

/// Returns a fixed text reply and records what it was asked.
class FakeLlm implements LlmClient {
  FakeLlm(this.reply);
  final String reply;
  final List<String> systemPrompts = [];
  final List<List<ChatMessage>> histories = [];
  final List<List<ToolDef>> toolsSeen = [];
  int calls = 0;

  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    calls++;
    systemPrompts.add(systemPrompt);
    histories.add(history);
    toolsSeen.add(tools);
    return TextReply(reply);
  }
}

/// Helper: drive [journal] through [n] turns with distinct transcripts.
Future<void> pumpTurns(Journal journal, int n, {int startIndex = 0}) async {
  for (var k = 0; k < n; k++) {
    await journal.recordTurn(
      index: startIndex + k,
      transcript: 'why is the sky blue number $k',
      reply: 'because of scattering number $k',
      trigger: 'tap',
      sttMs: 100,
      agentMs: 200,
      ttsMs: 300,
      outcome: 'ok',
    );
  }
}
```

Add this group inside `void main()`:

```dart
  group('Journal.recordTurn', () {
    test('appends exactly one correctly-shaped row per turn', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a line'),
        turnsPerRollup: 100, // never fires in this group
      );

      await journal.recordTurn(
        index: 7,
        transcript: 'tell me about sharks',
        reply: 'sharks are fish!',
        trigger: 'wake',
        sttMs: 1800,
        agentMs: 900,
        ttsMs: 300,
        tool: 'play_music',
        outcome: 'ok',
      );

      expect(sink.turns, hasLength(1));
      final row = jsonDecode(sink.turns.single) as Map<String, dynamic>;
      expect(row['i'], 7);
      expect(row['trigger'], 'wake');
      expect(row['stt_ms'], 1800);
      expect(row['agent_ms'], 900);
      expect(row['tts_ms'], 300);
      expect(row['tool'], 'play_music');
      expect(row['outcome'], 'ok');
      expect(row['chars_in'], 'tell me about sharks'.length);
      expect(row['chars_out'], 'sharks are fish!'.length);
      expect(row['repeat'], isFalse);
    });

    test('writes no transcript or reply text into the row', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await journal.recordTurn(
        index: 0,
        transcript: 'tell me about sharks',
        reply: 'sharks are fish',
        trigger: 'tap',
        sttMs: 0,
        agentMs: 0,
        ttsMs: 0,
        outcome: 'ok',
      );

      expect(sink.turns.single, isNot(contains('sharks')));
      expect(sink.turns.single, isNot(contains('tell me')));
    });

    test('flags repeat when the transcript matches the previous turn', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      for (var i = 0; i < 2; i++) {
        await journal.recordTurn(
          index: i,
          transcript: 'What is a shark?',
          reply: 'a fish',
          trigger: 'tap',
          sttMs: 0,
          agentMs: 0,
          ttsMs: 0,
          outcome: 'ok',
        );
      }

      final first = jsonDecode(sink.turns[0]) as Map<String, dynamic>;
      final second = jsonDecode(sink.turns[1]) as Map<String, dynamic>;
      expect(first['repeat'], isFalse);
      expect(second['repeat'], isTrue);
    });

    test('repeat detection ignores case and surrounding whitespace', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await journal.recordTurn(
        index: 0, transcript: 'What is a shark?', reply: 'r',
        trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0, outcome: 'ok',
      );
      await journal.recordTurn(
        index: 1, transcript: '  what is a SHARK?  ', reply: 'r',
        trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0, outcome: 'ok',
      );

      expect((jsonDecode(sink.turns[1]) as Map)['repeat'], isTrue);
    });

    test('a different transcript clears the repeat flag again', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await journal.recordTurn(
        index: 0, transcript: 'same', reply: 'r',
        trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0, outcome: 'ok',
      );
      await journal.recordTurn(
        index: 1, transcript: 'same', reply: 'r',
        trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0, outcome: 'ok',
      );
      await journal.recordTurn(
        index: 2, transcript: 'different now', reply: 'r',
        trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0, outcome: 'ok',
      );

      expect((jsonDecode(sink.turns[2]) as Map)['repeat'], isFalse);
    });

    test('a sink that throws does not propagate out of recordTurn', () async {
      final journal = Journal(
        sink: ThrowingJournalSink(),
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await expectLater(
        journal.recordTurn(
          index: 0, transcript: 't', reply: 'r',
          trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0, outcome: 'ok',
        ),
        completes,
      );
    });

    test('a failed metadata write still buffers the turn for rollup', () async {
      final journal = Journal(
        sink: ThrowingJournalSink(),
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await pumpTurns(journal, 3);

      expect(journal.bufferedTurns, 3);
    });
  });

  group('Journal.recordBargeIn', () {
    test('appends a correlated row carrying the same turn index', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await journal.recordTurn(
        index: 42, transcript: 't', reply: 'r',
        trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0, outcome: 'ok',
      );
      await journal.recordBargeIn(42);

      expect(sink.turns, hasLength(2));
      final marker = jsonDecode(sink.turns[1]) as Map<String, dynamic>;
      expect(marker['i'], 42);
      expect(marker['event'], 'barge_in');
    });

    test('does not propagate a sink failure', () async {
      final journal = Journal(
        sink: ThrowingJournalSink(),
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await expectLater(journal.recordBargeIn(1), completes);
    });

    test('does not add anything to the rollup buffer', () async {
      final journal = Journal(
        sink: FakeJournalSink(),
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await journal.recordBargeIn(1);

      expect(journal.bufferedTurns, 0);
    });
  });
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `flutter test test/journal_test.dart`
Expected: FAIL — "Undefined name 'JournalSink'" / "Method not found: 'Journal'".

- [ ] **Step 3: Write the implementation**

Add to the top of `lib/journal.dart`, below the existing `import 'dart:convert';`:

```dart
import 'agent.dart';
```

Append to `lib/journal.dart`:

```dart
// ── JournalSink — the file-I/O seam ──────────────────────────────────────────

/// Where journal lines go. Abstracted purely so [Journal] is testable without
/// touching the filesystem — the same seam pattern as `SpotifyRemote` and
/// `LlmClient`.
abstract class JournalSink {
  Future<void> appendTurn(String jsonLine);
  Future<void> appendInsight(String jsonLine);
}

/// One buffered turn, held in RAM only, never written anywhere.
typedef _BufferedTurn = ({String transcript, String reply});

// ── Journal — per-turn metadata now, aggregate insight every N turns ────────

class Journal {
  Journal({
    required this.sink,
    required this.llm,
    this.turnsPerRollup = 10,
  });

  final JournalSink sink;

  /// A **pinned** client — deliberately not `Agent67`'s swappable one, so
  /// flipping the Claude/Gemini toggle cannot change what the digest looks
  /// like week over week.
  final LlmClient llm;

  final int turnsPerRollup;

  /// Transcripts and replies awaiting the next rollup. RAM only. Never
  /// written to [sink], never persisted, discarded on every path.
  final List<_BufferedTurn> _buffer = [];

  String? _lastTranscript;

  /// How many turns are waiting for the next rollup. Visible so tests can
  /// assert the privacy guarantee directly.
  int get bufferedTurns => _buffer.length;

  static String _normalize(String s) =>
      s.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

  /// Appends one turn's metadata immediately, and buffers [transcript] and
  /// [reply] in RAM for the next rollup. Neither string is ever written to
  /// [sink]. Never throws — a journalling failure must never interrupt a
  /// conversation.
  Future<void> recordTurn({
    required int index,
    required String transcript,
    required String reply,
    required String trigger,
    required int sttMs,
    required int agentMs,
    required int ttsMs,
    String? tool,
    required String outcome,
  }) async {
    final repeat = _lastTranscript != null &&
        _normalize(transcript) == _normalize(_lastTranscript!);
    _lastTranscript = transcript;

    try {
      await sink.appendTurn(encodeTurnRow(
        at: DateTime.now(),
        index: index,
        trigger: trigger,
        sttMs: sttMs,
        agentMs: agentMs,
        ttsMs: ttsMs,
        tool: tool,
        outcome: outcome,
        charsIn: transcript.length,
        charsOut: reply.length,
        repeat: repeat,
      ));
    } catch (_) {
      // Lost data, not a broken conversation.
    }

    // Buffering happens even if the metadata write failed — the two are
    // independent, and the rollup is the more interesting of the two.
    _buffer.add((transcript: transcript, reply: reply));
  }

  /// Appends a standalone barge-in marker correlated to a turn index.
  /// Never throws.
  Future<void> recordBargeIn(int turnIndex) async {
    try {
      await sink.appendTurn(
        encodeBargeInRow(at: DateTime.now(), index: turnIndex),
      );
    } catch (_) {
      // As above.
    }
  }
}
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `flutter test test/journal_test.dart`
Expected: PASS — Task 1's groups plus the two new groups.

- [ ] **Step 5: Verify analysis is clean**

Run: `flutter analyze`
Expected: no issue naming a file you touched. A pre-existing baseline of 13 issues in other files is expected and must be left alone.

- [ ] **Step 6: Commit**

```bash
git add lib/journal.dart test/journal_test.dart
git commit -m "feat(journal): JournalSink seam with metadata and barge-in rows"
```

---

### Task 4: The rollup

Fires every `turnsPerRollup` turns. Unawaited, serialized through a chained `Future` (the technique `wake_word.dart:124` uses to keep overlapping async work off one session), retried once, and the buffer is cleared **the instant the rollup fires** — before the network call even starts, so no success/failure/timeout path can leave transcripts in RAM.

**Files:**
- Modify: `lib/journal.dart`
- Test: `test/journal_test.dart`

**Interfaces:**
- Consumes (Tasks 1, 3): `kRollupPrompt`, `sanitizeInsightLine`, `encodeInsightRow`, `Journal`, `JournalSink`.
- Produces: `Future<void> get rollupSettled` — completes when all in-flight rollups have finished, so tests need no arbitrary delays.

- [ ] **Step 1: Write the failing tests**

Add these fakes above `void main()` in `test/journal_test.dart`:

```dart
/// Fails [failTimes] calls, then succeeds.
class FlakyLlm implements LlmClient {
  FlakyLlm({required this.failTimes, this.reply = 'recovered line'});
  final int failTimes;
  final String reply;
  int calls = 0;

  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    calls++;
    if (calls <= failTimes) throw Exception('network down');
    return TextReply(reply);
  }
}

/// Returns a ToolCallReply, which the rollup must ignore.
class ToolCallingLlm implements LlmClient {
  int calls = 0;

  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    calls++;
    return ToolCallReply('play_music', {'query': 'x'});
  }
}

/// Records the maximum number of concurrently in-flight `ask` calls.
class ConcurrencyProbeLlm implements LlmClient {
  int inFlight = 0;
  int maxInFlight = 0;
  int calls = 0;

  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    calls++;
    inFlight++;
    maxInFlight = inFlight > maxInFlight ? inFlight : maxInFlight;
    // Yield across several microtask/event-loop turns so an unserialized
    // implementation would genuinely overlap here.
    await Future<void>.delayed(const Duration(milliseconds: 10));
    inFlight--;
    return TextReply('a pattern line');
  }
}
```

Add this group inside `void main()`:

```dart
  group('Journal rollup', () {
    test('does not fire before the Nth turn', () async {
      final llm = FakeLlm('a pattern line');
      final journal = Journal(
        sink: FakeJournalSink(),
        llm: llm,
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 9);
      await journal.rollupSettled;

      expect(llm.calls, 0);
      expect(journal.bufferedTurns, 9);
    });

    test('fires exactly once on the Nth turn', () async {
      final sink = FakeJournalSink();
      final llm = FakeLlm('a pattern line');
      final journal = Journal(sink: sink, llm: llm, turnsPerRollup: 10);

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(llm.calls, 1);
      expect(sink.insights, hasLength(1));
    });

    test('sends the pinned rollup prompt and no tools', () async {
      final llm = FakeLlm('a pattern line');
      final journal = Journal(
        sink: FakeJournalSink(),
        llm: llm,
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(llm.systemPrompts.single, kRollupPrompt);
      expect(llm.toolsSeen.single, isEmpty);
      expect(llm.histories.single, hasLength(1));
      expect(llm.histories.single.single.role, 'user');
    });

    test('writes an insight row spanning the batch index range', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a pattern line'),
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10, startIndex: 40);
      await journal.rollupSettled;

      final row = jsonDecode(sink.insights.single) as Map<String, dynamic>;
      expect(row['from'], 40);
      expect(row['to'], 49);
      expect(row['lines'], ['a pattern line']);
    });

    test('splits a multi-line reply into separate sanitized lines', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('four science questions\n"two about sharks"\n\nthird line'),
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      final row = jsonDecode(sink.insights.single) as Map<String, dynamic>;
      expect(row['lines'], [
        'four science questions',
        'two about sharks',
        'third line',
      ]);
    });

    test('drops over-long lines but keeps the good ones', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('good line\n${'x' * (kMaxInsightLineChars + 1)}\nalso good'),
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      final row = jsonDecode(sink.insights.single) as Map<String, dynamic>;
      expect(row['lines'], ['good line', 'also good']);
    });

    test('writes nothing when every line is rejected', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('${'x' * (kMaxInsightLineChars + 1)}\n""'),
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(sink.insights, isEmpty);
    });

    test('ignores a ToolCallReply without writing or crashing', () async {
      final sink = FakeJournalSink();
      final llm = ToolCallingLlm();
      final journal = Journal(sink: sink, llm: llm, turnsPerRollup: 10);

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(sink.insights, isEmpty);
      expect(journal.bufferedTurns, 0);
    });

    test('the buffer is empty after a successful rollup', () async {
      final journal = Journal(
        sink: FakeJournalSink(),
        llm: FakeLlm('a pattern line'),
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(journal.bufferedTurns, 0);
    });

    test('THE PRIVACY GUARANTEE: the buffer is empty after a FAILED rollup',
        () async {
      final journal = Journal(
        sink: FakeJournalSink(),
        llm: FlakyLlm(failTimes: 99), // never succeeds
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(journal.bufferedTurns, 0);
    });

    test('retries a failed rollup exactly once, then gives up', () async {
      final sink = FakeJournalSink();
      final llm = FlakyLlm(failTimes: 99);
      final journal = Journal(sink: sink, llm: llm, turnsPerRollup: 10);

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(llm.calls, 2); // initial attempt + one retry
      expect(sink.insights, isEmpty);
    });

    test('a retry that succeeds writes the insight row', () async {
      final sink = FakeJournalSink();
      final llm = FlakyLlm(failTimes: 1);
      final journal = Journal(sink: sink, llm: llm, turnsPerRollup: 10);

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(llm.calls, 2);
      expect(sink.insights, hasLength(1));
      final row = jsonDecode(sink.insights.single) as Map<String, dynamic>;
      expect(row['lines'], ['recovered line']);
    });

    test('a failed rollup does not re-send the dropped batch later', () async {
      final sink = FakeJournalSink();
      final llm = FlakyLlm(failTimes: 2); // first rollup fails both attempts
      final journal = Journal(sink: sink, llm: llm, turnsPerRollup: 10);

      await pumpTurns(journal, 10, startIndex: 0);
      await journal.rollupSettled;
      await pumpTurns(journal, 10, startIndex: 10);
      await journal.rollupSettled;

      // 2 failed calls for batch one, 1 successful for batch two.
      expect(llm.calls, 3);
      final row = jsonDecode(sink.insights.single) as Map<String, dynamic>;
      expect(row['from'], 10);
      expect(row['to'], 19);
    });

    test('two rollups in quick succession never overlap', () async {
      final llm = ConcurrencyProbeLlm();
      final journal = Journal(
        sink: FakeJournalSink(),
        llm: llm,
        turnsPerRollup: 2,
      );

      // Four turns back to back => two rollups fired in quick succession.
      await pumpTurns(journal, 4);
      await journal.rollupSettled;

      expect(llm.calls, 2);
      expect(llm.maxInFlight, 1);
    });

    test('a sink that throws on insight does not escape the rollup', () async {
      final journal = Journal(
        sink: ThrowingJournalSink(),
        llm: FakeLlm('a pattern line'),
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10);

      await expectLater(journal.rollupSettled, completes);
      expect(journal.bufferedTurns, 0);
    });

    test('NO TRANSCRIPT TEXT EVER REACHES THE SINK', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a pattern line'),
        turnsPerRollup: 10,
      );

      for (var i = 0; i < 10; i++) {
        await journal.recordTurn(
          index: i,
          transcript: 'SECRETTRANSCRIPT$i about my school',
          reply: 'SECRETREPLY$i',
          trigger: 'tap',
          sttMs: 0,
          agentMs: 0,
          ttsMs: 0,
          outcome: 'ok',
        );
      }
      await journal.rollupSettled;

      expect(sink.all, isNotEmpty);
      for (final line in sink.all) {
        expect(line, isNot(contains('SECRETTRANSCRIPT')));
        expect(line, isNot(contains('SECRETREPLY')));
        expect(line, isNot(contains('school')));
      }
    });

    test('the buffer starts a fresh index range after a rollup', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a pattern line'),
        turnsPerRollup: 5,
      );

      await pumpTurns(journal, 10, startIndex: 100);
      await journal.rollupSettled;

      expect(sink.insights, hasLength(2));
      final first = jsonDecode(sink.insights[0]) as Map<String, dynamic>;
      final second = jsonDecode(sink.insights[1]) as Map<String, dynamic>;
      expect([first['from'], first['to']], [100, 104]);
      expect([second['from'], second['to']], [105, 109]);
    });
  });
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `flutter test test/journal_test.dart`
Expected: FAIL — "The getter 'rollupSettled' isn't defined for the class 'Journal'".

- [ ] **Step 3: Write the implementation**

In `lib/journal.dart`, add the import for `unawaited`:

```dart
import 'dart:async';
```

Add these fields to `Journal`, next to `_buffer`:

```dart
  /// Index of the first turn in the current buffer, for the insight row's
  /// `from` field. Introduced here rather than in Task 3 because nothing read
  /// it until the rollup existed.
  int? _bufferFromIndex;

  /// Serializes rollups so two can never run concurrently against the same
  /// client — the same chained-Future technique `wake_word.dart` uses to keep
  /// overlapping async ONNX calls off one session.
  Future<void> _rollupChain = Future<void>.value();

  /// Completes when every in-flight rollup has finished. Production code
  /// never awaits this — it exists so tests need no arbitrary delays.
  Future<void> get rollupSettled => _rollupChain;
```

Replace the closing lines of `recordTurn` (the buffering block) with:

```dart
    // Buffering happens even if the metadata write failed — the two are
    // independent, and the rollup is the more interesting of the two.
    _bufferFromIndex ??= index;
    _buffer.add((transcript: transcript, reply: reply));

    if (_buffer.length >= turnsPerRollup) _fireRollup(index);
```

And append these methods to `Journal`:

```dart
  /// Hands the buffered batch to a serialized background rollup.
  ///
  /// The buffer is snapshotted and cleared **synchronously, here** — before
  /// the network call is even started. That is deliberate and is the whole
  /// privacy guarantee: there is no path (success, failure, timeout, app
  /// kill) on which unsummarised transcripts survive in RAM, and no queue
  /// that could quietly become the durable transcript store this design
  /// exists to avoid.
  void _fireRollup(int toIndex) {
    final batch = List<_BufferedTurn>.of(_buffer);
    final from = _bufferFromIndex ?? toIndex;
    _buffer.clear();
    _bufferFromIndex = null;

    // Unawaited by design: the rollup must add zero latency to the turn.
    // catchError is mandatory — an unhandled async exception is a crash in
    // Flutter, and a failed rollup is not worth crashing over.
    _rollupChain = _rollupChain
        .then((_) => _runRollup(batch, from, toIndex))
        .catchError((Object _) {});
    unawaited(_rollupChain);
  }

  Future<void> _runRollup(List<_BufferedTurn> batch, int from, int to) async {
    final batchText = batch
        .map((t) => 'Child: ${t.transcript}\nRobot: ${t.reply}')
        .join('\n\n');

    // One attempt, then exactly one retry. Then the batch is gone for good.
    String? text;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final reply = await llm.ask(
          kRollupPrompt,
          [(role: 'user', content: batchText)],
        );
        if (reply is! TextReply) return; // a tool call here is nonsense
        text = reply.text;
        break;
      } catch (_) {
        // Fall through to the retry; on the second failure, give up.
      }
    }
    if (text == null) return;

    final lines = text
        .split('\n')
        .map(sanitizeInsightLine)
        .whereType<String>()
        .toList();
    if (lines.isEmpty) return;

    try {
      await sink.appendInsight(
        encodeInsightRow(at: DateTime.now(), from: from, to: to, lines: lines),
      );
    } catch (_) {
      // Lost insight, not a broken conversation.
    }
  }
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `flutter test test/journal_test.dart`
Expected: PASS — every group, including `THE PRIVACY GUARANTEE` and `NO TRANSCRIPT TEXT EVER REACHES THE SINK`.

- [ ] **Step 5: Verify analysis is clean**

Run: `flutter analyze`
Expected: no issue naming a file you touched. A pre-existing baseline of 13 issues in other files is expected and must be left alone.

- [ ] **Step 6: Commit**

```bash
git add lib/journal.dart test/journal_test.dart
git commit -m "feat(journal): serialized fire-and-forget rollup with retry-once"
```

---

### Task 5: `FileJournalSink` and the `path_provider` dependency

The real sink: two append-only files in the app's external files dir, which `adb pull` reads with no `run-as` and no root.

**Files:**
- Modify: `lib/journal.dart`, `pubspec.yaml`
- Test: `test/journal_test.dart`

**Interfaces:**
- Consumes (Task 3): `JournalSink`.
- Produces:
  - `FileJournalSink(Directory dir)` — the testable constructor
  - `static Future<FileJournalSink?> FileJournalSink.create()` — resolves the external dir via `path_provider`; returns `null` when unavailable
  - `String get turnsPath`, `String get insightsPath`

- [ ] **Step 1: Add the dependency**

In `pubspec.yaml`, add to `dependencies:` immediately after `spotify_sdk: ^3.0.2`:

```yaml
  path_provider: ^2.1.0
```

Run: `flutter pub get`
Expected: "Got dependencies!"

- [ ] **Step 2: Write the failing tests**

Add these imports at the top of `test/journal_test.dart`:

```dart
import 'dart:io';
```

Add this group inside `void main()`:

```dart
  group('FileJournalSink', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('journal_test');
    });

    tearDown(() async {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    test('writes turns and insights to separate files', () async {
      final sink = FileJournalSink(tmp);

      await sink.appendTurn('{"i":1}');
      await sink.appendInsight('{"from":0}');

      expect(File(sink.turnsPath).readAsStringSync(), '{"i":1}\n');
      expect(File(sink.insightsPath).readAsStringSync(), '{"from":0}\n');
    });

    test('file names are turns.jsonl and insights.jsonl', () async {
      final sink = FileJournalSink(tmp);
      expect(sink.turnsPath, endsWith('turns.jsonl'));
      expect(sink.insightsPath, endsWith('insights.jsonl'));
    });

    test('appends rather than overwriting', () async {
      final sink = FileJournalSink(tmp);

      await sink.appendTurn('{"i":1}');
      await sink.appendTurn('{"i":2}');
      await sink.appendTurn('{"i":3}');

      expect(
        File(sink.turnsPath).readAsLinesSync(),
        ['{"i":1}', '{"i":2}', '{"i":3}'],
      );
    });

    test('a fresh sink over an existing file keeps the earlier lines',
        () async {
      await FileJournalSink(tmp).appendTurn('{"i":1}');
      await FileJournalSink(tmp).appendTurn('{"i":2}');

      expect(File('${tmp.path}/turns.jsonl').readAsLinesSync(),
          ['{"i":1}', '{"i":2}']);
    });

    test('creates the directory if it does not exist yet', () async {
      final nested = Directory('${tmp.path}/nested/deeper');
      final sink = FileJournalSink(nested);

      await sink.appendTurn('{"i":1}');

      expect(File(sink.turnsPath).readAsStringSync(), '{"i":1}\n');
    });

    test('drives a real Journal end to end', () async {
      final sink = FileJournalSink(tmp);
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a pattern line'),
        turnsPerRollup: 2,
      );

      await pumpTurns(journal, 2);
      await journal.rollupSettled;

      expect(File(sink.turnsPath).readAsLinesSync(), hasLength(2));
      expect(File(sink.insightsPath).readAsLinesSync(), hasLength(1));
      expect(
        File(sink.turnsPath).readAsStringSync(),
        isNot(contains('why is the sky blue')),
      );
    });
  });
```

- [ ] **Step 3: Run the tests to verify they fail**

Run: `flutter test test/journal_test.dart --plain-name "FileJournalSink"`
Expected: FAIL — "Method not found: 'FileJournalSink'".

- [ ] **Step 4: Write the implementation**

Add to the imports at the top of `lib/journal.dart`:

```dart
import 'dart:io';

import 'package:path_provider/path_provider.dart';
```

Append to `lib/journal.dart`:

```dart
// ── FileJournalSink — two append-only JSONL files ────────────────────────────

/// Writes to the app's **external** files dir
/// (`/sdcard/Android/data/com.joshlb.robot67/files/`), which `adb pull` reads
/// directly. The internal dir would need `adb shell run-as`, which is enough
/// friction that the readout would not happen.
///
/// Trade-off, stated plainly: external app-specific storage is reachable by
/// anyone with USB access to an unlocked phone. Under Android 10+ scoped
/// storage other apps cannot read it. Given the contents are aggregate
/// pattern lines rather than transcripts, that exposure is acceptable — but
/// it is a real widening versus internal storage.
class FileJournalSink implements JournalSink {
  FileJournalSink(this.dir);

  /// Resolves the platform's external files dir. Returns null when the
  /// platform has none (iOS, desktop, or a device with no external storage),
  /// in which case the caller should simply not journal.
  static Future<FileJournalSink?> create() async {
    try {
      final dir = await getExternalStorageDirectory();
      if (dir == null) return null;
      return FileJournalSink(dir);
    } catch (_) {
      return null;
    }
  }

  final Directory dir;

  String get turnsPath => '${dir.path}${Platform.pathSeparator}turns.jsonl';
  String get insightsPath =>
      '${dir.path}${Platform.pathSeparator}insights.jsonl';

  @override
  Future<void> appendTurn(String jsonLine) => _append(turnsPath, jsonLine);

  @override
  Future<void> appendInsight(String jsonLine) =>
      _append(insightsPath, jsonLine);

  Future<void> _append(String path, String jsonLine) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsString(
      '$jsonLine\n',
      mode: FileMode.append,
      flush: true,
    );
  }
}
```

- [ ] **Step 5: Run the full suite to verify it passes**

Run: `flutter test`
Expected: PASS — all pre-existing tests plus every `journal_test.dart` group.

- [ ] **Step 6: Verify analysis is clean**

Run: `flutter analyze`
Expected: no issue naming a file you touched. A pre-existing baseline of 13 issues in other files is expected and must be left alone.

- [ ] **Step 7: Commit**

```bash
git add lib/journal.dart test/journal_test.dart pubspec.yaml pubspec.lock
git commit -m "feat(journal): FileJournalSink writing JSONL to external files dir"
```

---

### Task 6: Wire the journal into `main.dart`

The integration seam. `main.dart` builds the pinned Haiku client and the `Journal`, tracks a monotonic turn index and the trigger source, and calls `recordTurn` / `recordBargeIn`.

**Files:**
- Modify: `lib/main.dart`

**Interfaces:**
- Consumes (Tasks 1-5): `Journal`, `FileJournalSink.create()`, `ClaudeClient(maxTokens:)`.
- Produces: nothing consumed by later tasks.

- [ ] **Step 1: Add the imports**

In `lib/main.dart`, add to the existing import block:

```dart
import 'dart:async';

import 'journal.dart';
```

- [ ] **Step 2: Add the journal state fields**

Immediately after the WS11 latency block (`int _agentMs = 0;`, around `main.dart:160`), add:

```dart
  // WS17 — turn journal. Null when no external storage dir is available, in
  // which case journalling is simply skipped.
  Journal? _journal;
  int _turnIndex = 0;

  /// How the current turn was started, for the journal's `trigger` field.
  String _trigger = 'tap';
```

- [ ] **Step 3: Build the journal in initState**

In `initState`, change the wake-word line so a wake-triggered turn is
distinguishable from a tap, and add the journal init call:

```dart
    _wakeWord = WakeWordDetector(onDetected: () => _onMicTap(fromWake: true));
    _initStt();
    _initTts();
    _initWakeWord();
    _initJournal();
    _loadLlmProvider();
```

Then add this method next to `_initWakeWord`:

```dart
  Future<void> _initJournal() async {
    final sink = await FileJournalSink.create();
    if (sink == null) {
      debugPrint('[Journal] no external storage dir — journalling disabled');
      return;
    }
    _journal = Journal(
      sink: sink,
      // Pinned to Haiku on purpose, independent of the Claude/Gemini toggle:
      // a flipped toggle must not silently change what the digest looks like,
      // or week-over-week comparisons stop meaning anything. maxTokens is
      // raised above the conversational default because a 3-6 line digest
      // needs ~150 output tokens and would otherwise truncate mid-line.
      llm: ClaudeClient(
        apiKey: _apiKey,
        model: 'claude-haiku-4-5-20251001',
        maxTokens: 300,
      ),
    );
    debugPrint('[Journal] writing to ${sink.turnsPath}');
  }
```

- [ ] **Step 4: Record the trigger source in `_onMicTap`, and log barge-ins**

Change the signature of `_onMicTap` (around `main.dart:458`) and its
`AppState.speaking` branch:

```dart
  Future<void> _onMicTap({bool fromWake = false}) async {
    switch (_state) {
      case AppState.listening:
        await _stt.stop();
        _goIdle();
        return;
      case AppState.speaking:
        // The kid cut 6-7 off mid-sentence. Correlated to the turn that is
        // currently being spoken.
        unawaited(_journal?.recordBargeIn(_turnIndex) ?? Future<void>.value());
        await _tts.stop();
        _goIdle();
        return;
      case AppState.processing:
        return;
      case AppState.idle:
        break;
    }
```

and immediately after the existing `_sttTurn.reset();` line, add:

```dart
    _trigger = fromWake ? 'wake' : 'tap';
```

`onTap: _onMicTap` at the two call sites still type-checks — a function whose
parameters are all optional is assignable to `VoidCallback`.

- [ ] **Step 5: Record the turn in `_sendToClaude`**

Rewrite `_sendToClaude` (around `main.dart:507`) as:

```dart
  Future<void> _sendToClaude(String text) async {
    await _stt.stop();
    setState(() => _state = AppState.processing);

    final turnIndex = ++_turnIndex;
    String? toolUsed;

    try {
      _agentStopwatch
        ..reset()
        ..start();
      final reply = await _agent.requestReply(text);
      _agentStopwatch.stop();
      _agentMs = _agentStopwatch.elapsedMilliseconds;

      final String spokenText;
      if (reply is ToolCallReply) {
        toolUsed = reply.name;
        spokenText = await _runTool(reply.name, reply.args);
      } else {
        spokenText = (reply as TextReply).text;
      }

      if (!mounted) return;
      await _applyVoiceSettings();
      setState(() {
        _response = spokenText;
        _state = AppState.speaking;
      });
      _agent.completeTurn(text, spokenText);
      _ttsStopwatch
        ..reset()
        ..start();
      await _tts.speak(prepareForSpeech(spokenText));

      // Journalling is fire-and-forget and never throws — it must add no
      // latency to the turn and can never break the conversation.
      unawaited(_journal?.recordTurn(
            index: turnIndex,
            transcript: text,
            reply: spokenText,
            trigger: _trigger,
            sttMs: _sttMs,
            agentMs: _agentMs,
            ttsMs: _ttsStopwatch.elapsedMilliseconds,
            tool: toolUsed,
            outcome: 'ok',
          ) ??
          Future<void>.value());
    } catch (e) {
      unawaited(_journal?.recordTurn(
            index: turnIndex,
            transcript: text,
            reply: '',
            trigger: _trigger,
            sttMs: _sttMs,
            agentMs: _agentStopwatch.elapsedMilliseconds,
            ttsMs: 0,
            tool: toolUsed,
            outcome: 'error',
          ) ??
          Future<void>.value());
      _setError('Connection error — check internet.');
    }
  }
```

Note `_ttsStopwatch.elapsedMilliseconds` is read *after* `await _tts.speak(...)`
returns, by which point the existing TTS start handler (`main.dart:241-246`)
has already stopped it — so it holds the real time-to-first-audio. On the
error path the stopwatch was never started for this turn, so `0` is recorded
rather than a stale value from the previous turn.

- [ ] **Step 6: Run the full suite**

Run: `flutter test`
Expected: PASS — 65 pre-existing tests plus every WS17 test, 0 failures.

- [ ] **Step 7: Verify analysis is clean**

Run: `flutter analyze`
Expected: no issue naming a file you touched. A pre-existing baseline of 13 issues in other files is expected and must be left alone.

- [ ] **Step 8: Commit**

```bash
git add lib/main.dart
git commit -m "feat(journal): wire turn journal and pinned-Haiku rollup into main"
```

---

## Manual verification (on-device, after Task 6)

Not automated — the spec calls for unit tests only. Run this once by hand:

```powershell
flutter run --dart-define-from-file=dart_defines.env
# Have ~12 turns of conversation, including one tap-to-interrupt mid-reply.
adb shell ls /sdcard/Android/data/com.joshlb.robot67/files/
adb pull /sdcard/Android/data/com.joshlb.robot67/files/turns.jsonl
adb pull /sdcard/Android/data/com.joshlb.robot67/files/insights.jsonl
```

Check by eye:
- `turns.jsonl` has one row per turn plus a `barge_in` row carrying the same `i` as the turn it interrupted.
- `trigger` reads `wake` for wake-word turns and `tap` for tapped ones.
- `insights.jsonl` has exactly one row after 10 turns.
- **Neither file contains anything either kid actually said.**
