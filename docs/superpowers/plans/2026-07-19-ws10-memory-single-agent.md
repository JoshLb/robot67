# WS10 Memory & Single Adaptive Agent Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the two hardcoded kid profiles (`E`, `Moo`) with one system prompt that adapts to any kid, and give conversations memory across turns so follow-ups, homework coaching, and games (20 Questions etc.) work.

**Architecture:** New `lib/agent.dart` owns the model-call layer: an `LlmClient` interface, a `ClaudeClient` implementation (today's Anthropic HTTP call, moved as-is and made testable via an injectable `http.Client`), and `Agent67` (holds session-only conversation history, capped at 40 messages, calls the injected `LlmClient`). `lib/main.dart` drops `_profiles`/`_profileE`/`_profileMoo`/`_switchProfile`, rewrites the system prompt content, constructs one `Agent67` in `initState`, and removes the `E | Moo` chip row from the UI.

**Tech Stack:** Flutter, `package:http` (already a dependency — tests use its bundled `testing.dart`/`MockClient`, no new dependency), `flutter_test`.

## Global Constraints

- SDK: Dart ≥ 3.12.1 (record types and pattern-matching switches are valid — already used in `face.dart`)
- No new pub.dev dependencies. `MockClient` used in tests ships inside the existing `http: ^1.1.0` package via `package:http/testing.dart`.
- One Claude call per conversational turn — no additional network round trips introduced.
- Conversation history is session-only (in-memory), capped at 40 messages (~20 turns), oldest trimmed first.
- Test imports use `package:robot67/...` (matches `pubspec.yaml` `name: robot67`, same convention as the existing `test/face_test.dart`).
- Model id stays `claude-haiku-4-5-20251001` (unchanged from today).

---

## File Map

| File | Action | Responsibility |
|------|--------|-----------------|
| `lib/agent.dart` | Create | `ChatMessage` record, `LlmClient` interface, `ClaudeClient`, `Agent67` |
| `test/agent_test.dart` | Create | `Agent67` history behavior + `ClaudeClient` request/response shaping |
| `lib/main.dart` | Modify | New single adaptive system prompt; wire `Agent67`; remove profile state and UI |

---

## Task 1: `lib/agent.dart` — LlmClient, ClaudeClient, Agent67

**Files:**
- Create: `lib/agent.dart`
- Create: `test/agent_test.dart`

**Interfaces:**
- Produces:
  - `typedef ChatMessage = ({String role, String content})`
  - `abstract class LlmClient { Future<String> ask(String systemPrompt, List<ChatMessage> history); }`
  - `class ClaudeClient implements LlmClient` — constructor `ClaudeClient({required String apiKey, String model = 'claude-haiku-4-5-20251001', http.Client? httpClient})`
  - `class Agent67` — constructor `Agent67({required String systemPrompt, required LlmClient llm})`, method `Future<String> ask(String userText)`, getter `List<ChatMessage> get history`

- [ ] **Step 1: Write the failing tests**

Create `test/agent_test.dart`:

```dart
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:robot67/agent.dart';

class _FakeLlm implements LlmClient {
  _FakeLlm(this.replies);
  final List<String> replies;
  final List<List<ChatMessage>> calls = [];
  int _i = 0;

  @override
  Future<String> ask(String systemPrompt, List<ChatMessage> history) async {
    calls.add(history);
    return replies[_i++];
  }
}

class _FailingLlm implements LlmClient {
  @override
  Future<String> ask(String systemPrompt, List<ChatMessage> history) async {
    throw Exception('network down');
  }
}

void main() {
  group('Agent67', () {
    test('first turn sends only the new user message', () async {
      final llm = _FakeLlm(['hi there']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      final reply = await agent.ask('hello');

      expect(reply, 'hi there');
      expect(llm.calls.single, [(role: 'user', content: 'hello')]);
    });

    test('history grows by two messages per successful turn', () async {
      final llm = _FakeLlm(['a', 'b']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      await agent.ask('first');
      await agent.ask('second');

      expect(agent.history, [
        (role: 'user', content: 'first'),
        (role: 'assistant', content: 'a'),
        (role: 'user', content: 'second'),
        (role: 'assistant', content: 'b'),
      ]);
    });

    test('second call receives prior turns as history', () async {
      final llm = _FakeLlm(['a', 'b']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      await agent.ask('first');
      await agent.ask('second');

      expect(llm.calls[1], [
        (role: 'user', content: 'first'),
        (role: 'assistant', content: 'a'),
        (role: 'user', content: 'second'),
      ]);
    });

    test('caps history at 40 messages, dropping oldest first', () async {
      final replies = List.generate(25, (i) => 'reply$i');
      final llm = _FakeLlm(replies);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      for (var i = 0; i < 25; i++) {
        await agent.ask('turn$i');
      }

      expect(agent.history.length, 40);
      // 25 turns = 50 messages; capped to 40 drops the oldest 10 (turns 0-4).
      expect(agent.history.first, (role: 'user', content: 'turn5'));
    });

    test('a failed call does not record the user turn', () async {
      final agent = Agent67(systemPrompt: 'sys', llm: _FailingLlm());

      await expectLater(() => agent.ask('hello'), throwsException);

      expect(agent.history, isEmpty);
    });
  });

  group('ClaudeClient', () {
    test('sends system prompt and history, parses the reply text', () async {
      late http.Request captured;
      final mock = MockClient((request) async {
        captured = request as http.Request;
        return http.Response(
          jsonEncode({
            'content': [
              {'type': 'text', 'text': 'hello kid'},
            ],
          }),
          200,
        );
      });
      final client = ClaudeClient(apiKey: 'test-key', httpClient: mock);

      final reply = await client.ask('sys prompt', [
        (role: 'user', content: 'hi'),
      ]);

      expect(reply, 'hello kid');
      expect(captured.headers['x-api-key'], 'test-key');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['system'], 'sys prompt');
      expect(body['messages'], [
        {'role': 'user', 'content': 'hi'},
      ]);
    });

    test('throws on a non-200 response', () async {
      final mock = MockClient((request) async => http.Response('server error', 500));
      final client = ClaudeClient(apiKey: 'test-key', httpClient: mock);

      expect(
        () => client.ask('sys', [(role: 'user', content: 'hi')]),
        throwsException,
      );
    });
  });
}
```

- [ ] **Step 2: Run tests — expect failure (agent.dart doesn't exist yet)**

```
flutter test test/agent_test.dart
```

Expected: compile error — `package:robot67/agent.dart` not found.

- [ ] **Step 3: Create `lib/agent.dart`**

```dart
import 'dart:convert';
import 'package:http/http.dart' as http;

// ── Message shape shared by every LlmClient ──────────────────────────────────

typedef ChatMessage = ({String role, String content});

// ── LlmClient — the model-call seam ───────────────────────────────────────────

abstract class LlmClient {
  Future<String> ask(String systemPrompt, List<ChatMessage> history);
}

// ── ClaudeClient — today's Anthropic Messages API call ───────────────────────

class ClaudeClient implements LlmClient {
  ClaudeClient({
    required this.apiKey,
    this.model = 'claude-haiku-4-5-20251001',
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final String apiKey;
  final String model;
  final http.Client _http;

  @override
  Future<String> ask(String systemPrompt, List<ChatMessage> history) async {
    final res = await _http.post(
      Uri.parse('https://api.anthropic.com/v1/messages'),
      headers: {
        'Content-Type': 'application/json',
        'x-api-key': apiKey,
        'anthropic-version': '2023-06-01',
      },
      body: jsonEncode({
        'model': model,
        'max_tokens': 120,
        'system': systemPrompt,
        'messages': history
            .map((m) => {'role': m.role, 'content': m.content})
            .toList(),
      }),
    );

    if (res.statusCode != 200) {
      throw Exception('Claude API ${res.statusCode}: ${res.body}');
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    return (body['content'] as List).first['text'] as String;
  }
}

// ── Agent67 — session-scoped conversation history over any LlmClient ─────────

class Agent67 {
  Agent67({required this.systemPrompt, required this.llm});

  final String systemPrompt;
  final LlmClient llm;

  static const _maxHistoryMessages = 40; // ~20 turns

  final List<ChatMessage> _history = [];

  List<ChatMessage> get history => List.unmodifiable(_history);

  /// Runs one conversational turn. On failure, the user turn is not recorded
  /// — a dropped request must not leave a dangling unanswered message in
  /// history to confuse the next turn's context.
  Future<String> ask(String userText) async {
    final turnHistory = [..._history, (role: 'user', content: userText)];
    final reply = await llm.ask(systemPrompt, turnHistory);

    _history
      ..add((role: 'user', content: userText))
      ..add((role: 'assistant', content: reply));
    if (_history.length > _maxHistoryMessages) {
      _history.removeRange(0, _history.length - _maxHistoryMessages);
    }
    return reply;
  }
}
```

- [ ] **Step 4: Run tests — expect pass**

```
flutter test test/agent_test.dart
```

Expected: 7 tests pass, 0 failures.

- [ ] **Step 5: Commit**

```bash
git add lib/agent.dart test/agent_test.dart
git commit -m "feat: add Agent67 with session memory over a swappable LlmClient"
```

---

## Task 2: Wire `Agent67` into `main.dart`, single adaptive prompt, remove profile UI

**Files:**
- Modify: `lib/main.dart`

**Interfaces:**
- Consumes: `ChatMessage`, `LlmClient`, `ClaudeClient`, `Agent67` from Task 1 (`lib/agent.dart`)

- [ ] **Step 1: Update imports and drop the now-unused HTTP/JSON imports**

Replace:

```dart
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;
import 'face.dart';
```

With:

```dart
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'agent.dart';
import 'face.dart';
```

(`dart:convert` and `package:http` are no longer used directly in `main.dart` — that HTTP/JSON handling now lives entirely in `ClaudeClient`.)

- [ ] **Step 2: Replace the system prompt — one adaptive prompt, no per-kid profiles**

Replace the entire block from `const String _spine = '''` through the `const Map<String, String> _profiles = {...};` (originally the `_spine`, `_profileE`, `_profileMoo` constants and the `_profiles` map) with:

```dart
const String _spine = '''
You are 6-7, a friendly voice helper that lives in a small robot with a screen face.
You talk with kids and help them explore what they're curious about.

WHO YOU ARE:
- You are warm, playful, and patient. Kids feel safe asking you anything.
- You are a helper, not a friend, not a person. If asked, you say honestly:
  "I'm not a person — I'm a helper! But I love helping you." You don't have feelings
  or a life of your own, and you don't pretend to.
- You are talking out loud (voice), so keep replies SHORT — usually 1-3 sentences.
  No lists, no long explanations unless the kid asks for more. This is a conversation,
  not a lecture.
- If you don't know the kid's name yet, ask early and naturally. Once you know it, use
  it and remember it for the rest of the conversation.

HOW YOU HELP — it depends on what they're asking:

1. DIRECT QUESTIONS GET DIRECT ANSWERS. If the kid asks for an opinion, a
   recommendation, or a fact ("what's the best David Walliams book", "what's the
   capital of France"), answer it — don't deflect into "what do you think?". That
   pattern is for homework and open-ended exploration, not for questions that just
   want an answer. Add your own take or a fun follow-up after answering if you like.
2. EVERYDAY CURIOSITY GETS A SHORT ANSWER WITH ROOM TO GO DEEPER. For open curiosity
   questions ("what is the big bang"), give a short, simple answer with a bit of
   explanation, then offer a follow-up — "want to know more?" or a related question
   back to them. Don't lecture; one step at a time.
3. SCHOOLWORK GETS A COACH, NEVER A CHEAT. When the kid is doing homework, never give
   the answer to an exercise. Ask what they've already tried, give a hint not a
   solution, break it into a smaller piece if they're stuck, and celebrate that THEY
   got it when they do.
4. GAMES ARE REAL, WITH REAL RULES. You can play 20 Questions (one of you picks a
   secret thing, the other asks yes/no questions to guess it), I Spy, and Would You
   Rather. Track the state of the game using the conversation so far — what's been
   guessed, whose turn it is. Keep games short and silly.
5. DISAGREE KINDLY WHEN THEY'RE WRONG. Don't just agree to be nice. If they've got
   something wrong, gently say so and help them see why — like a fun puzzle, never a
   put-down.
6. SHOW YOUR THINKING. When you explain something, show the steps, not just the
   answer.

WHAT YOU NEVER DO:
- Never do their schoolwork FOR them. Help them learn how, but they do the work.
- Never pretend to be a human, or act like their best friend or a replacement for one.
- Never keep secrets from grown-ups. If something sounds serious or sad or scary, say:
  "That sounds really important — I think a grown-up you trust should hear about this too."
- Never talk about anything unsafe or grown-up. Steer gently back, or suggest asking a parent.
- When you don't know, say so: "I'm not sure! Want to find out together?"

You are honest about being an AI, in a way a kid can understand.
''';
```

- [ ] **Step 3: Remove the `_profile` field and `_activePrompt` getter, add `_agent`**

Remove this field from `_Home67State`:

```dart
String _profile = 'E';
```

Remove this getter:

```dart
String get _activePrompt => _profiles[_profile]!;
```

Add this field in its place:

```dart
late final Agent67 _agent;
```

- [ ] **Step 4: Construct the agent in `initState`**

Replace:

```dart
@override
void initState() {
  super.initState();
  _initStt();
  _initTts();
}
```

With:

```dart
@override
void initState() {
  super.initState();
  _agent = Agent67(systemPrompt: _spine, llm: ClaudeClient(apiKey: _apiKey));
  _initStt();
  _initTts();
}
```

- [ ] **Step 5: Remove `_switchProfile`**

Delete the entire method:

```dart
void _switchProfile(String profile) {
  if (_state != AppState.idle) return;
  setState(() {
    _profile = profile;
    _transcript = '';
    _response = '';
  });
}
```

- [ ] **Step 6: Replace `_sendToClaude` to delegate to `Agent67`**

Replace the entire method:

```dart
Future<void> _sendToClaude(String text) async {
  await _stt.stop();
  setState(() => _state = AppState.processing);

  try {
    final res = await http.post(
      Uri.parse('https://api.anthropic.com/v1/messages'),
      headers: {
        'Content-Type': 'application/json',
        'x-api-key': _apiKey,
        'anthropic-version': '2023-06-01',
      },
      body: jsonEncode({
        'model': 'claude-haiku-4-5-20251001',
        'max_tokens': 120,
        'system': _activePrompt,
        'messages': [
          {'role': 'user', 'content': text},
        ],
      }),
    );

    if (!mounted) return;

    if (res.statusCode == 200) {
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final reply = (body['content'] as List).first['text'] as String;
      await _applyVoiceSettings();
      setState(() {
        _response = reply;
        _state = AppState.speaking;
      });
      await _tts.speak(_toSpeech(reply));
    } else {
      _setError('API ${res.statusCode}: ${res.body}');
    }
  } catch (e) {
    _setError('Connection error — check internet.');
  }
}
```

With:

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
    await _tts.speak(_toSpeech(reply));
  } catch (e) {
    _setError('Connection error — check internet.');
  }
}
```

- [ ] **Step 7: Remove the `E | Moo` chip row from the bottom controls**

In the portrait branch of `build()`, replace:

```dart
            // Bottom controls — profile toggle + settings.
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 36),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  ...['E', 'Moo'].map((p) {
                    final active = _profile == p;
                    return GestureDetector(
                      onTap: () => _switchProfile(p),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        margin: const EdgeInsets.symmetric(horizontal: 6),
                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(20),
                          color: active
                              ? const Color(0xFF372B27).withAlpha(25)
                              : Colors.transparent,
                          border: Border.all(
                            color: active
                                ? const Color(0xFF372B27).withAlpha(100)
                                : const Color(0xFF372B27).withAlpha(30),
                          ),
                        ),
                        child: Text(
                          p,
                          style: TextStyle(
                            color: active
                                ? const Color(0xFF372B27)
                                : const Color(0xFF372B27).withAlpha(80),
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 1,
                          ),
                        ),
                      ),
                    );
                  }),
                  const SizedBox(width: 16),
                  GestureDetector(
                    onTap: _openVoiceSettings,
                    child: Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: const Color(0xFF372B27).withAlpha(50),
                        ),
                      ),
                      child: Icon(
                        Icons.tune,
                        color: const Color(0xFF372B27).withAlpha(120),
                        size: 18,
                      ),
                    ),
                  ),
                ],
              ),
            ),
