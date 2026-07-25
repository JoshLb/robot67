# Gemini Flash-Lite Integration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add `GeminiClient` as a second `LlmClient`, selectable live from the settings sheet, persisted across app restarts, alongside the existing `ClaudeClient`.

**Architecture:** Everything stays inside the existing `lib/agent.dart` (no new files) plus targeted edits to `lib/main.dart`'s settings sheet. `GeminiClient` mirrors `ClaudeClient`'s shape; a `LlmProvider` enum + `buildLlmClient` factory pick between them; `Agent67.llm` becomes mutable so switching providers mid-conversation keeps history intact.

**Tech Stack:** Flutter/Dart, `package:http`, new dependency `package:shared_preferences`.

## Global Constraints

- Gemini model: `gemini-3.5-flash-lite` (not `gemini-2.5-flash-lite` — that one 404s as deprecated-for-new-keys, confirmed by live API test against this project's key).
- Gemini auth header is `x-goog-api-key` (not `x-api-key`), and role `"model"` (not `"assistant"`).
- SharedPreferences key: `'llm_provider'`, stored value `'claude'` or `'gemini'`.
- Default provider when no preference is saved yet: `LlmProvider.gemini`.
- `CLAUDE_API_KEY` and `GEMINI_API_KEY` already exist in `dart_defines.env` — no changes needed there.
- No new files; no `lib/agent/` folder split or `lib/prompts.dart` extraction (explicitly deferred in the spec).
- Windows test runs must use `flutter test --concurrency=1` (default concurrency is unreliable on this machine per prior session notes).

---

### Task 1: `GeminiClient`

**Files:**
- Modify: `lib/agent.dart` (insert after `ClaudeClient`, i.e. after line 52, before the `Agent67` section comment on line 54)
- Test: `test/agent_test.dart` (add a `GeminiClient` group after the existing `ClaudeClient` group)

**Interfaces:**
- Consumes: `LlmClient` (line 10-12 of `lib/agent.dart`), `ChatMessage` (line 6).
- Produces: `class GeminiClient implements LlmClient` with constructor `GeminiClient({required String apiKey, String model = 'gemini-3.5-flash-lite', http.Client? httpClient})`. Later tasks (Task 2's `buildLlmClient`) construct it as `GeminiClient(apiKey: geminiKey)`.

- [ ] **Step 1: Write the failing tests**

Add to `test/agent_test.dart`, after the closing `});` of the existing `group('ClaudeClient', ...)` block (currently ending at line 129) and before the final `}` of `main()`:

```dart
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

      expect(reply, 'hello kid');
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
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `flutter test test/agent_test.dart --concurrency=1`
Expected: FAIL — compile error, `GeminiClient` isn't defined (`lib/agent.dart` doesn't have the class yet).

- [ ] **Step 3: Implement `GeminiClient`**

Insert into `lib/agent.dart`, immediately after the `ClaudeClient` class closes (after line 52) and before the `// ── Agent67 ...` banner comment (line 54):

```dart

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
  Future<String> ask(String systemPrompt, List<ChatMessage> history) async {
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
    return (body['candidates'] as List).first['content']['parts'].first['text']
        as String;
  }
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `flutter test test/agent_test.dart --concurrency=1`
Expected: PASS, all tests in `test/agent_test.dart` (including the new `GeminiClient` group).

- [ ] **Step 5: Commit**

```bash
git add lib/agent.dart test/agent_test.dart
git commit -m "feat: add GeminiClient (Gemini Flash-Lite via Google AI API)"
```

---

### Task 2: `LlmProvider` selection + `Agent67.setLlm`

**Files:**
- Modify: `lib/agent.dart` (add enum + factory near the top; make `Agent67.llm` mutable)
- Test: `test/agent_test.dart` (add `buildLlmClient` group; add one test to the existing `Agent67` group)

**Interfaces:**
- Consumes: `ClaudeClient` (Task 1's predecessor, already in file), `GeminiClient` (Task 1), `Agent67` (existing).
- Produces: `enum LlmProvider { claude, gemini }`; `LlmClient buildLlmClient(LlmProvider provider, {required String claudeKey, required String geminiKey})`; `Agent67.setLlm(LlmClient newLlm)`. Task 3 (`main.dart`) calls all three by these exact names.

- [ ] **Step 1: Write the failing tests**

Add to `test/agent_test.dart`, as a new top-level group (place it after the `GeminiClient` group added in Task 1, before the final closing `}` of `main()`):

```dart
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
```

Add this test inside the existing `group('Agent67', ...)` block (after the `'a failed call does not record the user turn'` test, i.e. after line 88, before the group's closing `});`):

```dart
    test('setLlm swaps the backend without clearing history', () async {
      final first = _FakeLlm(['a']);
      final agent = Agent67(systemPrompt: 'sys', llm: first);
      await agent.ask('hello');

      final second = _FakeLlm(['b']);
      agent.setLlm(second);
      await agent.ask('again');

      expect(agent.history, [
        (role: 'user', content: 'hello'),
        (role: 'assistant', content: 'a'),
        (role: 'user', content: 'again'),
        (role: 'assistant', content: 'b'),
      ]);
      expect(second.calls.single.length, 3); // full history sent to the new backend
    });
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `flutter test test/agent_test.dart --concurrency=1`
Expected: FAIL — compile errors, `buildLlmClient` and `LlmProvider` aren't defined, `Agent67.setLlm` isn't defined.

