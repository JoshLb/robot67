# WS14: Spotify Music Playback Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Let 67 play, pause, resume, and skip music directly through Spotify (no Spotify UI shown) when a kid asks, by giving the LLM a real tool-calling interface and wiring it to Spotify's Android App Remote SDK.

**Architecture:** `agent.dart` gains provider-agnostic tool-calling (a sealed `AgentReply` — `TextReply` or `ToolCallReply` — returned by both `ClaudeClient` and `GeminiClient`). A new `spotify.dart` module wraps the `spotify_sdk` Flutter plugin (Spotify's Android App Remote SDK + auth) to search, filter explicit content, and control playback. `main.dart` is the seam: it asks the agent for a reply, dispatches tool calls to `SpotifyController`, and speaks a locally templated confirmation.

**Tech Stack:** Flutter/Dart 3, `http` (existing), `spotify_sdk` (new), Anthropic Messages API tool use, Gemini `functionDeclarations`.

## Global Constraints

- Direct playback only — never open the Spotify app UI. Uses Spotify's Android App Remote SDK, not a `spotify:` deep link.
- Spotify Premium is confirmed on the account that will be logged into the Pixel.
- Music intent is detected via real LLM tool-calling (not keyword/regex matching) — both `ClaudeClient` and `GeminiClient` must support it.
- Controls: `play`, `pause`, `resume`, `skip`. No volume, queueing, or playlist browsing.
- Explicit search results are filtered out before picking what to play (track searches only — Spotify's playlist/artist objects carry no `explicit` flag).
- Confirmations are a single app-templated line, not a second LLM round trip (keeps music-request latency close to today's plain-text turns).
- Android/Pixel 7a only — no iOS work.
- Spec: `docs/superpowers/specs/2026-07-26-ws14-spotify-integration-design.md`

## Parallelization

```
Task 1 (agent.dart core types + Agent67 split)
   ├── Task 2 (ClaudeClient tool-calling)     ─┐
   ├── Task 3 (GeminiClient tool-calling)      ├─ independent of each other, all depend only on Task 1
   ├── Task 4 (spotify.dart module)           ─┘
   └── Task 5 (Android manifest + dashboard/env setup) — independent of every other task
Task 6 (main.dart wiring) — depends on Tasks 1-5 all being done
```

Tasks 2, 3, and 4 touch different files/classes and have no data dependency on each other — safe to dispatch in parallel. Task 2 and Task 3 both edit `lib/agent.dart` (different classes within it), so if run as literally concurrent edits to the same working tree, merge the two before starting Task 6. Task 5 touches only Android/config files and can run fully in parallel with 2/3/4.

---

### Task 1: Core tool-calling types + Agent67 split

**Files:**
- Modify: `lib/agent.dart`
- Modify: `test/agent_test.dart`

**Interfaces:**
- Produces: `ToolDef({name, description, parameters})`; `sealed class AgentReply`, `TextReply(text)`, `ToolCallReply(name, args)`; `LlmClient.ask(systemPrompt, history, {tools = const []}) → Future<AgentReply>`; `Agent67.requestReply(userText) → Future<AgentReply>` (no history side effect); `Agent67.completeTurn(userText, spokenText)` (records history); `Agent67({systemPrompt, llm, tools = const []})`.
- Consumes: nothing new (this is the foundation).

This task changes the `LlmClient` interface signature, so both `ClaudeClient` and `GeminiClient` must compile against it — at the end of this task they accept and ignore a `tools` parameter and still only return `TextReply`. Tasks 2 and 3 add real tool-calling on top of this without touching anything from this task.

- [ ] **Step 1: Replace `lib/agent.dart` with the version below**

```dart
import 'dart:convert';
import 'package:http/http.dart' as http;

// ── Message shape shared by every LlmClient ──────────────────────────────────

typedef ChatMessage = ({String role, String content});

// ── Tool-calling types ────────────────────────────────────────────────────────

/// A provider-agnostic tool definition. `parameters` is a JSON Schema object
/// (lowercase `type` values, e.g. `'object'`/`'string'`) — each LlmClient
/// translates it into its own wire format.
class ToolDef {
  const ToolDef({
    required this.name,
    required this.description,
    required this.parameters,
  });

  final String name;
  final String description;
  final Map<String, dynamic> parameters;
}

/// What an LlmClient hands back for one turn: either plain text to speak, or
/// a request to invoke one of the tools passed to `ask`.
sealed class AgentReply {}

class TextReply extends AgentReply {
  TextReply(this.text);
  final String text;
}

class ToolCallReply extends AgentReply {
  ToolCallReply(this.name, this.args);
  final String name;
  final Map<String, dynamic> args;
}

// ── LlmClient — the model-call seam ───────────────────────────────────────────

abstract class LlmClient {
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  });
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
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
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
    final textBlock = (body['content'] as List)
        .cast<Map<String, dynamic>>()
        .firstWhere((b) => b['type'] == 'text');
    return TextReply(textBlock['text'] as String);
  }
}

// ── GeminiClient — Google AI (Gemini) generateContent call ───────────────────

class GeminiClient implements LlmClient {
  GeminiClient({
    required this.apiKey,
    this.model = 'gemini-3.5-flash-lite',
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final String apiKey;
  final String model;
  final http.Client _http;

  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    final res = await _http.post(
      Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent',
      ),
      headers: {
        'Content-Type': 'application/json',
        'x-goog-api-key': apiKey,
      },
      body: jsonEncode({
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
      }),
    );

    if (res.statusCode != 200) {
      throw Exception('Gemini API ${res.statusCode}: ${res.body}');
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final parts =
        (body['candidates'] as List).first['content']['parts'] as List;
    final textPart = parts
        .cast<Map<String, dynamic>>()
        .firstWhere((p) => p['text'] != null);
    return TextReply(textPart['text'] as String);
  }
}

// ── LlmProvider — which backend Agent67 is currently using ───────────────────

enum LlmProvider { claude, gemini }

LlmClient buildLlmClient(
  LlmProvider provider, {
  required String claudeKey,
  required String geminiKey,
}) {
  switch (provider) {
    case LlmProvider.claude:
      return ClaudeClient(apiKey: claudeKey);
    case LlmProvider.gemini:
      return GeminiClient(apiKey: geminiKey);
  }
}

// ── Agent67 — session-scoped conversation history over any LlmClient ─────────

class Agent67 {
  Agent67({
    required this.systemPrompt,
    required this.llm,
    this.tools = const [],
  });

  final String systemPrompt;
  LlmClient llm;
  final List<ToolDef> tools;

  static const _maxHistoryMessages = 40; // ~20 turns

  final List<ChatMessage> _history = [];

  List<ChatMessage> get history => List.unmodifiable(_history);

  void setLlm(LlmClient newLlm) => llm = newLlm;

  /// Sends one user turn to the model and returns its reply — text or a tool
  /// call. Does not touch history; call [completeTurn] once the actual spoken
  /// text for this turn is known (the reply's own text, or a templated
  /// confirmation built after executing a tool call).
  Future<AgentReply> requestReply(String userText) {
    final turnHistory = [..._history, (role: 'user', content: userText)];
    return llm.ask(systemPrompt, turnHistory, tools: tools);
  }

  /// Records one turn in history: the user's message and whatever text was
  /// actually spoken back. A turn that never completes (requestReply threw,
  /// or the caller's tool execution threw) must not leave a dangling
  /// unanswered message in history to confuse the next turn's context.
  void completeTurn(String userText, String spokenText) {
    _history
      ..add((role: 'user', content: userText))
      ..add((role: 'assistant', content: spokenText));
    if (_history.length > _maxHistoryMessages) {
      _history.removeRange(0, _history.length - _maxHistoryMessages);
    }
  }
}
```

- [ ] **Step 2: Replace `test/agent_test.dart` with the version below**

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
  final List<List<ToolDef>> toolsSeen = [];
  int _i = 0;

  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    calls.add(history);
    toolsSeen.add(tools);
    return TextReply(replies[_i++]);
  }
}

class _FailingLlm implements LlmClient {
  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    throw Exception('network down');
  }
}