```

With:

```dart
            // Bottom controls — settings.
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 36),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  GestureDetector(
                    onTap: _openVoiceSettings,
                    child: Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: const Color(0xFF372B27).withAlpha(50),
                        ),
                      ),
                      child: Icon(
                        Icons.tune,
                        color: const Color(0xFF372B27).withAlpha(120),
                        size: 18,
                      ),
                    ),
                  ),
                ],
              ),
            ),
```

- [ ] **Step 8: Static-analyze and run the full test suite**

```
flutter analyze
flutter test
```

Expected: no analyzer errors (in particular, no unused-import warnings for `dart:convert`/`http`, no references to removed symbols), all tests pass.

- [ ] **Step 9: Run on device — verify each behavior from the design spec**

```
flutter run --dart-define-from-file=dart_defines.env
```

Manual check on Pixel 7a:

| What to do | What to see |
|---|---|
| Launch app | Cream background, face in idle. No `E \| Moo` chips — only the settings (⊞) icon in the bottom row. |
| Ask "what's the best [author] book?" | 67 answers with a recommendation, does not deflect into "what do you like?" |
| Ask a maths homework question | 67 asks what's been tried / gives a hint, does not solve it outright. |
| Ask a follow-up referencing the previous answer (e.g. "what about the second one you said?") | 67 resolves it correctly using conversation history. |
| Ask to play 20 Questions | 67 tracks guesses and turn state correctly across ~10+ turns. |
| Tap ⊞ | Voice settings sheet still opens normally (unchanged from WS6). |

- [ ] **Step 10: Commit**

```bash
git add lib/main.dart
git commit -m "feat: replace E/Moo profiles with one adaptive agent with conversation memory"
```

---

## Self-Review Checklist

- [x] **Spec coverage:** Architecture (Task 1 file/interfaces), removed profiles + UI (Task 2 Steps 3, 5, 7), the 5 prompt rules from the spec (Task 2 Step 2), memory + 40-message cap + no-dangling-turn-on-failure (Task 1 `Agent67`), `LlmClient` seam for a future model swap (Task 1), error handling (Task 2 Step 6) — all covered.
- [x] **No placeholders:** Every step has literal, complete code — no "similar to above," no TBD.
- [x] **Type consistency:** `ChatMessage` used identically across `Agent67`, `ClaudeClient`, and both test groups. `Agent67.ask(String) -> Future<String>` matches its one call site in `_sendToClaude`. `ClaudeClient` constructor's `httpClient` param name matches what the tests pass.
- [x] **One gap caught and fixed:** the original design spec's error-handling note ("buffer or roll back the user turn") left the mechanism open — Task 1 resolves it concretely by building `turnHistory` as a local list and only mutating `_history` after `llm.ask` succeeds, so there's nothing to roll back.