- [ ] **Step 3: Implement `LlmProvider` + `buildLlmClient`**

Insert into `lib/agent.dart`, immediately after the `GeminiClient` class added in Task 1 (and before the `// ── Agent67 ...` banner):

```dart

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
```

- [ ] **Step 4: Make `Agent67.llm` mutable and add `setLlm`**

In `lib/agent.dart`, in the `Agent67` class:

Change:
```dart
  final String systemPrompt;
  final LlmClient llm;
```
to:
```dart
  final String systemPrompt;
  LlmClient llm;
```

Add this method immediately after the `history` getter (after `List<ChatMessage> get history => List.unmodifiable(_history);`):
```dart

  void setLlm(LlmClient newLlm) => llm = newLlm;
```

- [ ] **Step 5: Run tests to verify they pass**

Run: `flutter test test/agent_test.dart --concurrency=1`
Expected: PASS, all tests in `test/agent_test.dart`.

- [ ] **Step 6: Commit**

```bash
git add lib/agent.dart test/agent_test.dart
git commit -m "feat: add LlmProvider selection and Agent67.setLlm"
```

---

### Task 3: Wire provider selection into `main.dart`

**Files:**
- Modify: `pubspec.yaml` (add `shared_preferences` dependency)
- Modify: `lib/main.dart`

**Interfaces:**
- Consumes: `LlmProvider`, `buildLlmClient`, `Agent67.setLlm` (Task 2); `ClaudeClient` (already imported via `agent.dart`).
- Produces: a live "AI MODEL" toggle in the settings bottom sheet; no new public API (this is the leaf/UI task).

- [ ] **Step 1: Add the `shared_preferences` dependency**

Run: `flutter pub add shared_preferences`
Expected: Output ending in something like `Changed N dependencies!`, with `shared_preferences: ^<version>` added to `pubspec.yaml`'s `dependencies:` section and `pubspec.lock` updated.

- [ ] **Step 2: Add import and top-level consts**

In `lib/main.dart`, add the import after the existing `import 'wake_word.dart';` (line 9):

```dart
import 'package:shared_preferences/shared_preferences.dart';
```

Add these two consts immediately after the existing `const String _apiKey = String.fromEnvironment('CLAUDE_API_KEY');` (line 11):

```dart
const String _geminiApiKey = String.fromEnvironment('GEMINI_API_KEY');
const String _llmProviderPrefKey = 'llm_provider';
```

- [ ] **Step 3: Add state field and build the initial client via the factory**

In `_Home67State`, add a new field right after `late final WakeWordDetector _wakeWord;` (line 117):

```dart
  LlmProvider _llmProvider = LlmProvider.gemini;
```

Change `initState` (currently lines 133-141):
```dart
  @override
  void initState() {
    super.initState();
    _agent = Agent67(systemPrompt: _spine, llm: ClaudeClient(apiKey: _apiKey));
    _wakeWord = WakeWordDetector(onDetected: _onMicTap);
    _initStt();
    _initTts();
    _initWakeWord();
  }
```
to:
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

- [ ] **Step 4: Add the load/persist/set methods**

Insert these three methods into `_Home67State`, immediately before `void _openVoiceSettings() {` (line 235):