void main() {
  group('Agent67', () {
    test('first turn sends only the new user message', () async {
      final llm = _FakeLlm(['hi there']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      final reply = await agent.requestReply('hello');

      expect(reply, isA<TextReply>());
      expect((reply as TextReply).text, 'hi there');
      expect(llm.calls.single, [(role: 'user', content: 'hello')]);
    });

    test('requestReply does not record history on its own', () async {
      final llm = _FakeLlm(['hi there']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      await agent.requestReply('hello');

      expect(agent.history, isEmpty);
    });

    test('completeTurn records the user turn and the spoken text', () async {
      final llm = _FakeLlm(['hi there']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      final reply = await agent.requestReply('hello') as TextReply;
      agent.completeTurn('hello', reply.text);

      expect(agent.history, [
        (role: 'user', content: 'hello'),
        (role: 'assistant', content: 'hi there'),
      ]);
    });

    test('second call receives prior turns as history', () async {
      final llm = _FakeLlm(['a', 'b']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      final first = await agent.requestReply('first') as TextReply;
      agent.completeTurn('first', first.text);
      await agent.requestReply('second');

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
        final reply = await agent.requestReply('turn$i') as TextReply;
        agent.completeTurn('turn$i', reply.text);
      }

      expect(agent.history.length, 40);
      // 25 turns = 50 messages; capped to 40 drops the oldest 10 (turns 0-4).
      expect(agent.history.first, (role: 'user', content: 'turn5'));
    });

    test('a failed requestReply does not record anything', () async {
      final agent = Agent67(systemPrompt: 'sys', llm: _FailingLlm());

      await expectLater(() => agent.requestReply('hello'), throwsException);

      expect(agent.history, isEmpty);
    });

    test('setLlm swaps the backend without clearing history', () async {
      final first = _FakeLlm(['a']);
      final agent = Agent67(systemPrompt: 'sys', llm: first);
      final r1 = await agent.requestReply('hello') as TextReply;
      agent.completeTurn('hello', r1.text);

      final second = _FakeLlm(['b']);
      agent.setLlm(second);
      final r2 = await agent.requestReply('again') as TextReply;
      agent.completeTurn('again', r2.text);

      expect(agent.history, [
        (role: 'user', content: 'hello'),
        (role: 'assistant', content: 'a'),
        (role: 'user', content: 'again'),
        (role: 'assistant', content: 'b'),
      ]);
      expect(second.calls.single.length, 3); // full history sent to the new backend
    });

    test('passes its configured tools through to the LLM on every request', () async {
      const tool = ToolDef(name: 't', description: 'd', parameters: {'type': 'object'});
      final llm = _FakeLlm(['hi']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm, tools: const [tool]);

      await agent.requestReply('hello');

      expect(llm.toolsSeen.single, [tool]);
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

      expect(reply, isA<TextReply>());
      expect((reply as TextReply).text, 'hello kid');
      expect(captured.headers['x-api-key'], 'test-key');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['system'], 'sys prompt');
      expect(body['messages'], [
        {'role': 'user', 'content': 'hi'},
      ]);
      expect(body.containsKey('tools'), isFalse);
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

  group('GeminiClient', () {
    test('sends system instruction and history, parses the reply text', () async {
      late http.Request captured;
      final mock = MockClient((request) async {
        captured = request as http.Request;
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {'text': 'hello kid'},
                  ],
                  'role': 'model',
                },
              },
            ],
          }),
          200,
        );
      });
      final client = GeminiClient(apiKey: 'test-key', httpClient: mock);

      final reply = await client.ask('sys prompt', [
        (role: 'user', content: 'hi'),
        (role: 'assistant', content: 'hello'),
      ]);

      expect(reply, isA<TextReply>());
      expect((reply as TextReply).text, 'hello kid');
      expect(captured.headers['x-goog-api-key'], 'test-key');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['systemInstruction'], {
        'parts': [
          {'text': 'sys prompt'},
        ],
      });
      expect(body['contents'], [
        {
          'role': 'user',
          'parts': [
            {'text': 'hi'},
          ],
        },
        {
          'role': 'model',
          'parts': [
            {'text': 'hello'},
          ],
        },
      ]);
      expect(body.containsKey('tools'), isFalse);
    });

    test('throws on a non-200 response', () async {
      final mock = MockClient((request) async => http.Response('server error', 500));
      final client = GeminiClient(apiKey: 'test-key', httpClient: mock);

      expect(
        () => client.ask('sys', [(role: 'user', content: 'hi')]),
        throwsException,
      );
    });
  });

  group('buildLlmClient', () {
    test('returns a ClaudeClient for LlmProvider.claude', () {
      final client = buildLlmClient(LlmProvider.claude, claudeKey: 'ck', geminiKey: 'gk');
      expect(client, isA<ClaudeClient>());
    });

    test('returns a GeminiClient for LlmProvider.gemini', () {
      final client = buildLlmClient(LlmProvider.gemini, claudeKey: 'ck', geminiKey: 'gk');
      expect(client, isA<GeminiClient>());
    });
  });
}
```

- [ ] **Step 3: Run the tests and confirm they pass**

Run: `flutter test test/agent_test.dart`
Expected: all tests PASS (this rewrite doesn't change behavior, only the interface shape).

- [ ] **Step 4: Commit**

```bash
git add lib/agent.dart test/agent_test.dart
git commit -m "refactor(agent): split Agent67.ask into requestReply/completeTurn, add tool-calling types"
```

---

### Task 2: ClaudeClient tool-calling

**Files:**
- Modify: `lib/agent.dart` (`ClaudeClient` only)
- Modify: `test/agent_test.dart` (`ClaudeClient` group only)

**Interfaces:**
- Consumes: `ToolDef`, `AgentReply`, `TextReply`, `ToolCallReply` (Task 1).
- Produces: `ClaudeClient.ask` now sends Anthropic `tools`/`input_schema` when `tools` is non-empty, and returns `ToolCallReply` when Claude responds with a `tool_use` content block.

- [ ] **Step 1: Add these two failing tests inside the `group('ClaudeClient', ...)` block in `test/agent_test.dart`**

```dart
    test('includes tools in the request when tools are supplied', () async {
      late http.Request captured;
      final mock = MockClient((request) async {
        captured = request as http.Request;
        return http.Response(
          jsonEncode({
            'content': [
              {'type': 'text', 'text': 'ok'},
            ],
          }),
          200,
        );
      });
      final client = ClaudeClient(apiKey: 'test-key', httpClient: mock);
      const tool = ToolDef(
        name: 'play_music',
        description: 'Play music',
        parameters: {
          'type': 'object',
          'properties': {
            'query': {'type': 'string'},
          },
          'required': ['query'],
        },
      );

      await client.ask('sys', [(role: 'user', content: 'hi')], tools: const [tool]);

      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['tools'], [
        {
          'name': 'play_music',
          'description': 'Play music',
          'input_schema': {
            'type': 'object',
            'properties': {
              'query': {'type': 'string'},
            },
            'required': ['query'],
          },
        },
      ]);
    });

    test('returns a ToolCallReply when Claude responds with a tool_use block', () async {
      final mock = MockClient((request) async => http.Response(
            jsonEncode({
              'content': [
                {
                  'type': 'tool_use',
                  'id': 'toolu_1',
                  'name': 'play_music',
                  'input': {'query': 'Taylor Swift', 'type': 'track'},
                },
              ],
            }),
            200,
          ));
      final client = ClaudeClient(apiKey: 'test-key', httpClient: mock);

      final reply = await client.ask('sys', [(role: 'user', content: 'play Taylor Swift')]);

      expect(reply, isA<ToolCallReply>());
      final tc = reply as ToolCallReply;
      expect(tc.name, 'play_music');
      expect(tc.args, {'query': 'Taylor Swift', 'type': 'track'});
    });