```dart
  Future<void> _loadLlmProvider() async {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString(_llmProviderPrefKey);
    final provider = stored == 'claude' ? LlmProvider.claude : LlmProvider.gemini;
    if (provider != _llmProvider && mounted) {
      setState(() {
        _llmProvider = provider;
        _agent.setLlm(buildLlmClient(provider, claudeKey: _apiKey, geminiKey: _geminiApiKey));
      });
    }
  }

  Future<void> _persistLlmProvider(LlmProvider provider) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _llmProviderPrefKey,
      provider == LlmProvider.claude ? 'claude' : 'gemini',
    );
  }

  void _setLlmProvider(LlmProvider provider) {
    if (provider == _llmProvider) return;
    setState(() {
      _llmProvider = provider;
      _agent.setLlm(buildLlmClient(provider, claudeKey: _apiKey, geminiKey: _geminiApiKey));
    });
    _persistLlmProvider(provider);
  }

  Widget _llmProviderChip(String label, LlmProvider provider, StateSetter setSheet) {
    final selected = _llmProvider == provider;
    return GestureDetector(
      onTap: () {
        _setLlmProvider(provider);
        setSheet(() {});
      },
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? Colors.white : Colors.white12,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? Colors.black : Colors.white54,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

```

- [ ] **Step 5: Add the "AI MODEL" section to the settings sheet**

In `lib/main.dart`, inside `_openVoiceSettings`'s `builder: (ctx, setSheet) { ... }`, insert this immediately after the `const SizedBox(height: 20),` that follows the drag-handle `Center(child: Container(...))` (line 263) and before `_sheetLabel('SPEED'),` (line 264):

```dart
                  _sheetLabel('AI MODEL'),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(child: _llmProviderChip('Claude', LlmProvider.claude, setSheet)),
                      const SizedBox(width: 8),
                      Expanded(child: _llmProviderChip('Gemini', LlmProvider.gemini, setSheet)),
                    ],
                  ),
                  const SizedBox(height: 16),
```

- [ ] **Step 6: Verify no analyzer regressions**

Run: `flutter analyze`
Expected: Same pre-existing issue count as before this task (no new errors/warnings introduced — see `.superpowers/sdd/progress.md` for the known baseline of 8 pre-existing, unrelated issues).

- [ ] **Step 7: Run the full test suite**

Run: `flutter test --concurrency=1`
Expected: All tests pass (28 pre-existing + new tests added in Tasks 1-2).

- [ ] **Step 8: Commit**

```bash
git add pubspec.yaml pubspec.lock lib/main.dart
git commit -m "feat: wire Gemini/Claude provider toggle into settings sheet"
```

- [ ] **Step 9: Manual on-device verification (human)**

Not automatable — requires the physical Pixel 7a:
1. Build and run on-device (`flutter run --dart-define-from-file=dart_defines.env`).
2. Open settings (⊞) — confirm "AI MODEL" row shows Claude/Gemini chips, Gemini highlighted by default on a fresh install.
3. Have a short conversation, then switch to Claude mid-conversation — confirm the next reply still arrives and a history-dependent follow-up ("what about the thing you just said") still resolves correctly.
4. Restart the app — confirm the previously selected provider (Claude) is still active (chip still highlighted, first reply comes from Claude not Gemini).

---

## Self-Review Notes

- **Spec coverage:** `GeminiClient` (Task 1) ✓, model correction to `gemini-3.5-flash-lite` (Task 1, Global Constraints) ✓, `LlmProvider`/`buildLlmClient`/persistence key/default (Task 2 + Task 3) ✓, `Agent67.setLlm` preserving history (Task 2) ✓, settings-sheet UI placement (Task 3) ✓, deferred folder reorg explicitly excluded (Global Constraints) ✓, testing per spec (unit tests in Tasks 1-2, manual checklist in Task 3) ✓.
- **Placeholder scan:** none — every step has complete code or an exact command with expected output.
- **Type consistency:** `LlmProvider`, `buildLlmClient(provider, {claudeKey, geminiKey})`, `Agent67.setLlm(LlmClient)` are defined once in Task 2 and used with identical signatures in Task 3; `GeminiClient(apiKey:, model:, httpClient:)` defined in Task 1 matches its one use site in Task 2's `buildLlmClient`.