```

- [ ] **Step 2: Run the tests to verify the two new ones fail**

Run: `flutter test test/agent_test.dart`
Expected: the two new tests FAIL (no `tools` key sent; reply is a `TextReply`, not `ToolCallReply`), all other tests still PASS.

- [ ] **Step 3: Replace `ClaudeClient` in `lib/agent.dart` with the version below**

```dart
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
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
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
        if (tools.isNotEmpty) 'tools': _toolsJson(tools),
      }),
    );

    if (res.statusCode != 200) {
      throw Exception('Claude API ${res.statusCode}: ${res.body}');
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final content = (body['content'] as List).cast<Map<String, dynamic>>();
    for (final block in content) {
      if (block['type'] == 'tool_use') {
        return ToolCallReply(
          block['name'] as String,
          (block['input'] as Map).cast<String, dynamic>(),
        );
      }
    }
    final textBlock = content.firstWhere((b) => b['type'] == 'text');
    return TextReply(textBlock['text'] as String);
  }

  List<Map<String, dynamic>> _toolsJson(List<ToolDef> tools) => tools
      .map((t) => {
            'name': t.name,
            'description': t.description,
            'input_schema': t.parameters,
          })
      .toList();
}
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `flutter test test/agent_test.dart`
Expected: all tests PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/agent.dart test/agent_test.dart
git commit -m "feat(agent): add tool-calling support to ClaudeClient"
```

---

### Task 3: GeminiClient tool-calling

**Files:**
- Modify: `lib/agent.dart` (`GeminiClient` only)
- Modify: `test/agent_test.dart` (`GeminiClient` group only)

**Interfaces:**
- Consumes: `ToolDef`, `AgentReply`, `TextReply`, `ToolCallReply` (Task 1).
- Produces: `GeminiClient.ask` now sends `functionDeclarations` when `tools` is non-empty, and returns `ToolCallReply` when Gemini responds with a `functionCall` part.

- [ ] **Step 1: Add these two failing tests inside the `group('GeminiClient', ...)` block in `test/agent_test.dart`**

```dart
    test('includes functionDeclarations in the request when tools are supplied', () async {
      late http.Request captured;
      final mock = MockClient((request) async {
        captured = request as http.Request;
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {'text': 'ok'},
                  ],
                  'role': 'model',
                },
              },
            ],
          }),
          200,
        );
      });
      final client = GeminiClient(apiKey: 'test-key', httpClient: mock);
      const tool = ToolDef(
        name: 'play_music',
        description: 'Play music',
        parameters: {
          'type': 'object',
          'properties': {
            'query': {'type': 'string'},
          },
          'required': ['query'],
        },
      );

      await client.ask('sys', [(role: 'user', content: 'hi')], tools: const [tool]);

      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['tools'], [
        {
          'functionDeclarations': [
            {
              'name': 'play_music',
              'description': 'Play music',
              'parameters': {
                'type': 'object',
                'properties': {
                  'query': {'type': 'string'},
                },
                'required': ['query'],
              },
            },
          ],
        },
      ]);
    });

    test('returns a ToolCallReply when Gemini responds with a functionCall part', () async {
      final mock = MockClient((request) async => http.Response(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {
                        'functionCall': {
                          'name': 'play_music',
                          'args': {'query': 'Taylor Swift', 'type': 'track'},
                        },
                      },
                    ],
                    'role': 'model',
                  },
                },
              ],
            }),
            200,
          ));
      final client = GeminiClient(apiKey: 'test-key', httpClient: mock);

      final reply = await client.ask('sys', [(role: 'user', content: 'play Taylor Swift')]);

      expect(reply, isA<ToolCallReply>());
      final tc = reply as ToolCallReply;
      expect(tc.name, 'play_music');
      expect(tc.args, {'query': 'Taylor Swift', 'type': 'track'});
    });
```

- [ ] **Step 2: Run the tests to verify the two new ones fail**

Run: `flutter test test/agent_test.dart`
Expected: the two new tests FAIL, all other tests still PASS.

- [ ] **Step 3: Replace `GeminiClient` in `lib/agent.dart` with the version below**

```dart
class GeminiClient implements LlmClient {
  GeminiClient({
    required this.apiKey,
    this.model = 'gemini-3.5-flash-lite',
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final String apiKey;
  final String model;
  final http.Client _http;

  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    final res = await _http.post(
      Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent',
      ),
      headers: {
        'Content-Type': 'application/json',
        'x-goog-api-key': apiKey,
      },
      body: jsonEncode({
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
      }),
    );

    if (res.statusCode != 200) {
      throw Exception('Gemini API ${res.statusCode}: ${res.body}');
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final parts = ((body['candidates'] as List).first['content']['parts'] as List)
        .cast<Map<String, dynamic>>();
    for (final part in parts) {
      if (part['functionCall'] != null) {
        final fc = part['functionCall'] as Map<String, dynamic>;
        return ToolCallReply(
          fc['name'] as String,
          (fc['args'] as Map).cast<String, dynamic>(),
        );
      }
    }
    final textPart = parts.firstWhere((p) => p['text'] != null);
    return TextReply(textPart['text'] as String);
  }

  List<Map<String, dynamic>> _functionDeclarations(List<ToolDef> tools) => tools
      .map((t) => {
            'name': t.name,
            'description': t.description,
            'parameters': t.parameters,
          })
      .toList();
}
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `flutter test test/agent_test.dart`
Expected: all tests PASS.

- [ ] **Step 5: Commit**

```bash
git add lib/agent.dart test/agent_test.dart
git commit -m "feat(agent): add tool-calling support to GeminiClient"
```

---

### Task 4: Spotify module (`spotify.dart`)

**Files:**
- Modify: `pubspec.yaml` (add `spotify_sdk` dependency)
- Create: `lib/spotify.dart`
- Create: `test/spotify_test.dart`

**Interfaces:**
- Consumes: `ToolDef` (Task 1).
- Produces: `spotifyTools` (`List<ToolDef>` with `play_music` and `control_playback`); `SpotifyActionResult({success, trackName, artistName, failureReason})`; `SpotifyRemote` (abstract), `SdkSpotifyRemote` (real implementation); `SpotifyController({remote, httpClient?})` with `play({query, type})`, `pause()`, `resume()`, `skip()`, each returning `Future<SpotifyActionResult>`.

- [ ] **Step 1: Add the `spotify_sdk` dependency to `pubspec.yaml`**

In the `dependencies:` block, add (alphabetical order isn't enforced elsewhere in this file, so add it next to `shared_preferences`):

```yaml
  shared_preferences: ^2.5.5
  spotify_sdk: ^3.0.2
```

Run: `flutter pub get`
Expected: resolves successfully and adds `spotify_sdk` to `pubspec.lock`.

- [ ] **Step 2: Write the failing tests in `test/spotify_test.dart`**

```dart
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:robot67/spotify.dart';

class _FakeRemote implements SpotifyRemote {
  _FakeRemote({
    this.token = 'tok',
    this.connectSucceeds = true,
    this.throwOnAction = false,
  });

  final String token;
  final bool connectSucceeds;
  final bool throwOnAction;

  int getAccessTokenCalls = 0;
  int connectCalls = 0;
  String? lastPlayedUri;
  bool paused = false;
  bool resumed = false;
  bool skipped = false;

  @override
  Future<String> getAccessToken() async {
    getAccessTokenCalls++;
    return token;
  }

  @override
  Future<bool> connect(String accessToken) async {
    connectCalls++;
    return connectSucceeds;
  }

  @override
  Future<void> play(String uri) async {
    if (throwOnAction) throw PlatformException(code: 'err');
    lastPlayedUri = uri;
  }

  @override
  Future<void> pause() async {
    if (throwOnAction) throw PlatformException(code: 'err');
    paused = true;
  }

  @override
  Future<void> resume() async {
    if (throwOnAction) throw PlatformException(code: 'err');
    resumed = true;
  }

  @override
  Future<void> skipNext() async {
    if (throwOnAction) throw PlatformException(code: 'err');
    skipped = true;
  }
}

http.Client _mockSearch(Map<String, dynamic> responseBody, {int status = 200}) {
  return MockClient((request) async => http.Response(jsonEncode(responseBody), status));
}

void main() {
  group('SpotifyController.play', () {
    test('resolves a track match, filters explicit results, and plays it', () async {
      final remote = _FakeRemote();
      final mockClient = _mockSearch({
        'tracks': {
          'items': [
            {
              'name': 'Explicit Song',
              'uri': 'spotify:track:explicit',
              'explicit': true,
              'artists': [
                {'name': 'Some Artist'},
              ],
            },
            {
              'name': 'Shake It Off',
              'uri': 'spotify:track:clean',
              'explicit': false,
              'artists': [
                {'name': 'Taylor Swift'},
              ],
            },
          ],
        },
      });
      final controller = SpotifyController(remote: remote, httpClient: mockClient);

      final result = await controller.play(query: 'Taylor Swift');

      expect(result.success, isTrue);
      expect(result.trackName, 'Shake It Off');
      expect(result.artistName, 'Taylor Swift');
      expect(remote.lastPlayedUri, 'spotify:track:clean');
    });

    test('returns not_found when every match is explicit', () async {
      final remote = _FakeRemote();
      final mockClient = _mockSearch({
        'tracks': {
          'items': [
            {
              'name': 'Explicit Song',
              'uri': 'spotify:track:explicit',
              'explicit': true,
              'artists': [
                {'name': 'Some Artist'},
              ],
            },
          ],
        },
      });
      final controller = SpotifyController(remote: remote, httpClient: mockClient);

      final result = await controller.play(query: 'anything');

      expect(result.success, isFalse);
      expect(result.failureReason, 'not_found');
      expect(remote.lastPlayedUri, isNull);
    });

    test('returns not_found when search has no items', () async {
      final remote = _FakeRemote();
      final mockClient = _mockSearch({
        'tracks': {'items': []},
      });
      final controller = SpotifyController(remote: remote, httpClient: mockClient);

      final result = await controller.play(query: 'nothing matches this');

      expect(result.success, isFalse);
      expect(result.failureReason, 'not_found');
    });

    test('does not require an explicit flag for playlist matches', () async {
      final remote = _FakeRemote();
      final mockClient = _mockSearch({
        'playlists': {
          'items': [
            {'name': 'Happy Hits', 'uri': 'spotify:playlist:happy'},
          ],
        },
      });
      final controller = SpotifyController(remote: remote, httpClient: mockClient);

      final result = await controller.play(query: 'upbeat music', type: 'playlist');

      expect(result.success, isTrue);
      expect(result.trackName, 'Happy Hits');
      expect(result.artistName, isNull);
      expect(remote.lastPlayedUri, 'spotify:playlist:happy');
    });

    test('returns not_connected when the remote fails to connect', () async {
      final remote = _FakeRemote(connectSucceeds: false);
      final mockClient = _mockSearch({});
      final controller = SpotifyController(remote: remote, httpClient: mockClient);

      final result = await controller.play(query: 'anything');

      expect(result.success, isFalse);
      expect(result.failureReason, 'not_connected');
    });

    test('reuses the connection on a second call instead of reconnecting', () async {
      final remote = _FakeRemote();
      final mockClient = _mockSearch({
        'tracks': {
          'items': [
            {
              'name': 'Song',
              'uri': 'spotify:track:1',
              'explicit': false,
              'artists': [
                {'name': 'Artist'},
              ],
            },
          ],
        },
      });
      final controller = SpotifyController(remote: remote, httpClient: mockClient);

      await controller.play(query: 'a');
      await controller.play(query: 'b');

      expect(remote.getAccessTokenCalls, 1);
      expect(remote.connectCalls, 1);
    });
  });

  group('SpotifyController control actions', () {
    test('pause calls through to the remote on success', () async {
      final remote = _FakeRemote();
      final controller = SpotifyController(remote: remote, httpClient: _mockSearch({}));

      final result = await controller.pause();

      expect(result.success, isTrue);
      expect(remote.paused, isTrue);
    });

    test('resume calls through to the remote on success', () async {
      final remote = _FakeRemote();
      final controller = SpotifyController(remote: remote, httpClient: _mockSearch({}));

      final result = await controller.resume();

      expect(result.success, isTrue);
      expect(remote.resumed, isTrue);
    });

    test('skip calls through to the remote on success', () async {
      final remote = _FakeRemote();
      final controller = SpotifyController(remote: remote, httpClient: _mockSearch({}));

      final result = await controller.skip();

      expect(result.success, isTrue);
      expect(remote.skipped, isTrue);
    });

    test('a control action reports nothing_playing when the remote throws', () async {
      final remote = _FakeRemote(throwOnAction: true);
      final controller = SpotifyController(remote: remote, httpClient: _mockSearch({}));

      final result = await controller.pause();

      expect(result.success, isFalse);
      expect(result.failureReason, 'nothing_playing');
    });

    test('reports not_connected when the remote fails to connect', () async {
      final remote = _FakeRemote(connectSucceeds: false);
      final controller = SpotifyController(remote: remote, httpClient: _mockSearch({}));

      final result = await controller.skip();

      expect(result.success, isFalse);
      expect(result.failureReason, 'not_connected');
    });
  });
}
```

- [ ] **Step 3: Run the tests to verify they fail**

Run: `flutter test test/spotify_test.dart`
Expected: FAIL — `lib/spotify.dart` doesn't exist yet.

- [ ] **Step 4: Create `lib/spotify.dart`**

```dart
import 'dart:convert';
import 'package:flutter/services.dart' show PlatformException;
import 'package:http/http.dart' as http;
import 'package:spotify_sdk/spotify_sdk.dart';
import 'agent.dart';

// ── Tool definitions exposed to Agent67 ───────────────────────────────────────

const spotifyTools = [
  ToolDef(
    name: 'play_music',
    description:
        'Play a song, artist, or mood/genre playlist on Spotify. Call this '
        'whenever the kid asks to play or hear specific music.',
    parameters: {
      'type': 'object',
      'properties': {
        'query': {
          'type': 'string',
          'description':
              'What to search for, e.g. "Shake It Off" or "Taylor Swift" or '
              '"upbeat music"',
        },
        'type': {
          'type': 'string',
          'enum': ['track', 'playlist', 'artist'],
          'description':
              'track for a specific song or artist name, playlist for a '
              'mood/genre request',
        },
      },
      'required': ['query'],
    },
  ),
  ToolDef(
    name: 'control_playback',
    description: 'Pause, resume, or skip the currently playing Spotify music.',
    parameters: {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['pause', 'resume', 'skip'],
        },
      },
      'required': ['action'],
    },
  ),
];

// ── Result of a Spotify action, for the caller to turn into spoken text ──────

class SpotifyActionResult {
  const SpotifyActionResult({
    required this.success,
    this.trackName,
    this.artistName,
    this.failureReason,
  });

  final bool success;
  final String? trackName;
  final String? artistName;
  // 'not_found' | 'not_connected' | 'no_premium' | 'network' | 'nothing_playing'
  final String? failureReason;
}

// ── SpotifyRemote — thin seam over the SpotifySdk platform channel ──────────

abstract class SpotifyRemote {
  Future<String> getAccessToken();
  Future<bool> connect(String accessToken);
  Future<void> play(String uri);
  Future<void> pause();
  Future<void> resume();
  Future<void> skipNext();
}

class SdkSpotifyRemote implements SpotifyRemote {
  SdkSpotifyRemote({required this.clientId, required this.redirectUrl});

  final String clientId;
  final String redirectUrl;

  @override
  Future<String> getAccessToken() => SpotifySdk.getAccessToken(
        clientId: clientId,
        redirectUrl: redirectUrl,
        scope: 'app-remote-control',
      );

  @override
  Future<bool> connect(String accessToken) => SpotifySdk.connectToSpotifyRemote(
        clientId: clientId,
        redirectUrl: redirectUrl,
        accessToken: accessToken,
      );

  @override
  Future<void> play(String uri) => SpotifySdk.play(spotifyUri: uri);

  @override
  Future<void> pause() => SpotifySdk.pause();

  @override
  Future<void> resume() => SpotifySdk.resume();

  @override
  Future<void> skipNext() => SpotifySdk.skipNext();
}

// ── SpotifyController — search + playback, Spotify's own domain logic ───────

class _SearchMatch {
  _SearchMatch({required this.uri, required this.name, this.artistName});
  final String uri;
  final String name;
  final String? artistName;
}

class SpotifyController {
  SpotifyController({required SpotifyRemote remote, http.Client? httpClient})
      : _remote = remote,
        _http = httpClient ?? http.Client();

  final SpotifyRemote _remote;
  final http.Client _http;
  String? _token;
  bool _connected = false;

  Future<SpotifyActionResult> play({
    required String query,
    String type = 'track',
  }) async {
    try {
      final token = await _ensureConnected();
      if (token == null) {
        return const SpotifyActionResult(success: false, failureReason: 'not_connected');
      }
      final match = await _search(token: token, query: query, type: type);
      if (match == null) {
        return const SpotifyActionResult(success: false, failureReason: 'not_found');
      }
      await _remote.play(match.uri);
      return SpotifyActionResult(
        success: true,
        trackName: match.name,
        artistName: match.artistName,
      );
    } on PlatformException {
      _connected = false;
      return const SpotifyActionResult(success: false, failureReason: 'no_premium');
    } catch (_) {
      return const SpotifyActionResult(success: false, failureReason: 'network');
    }
  }

  Future<SpotifyActionResult> pause() => _controlAction(_remote.pause);
  Future<SpotifyActionResult> resume() => _controlAction(_remote.resume);
  Future<SpotifyActionResult> skip() => _controlAction(_remote.skipNext);

  Future<SpotifyActionResult> _controlAction(Future<void> Function() action) async {
    try {
      final token = await _ensureConnected();
      if (token == null) {
        return const SpotifyActionResult(success: false, failureReason: 'not_connected');
      }
      await action();
      return const SpotifyActionResult(success: true);
    } on PlatformException {
      _connected = false;
      return const SpotifyActionResult(success: false, failureReason: 'nothing_playing');
    } catch (_) {
      return const SpotifyActionResult(success: false, failureReason: 'network');
    }
  }

  Future<String?> _ensureConnected() async {
    if (_connected && _token != null) return _token;
    try {
      final token = await _remote.getAccessToken();
      final connected = await _remote.connect(token);
      if (!connected) return null;
      _token = token;
      _connected = true;
      return token;
    } catch (_) {
      return null;
    }
  }

  Future<_SearchMatch?> _search({
    required String token,
    required String query,
    required String type,
  }) async {
    final res = await _http.get(
      Uri.https('api.spotify.com', '/v1/search', {
        'q': query,
        'type': type,
        'limit': '10',
      }),
      headers: {'Authorization': 'Bearer $token'},
    );
    if (res.statusCode != 200) return null;

    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final section = body['${type}s'] as Map<String, dynamic>?;
    final items = (section?['items'] as List?) ?? const [];

    for (final raw in items) {
      if (raw == null) continue; // Spotify can return null slots for unavailable items
      final item = raw as Map<String, dynamic>;
      // Only track objects carry an `explicit` flag — playlists/artists don't.
      if (type == 'track' && item['explicit'] == true) continue;

      final name = item['name'] as String?;
      final uri = item['uri'] as String?;
      if (name == null || uri == null) continue;

      String? artistName;
      if (type == 'track') {
        final artists = item['artists'] as List?;
        if (artists != null && artists.isNotEmpty) {
          artistName = (artists.first as Map<String, dynamic>)['name'] as String?;
        }
      }
      return _SearchMatch(uri: uri, name: name, artistName: artistName);
    }
    return null;
  }
}
```

- [ ] **Step 5: Run the tests to verify they pass**

Run: `flutter test test/spotify_test.dart`
Expected: all tests PASS.

- [ ] **Step 6: Commit**

```bash
git add pubspec.yaml pubspec.lock lib/spotify.dart test/spotify_test.dart
git commit -m "feat(spotify): add SpotifyController, tool defs, and App Remote wrapper"
```

---

### Task 5: Android manifest + Spotify Dashboard/env setup

**Files:**
- Modify: `android/app/src/main/AndroidManifest.xml`
- Manual (not code): Spotify Developer Dashboard registration, `dart_defines.env`

**Interfaces:** None — this task is config/registration only, independent of every other task.

- [ ] **Step 1: Replace `android/app/src/main/AndroidManifest.xml` with the version below**

```xml
<manifest xmlns:android="http://schemas.android.com/apk/res/android">

    <uses-permission android:name="android.permission.RECORD_AUDIO"/>
    <uses-permission android:name="android.permission.INTERNET"/>

    <application
        android:label="Boo"
        android:name="${applicationName}"
        android:icon="@mipmap/ic_launcher">
        <activity
            android:name=".MainActivity"
            android:exported="true"
            android:launchMode="singleTop"
            android:taskAffinity=""
            android:theme="@style/LaunchTheme"
            android:configChanges="orientation|keyboardHidden|keyboard|screenSize|smallestScreenSize|locale|layoutDirection|fontScale|screenLayout|density|uiMode"
            android:hardwareAccelerated="true"
            android:windowSoftInputMode="adjustResize">
            <meta-data
              android:name="io.flutter.embedding.android.NormalTheme"
              android:resource="@style/NormalTheme"
              />
            <intent-filter>
                <action android:name="android.intent.action.MAIN"/>
                <category android:name="android.intent.category.LAUNCHER"/>
            </intent-filter>
        </activity>
        <activity
            android:name="com.spotify.sdk.android.auth.browser.RedirectUriReceiverActivity"
            android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.VIEW"/>
                <category android:name="android.intent.category.DEFAULT"/>
                <category android:name="android.intent.category.BROWSABLE"/>
                <data
                    android:scheme="spotify-sdk"
                    android:host="auth"/>
            </intent-filter>
        </activity>
        <meta-data
            android:name="flutterEmbedding"
            android:value="2" />
    </application>

    <queries>
        <intent>
            <action android:name="android.intent.action.PROCESS_TEXT"/>
            <data android:mimeType="text/plain"/>
        </intent>
        <intent>
            <action android:name="android.speech.RecognitionService"/>
        </intent>
        <package android:name="com.spotify.music" />
    </queries>
</manifest>
```

This adds `RedirectUriReceiverActivity` (provided by the `spotify-auth` library Task 4's `spotify_sdk` dependency pulls in — not something this repo defines) listening on `spotify-sdk://auth`, and declares `com.spotify.music` for Android 11+ package visibility so the app can detect/bind to the Spotify app.

- [ ] **Step 2: Confirm the app still builds**

Run: `flutter build apk --debug --dart-define-from-file=dart_defines.env`
Expected: BUILD SUCCESSFUL. (The manifest change alone shouldn't break anything; this also exercises the `spotify_sdk` Gradle integration added in Task 4.)

- [ ] **Step 3: Register the app in the Spotify Developer Dashboard (manual, requires your Spotify account — not something to script)**

1. Go to the Spotify Developer Dashboard and create an app.
2. Set the **Redirect URI** to exactly `spotify-sdk://auth` (matches the manifest's intent filter above).
3. Get the debug keystore's SHA-1 fingerprint:

```powershell
keytool -list -v -alias androiddebugkey -keystore "$env:USERPROFILE\.android\debug.keystore" -storepass android -keypass android
```

4. Add the SHA-1 from that output, and the package name `com.example.robot67`, to the app's settings in the dashboard.
5. Copy the app's **Client ID** from the dashboard.

- [ ] **Step 4: Add the Client ID and redirect URL to `dart_defines.env` (gitignored — edit it directly, do not commit it)**

Add these two lines to `dart_defines.env`, alongside the existing `CLAUDE_API_KEY`/`GEMINI_API_KEY` lines:

```
SPOTIFY_CLIENT_ID=<the Client ID from the dashboard>
SPOTIFY_REDIRECT_URL=spotify-sdk://auth
```

- [ ] **Step 5: Commit the manifest change only**

```bash
git add android/app/src/main/AndroidManifest.xml
git commit -m "feat(android): register Spotify redirect activity and package visibility"
```

---

### Task 6: Wire it up in `main.dart`

**Files:**
- Modify: `lib/main.dart`
- Create: `test/spotify_confirmation_test.dart`

**Interfaces:**
- Consumes: `AgentReply`, `TextReply`, `ToolCallReply`, `Agent67.requestReply`/`completeTurn` (Task 1, 2, 3); `SpotifyController`, `SdkSpotifyRemote`, `SpotifyActionResult`, `spotifyTools` (Task 4); the Android/config setup from Task 5 must be done before this can be verified on-device.
- Produces: `spotifyConfirmation(action, result) → String` (public, unit-tested).

This task depends on Tasks 1–5 all being complete.

- [ ] **Step 1: Add the import**

In `lib/main.dart`, after `import 'agent.dart';` (currently line 5), add:

```dart
import 'spotify.dart';
```

- [ ] **Step 2: Add the Spotify config consts**

After the existing const block (currently lines 12-14):

```dart
const String _apiKey = String.fromEnvironment('CLAUDE_API_KEY');
const String _geminiApiKey = String.fromEnvironment('GEMINI_API_KEY');
const String _llmProviderPrefKey = 'llm_provider';
```

add:

```dart
const String _spotifyClientId = String.fromEnvironment('SPOTIFY_CLIENT_ID');
const String _spotifyRedirectUrl = String.fromEnvironment('SPOTIFY_REDIRECT_URL');
```

- [ ] **Step 3: Add the `spotifyConfirmation` top-level function**

Add this directly above `void main() async {` (currently line 77):

```dart
String spotifyConfirmation(String action, SpotifyActionResult result) {
  if (!result.success) {
    switch (result.failureReason) {
      case 'not_found':
        return "I couldn't find that on Spotify.";
      case 'nothing_playing':
        return "There's no music playing right now.";
      default: // not_connected, no_premium, network
        return "Spotify isn't hooked up right now.";
    }
  }
  switch (action) {
    case 'play':
      return result.artistName != null
          ? 'Playing ${result.trackName} by ${result.artistName}!'
          : 'Playing ${result.trackName}!';
    case 'pause':
      return 'Pausing the music!';
    case 'resume':
      return 'Here we go again!';
    case 'skip':
      return 'Skipping to the next song!';
    default:
      return 'Done!';
  }
}
```

- [ ] **Step 4: Write the failing tests in `test/spotify_confirmation_test.dart`**

```dart
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/main.dart' hide main;
import 'package:robot67/spotify.dart';

void main() {
  group('spotifyConfirmation', () {
    test('play success with an artist', () {
      const result = SpotifyActionResult(
        success: true,
        trackName: 'Shake It Off',
        artistName: 'Taylor Swift',
      );
      expect(spotifyConfirmation('play', result), 'Playing Shake It Off by Taylor Swift!');
    });

    test('play success without an artist (playlist)', () {
      const result = SpotifyActionResult(success: true, trackName: 'Happy Hits');
      expect(spotifyConfirmation('play', result), 'Playing Happy Hits!');
    });

    test('play failure: not_found', () {
      const result = SpotifyActionResult(success: false, failureReason: 'not_found');
      expect(spotifyConfirmation('play', result), "I couldn't find that on Spotify.");
    });

    test('play failure: not_connected', () {
      const result = SpotifyActionResult(success: false, failureReason: 'not_connected');
      expect(spotifyConfirmation('play', result), "Spotify isn't hooked up right now.");
    });

    test('pause success', () {
      const result = SpotifyActionResult(success: true);
      expect(spotifyConfirmation('pause', result), 'Pausing the music!');
    });

    test('resume success', () {
      const result = SpotifyActionResult(success: true);
      expect(spotifyConfirmation('resume', result), 'Here we go again!');
    });

    test('skip success', () {
      const result = SpotifyActionResult(success: true);
      expect(spotifyConfirmation('skip', result), 'Skipping to the next song!');
    });

    test('control action failure: nothing_playing', () {
      const result = SpotifyActionResult(success: false, failureReason: 'nothing_playing');
      expect(spotifyConfirmation('pause', result), "There's no music playing right now.");
    });
  });
}
```

- [ ] **Step 5: Run the tests to verify they fail**

Run: `flutter test test/spotify_confirmation_test.dart`
Expected: FAIL — `spotifyConfirmation` doesn't exist in `lib/main.dart` yet... unless Step 3 was already done. If Step 3 is already in place, run this after Step 3 instead to confirm it PASSES immediately (there's no implementation ordering issue since `spotifyConfirmation` is pure and self-contained — Steps 3-5 can be done in either order as long as both land before Step 6).

- [ ] **Step 6: Add the `_spotify` field**

In `_Home67State`, after `late final Agent67 _agent;` (currently line 119):

```dart
  late final Agent67 _agent;
```

add:

```dart
  late final SpotifyController _spotify;
```

- [ ] **Step 7: Wire `_spotify` and `spotifyTools` into `initState`**

Replace the current `initState` (lines 138-149):

```dart
  @override
  void initState() {
    super.initState();
    _agent = Agent67(
      systemPrompt: _spine,
      llm: buildLlmClient(_llmProvider, claudeKey: _apiKey, geminiKey: _geminiApiKey),
    );
    _wakeWord = WakeWordDetector(onDetected: _onMicTap);
    _initStt();
    _initTts();
    _initWakeWord();
    _loadLlmProvider();
  }
```

with:

```dart
  @override
  void initState() {
    super.initState();
    _spotify = SpotifyController(
      remote: SdkSpotifyRemote(
        clientId: _spotifyClientId,
        redirectUrl: _spotifyRedirectUrl,
      ),
    );
    _agent = Agent67(
      systemPrompt: _spine,
      llm: buildLlmClient(_llmProvider, claudeKey: _apiKey, geminiKey: _geminiApiKey),
      tools: spotifyTools,
    );
    _wakeWord = WakeWordDetector(onDetected: _onMicTap);
    _initStt();
    _initTts();
    _initWakeWord();
    _loadLlmProvider();
  }
```

- [ ] **Step 8: Replace `_sendToClaude` and add `_runTool`/`_controlResultFor`**

Replace the current `_sendToClaude` method (lines 469-494):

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

with:

```dart
  Future<void> _sendToClaude(String text) async {
    await _stt.stop();
    setState(() => _state = AppState.processing);

    try {
      _agentStopwatch
        ..reset()
        ..start();
      final reply = await _agent.requestReply(text);
      _agentStopwatch.stop();
      _agentMs = _agentStopwatch.elapsedMilliseconds;

      final String spokenText;
      if (reply is ToolCallReply) {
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
    } catch (e) {
      _setError('Connection error — check internet.');
    }
  }

  Future<String> _runTool(String name, Map<String, dynamic> args) async {
    switch (name) {
      case 'play_music':
        final result = await _spotify.play(
          query: args['query'] as String,
          type: (args['type'] as String?) ?? 'track',
        );
        return spotifyConfirmation('play', result);
      case 'control_playback':
        final action = args['action'] as String;
        final result = await _controlResultFor(action);
        return spotifyConfirmation(action, result);
      default:
        return "I'm not sure how to do that.";
    }
  }

  Future<SpotifyActionResult> _controlResultFor(String action) {
    switch (action) {
      case 'pause':
        return _spotify.pause();
      case 'resume':
        return _spotify.resume();
      case 'skip':
        return _spotify.skip();
      default:
        return Future.value(
          const SpotifyActionResult(success: false, failureReason: 'network'),
        );
    }
  }
```

- [ ] **Step 9: Run the full test suite**

Run: `flutter test`
Expected: all tests PASS across every file (`agent_test.dart`, `spotify_test.dart`, `spotify_confirmation_test.dart`, `face_test.dart`, `speech_test.dart`, `stt_turn_test.dart`, `wake_word_test.dart`).

- [ ] **Step 10: Manual on-device verification (cannot be automated — requires the physical Pixel, the Spotify app, and the Premium account)**

Run: `flutter run --dart-define-from-file=dart_defines.env`

Verify each of these by talking to 67:
- "Play some Taylor Swift" → music starts playing on the Pixel with no Spotify UI shown, 67 says "Playing ... by Taylor Swift!"
- "Pause the music" → playback pauses, 67 says "Pausing the music!"
- "Keep playing" / "unpause" → playback resumes, 67 says "Here we go again!"
- "Skip this song" → next track plays, 67 says "Skipping to the next song!"
- Ask for something that doesn't exist on Spotify (e.g. gibberish) → 67 says "I couldn't find that on Spotify." without crashing.
- Force a disconnected state (e.g. force-stop the Spotify app first, then ask to play something) → 67 says "Spotify isn't hooked up right now." without crashing, and the conversation continues normally afterward.

If any `failureReason` mapping turns out wrong in practice (e.g. `PlatformException` codes don't line up with `no_premium` vs `not_connected` the way `SpotifyController` currently guesses), note the actual exception `code`/`message` seen in logcat and refine the `catch` blocks in `lib/spotify.dart` accordingly — this classification was written from API docs, not a live device, so it's the one part of this plan most likely to need a follow-up tweak.

- [ ] **Step 11: Commit**

```bash
git add lib/main.dart test/spotify_confirmation_test.dart
git commit -m "feat(main): wire Spotify tool-calling into the voice loop"
```
