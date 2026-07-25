# Gemini Flash-Lite Integration: Design Spec

**Date:** 2026-07-25
**Status:** Approved
**Depends on:** WS10 (`LlmClient` seam, `Agent67`, complete)

---

## Goal

Add Gemini Flash-Lite as a second, switchable `LlmClient` alongside `ClaudeClient`, selectable live from the app's settings UI (not a rebuild-required flag), with the choice persisted across restarts.

WS10's spec explicitly called this out as "Model swap execution — out of scope, interface only." This is that follow-up.

---

## Architecture

Stays inside the existing `lib/agent.dart` — no new files, no folder split. (A broader reorg — `lib/agent/` split into per-client files, `lib/prompts.dart` extracted from `main.dart`'s inline `_spine` string — was discussed and **deferred**; revisit once a third provider or a second prompt actually shows up. Not part of this design.)

### `GeminiClient` (new, in `lib/agent.dart`)

Mirrors `ClaudeClient`'s shape exactly: same constructor pattern (`apiKey` required, `model` defaulted, optional `httpClient` for tests), same `implements LlmClient`, same "throw `Exception` on non-200" convention.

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
  Future<String> ask(String systemPrompt, List<ChatMessage> history) async {
    final res = await _http.post(
      Uri.parse('https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent'),
      headers: {'Content-Type': 'application/json', 'x-goog-api-key': apiKey},
      body: jsonEncode({
        'systemInstruction': {'parts': [{'text': systemPrompt}]},
        'contents': history.map((m) => {
          'role': m.role == 'assistant' ? 'model' : 'user',
          'parts': [{'text': m.content}],
        }).toList(),
        'generationConfig': {'maxOutputTokens': 120},
      }),
    );
    if (res.statusCode != 200) {
      throw Exception('Gemini API ${res.statusCode}: ${res.body}');
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    return (body['candidates'] as List).first['content']['parts'].first['text'] as String;
  }
}
```

**Model choice:** `gemini-2.5-flash-lite` (the originally planned default) was live-tested against the project's API key and returns HTTP 404 — "no longer available to new users." `gemini-3.5-flash-lite` was live-tested and confirmed working (current GA flash-lite tier as of this session). Use `gemini-3.5-flash-lite` as the default `model`.

**Mapping differences from Claude, handled entirely inside `GeminiClient`** (no changes to `ChatMessage` or `Agent67`):
- Auth header: `x-goog-api-key` instead of `x-api-key`.
- System prompt: `systemInstruction.parts[0].text` instead of a top-level `system` string.
- History: `contents[].parts[0].text` instead of `messages[].content`.
- Assistant role: Gemini uses `"model"`, not `"assistant"` — mapped at the call boundary.

### Provider selection (`lib/agent.dart`)

```dart
enum LlmProvider { claude, gemini }
```

- Persisted via a new `shared_preferences` dependency (add to `pubspec.yaml`), under key `llm_provider`, storing `'claude'` or `'gemini'`.
- Defaults to `gemini` when no preference is saved yet (fresh install).
- A small factory, e.g. `LlmClient buildLlmClient(LlmProvider provider, {required String claudeKey, required String geminiKey})`, constructs the right client from the two dart-define keys (`CLAUDE_API_KEY`, `GEMINI_API_KEY` — both already present in `dart_defines.env`).

### `Agent67` change (`lib/agent.dart`)

`llm` becomes mutable (drop `final`) with a swap method:

```dart
void setLlm(LlmClient newLlm) => llm = newLlm;
```

Switching providers mid-session keeps `_history` intact — the kid's conversation continues, just answered by a different model on the next turn. (`llm` field type changes from `final LlmClient llm` to `LlmClient llm`.)

### `main.dart` changes

- `initState()`: load persisted `LlmProvider` (via `SharedPreferences.getInstance()`), build the initial `LlmClient` via the factory, construct `_agent` as today.
- New "AI MODEL" row added to the existing settings bottom sheet (`_openVoiceSettings`), styled like the existing "VOICE" section — two selectable chips, **Claude** / **Gemini**. Tapping one:
  1. Persists the new choice to `SharedPreferences`.
  2. Calls `_agent.setLlm(...)` with a freshly built client.
  3. `setState` to update the chip highlight.

---

## Prerequisites (already done)

- `GEMINI_API_KEY` added to `dart_defines.env` (alongside existing `CLAUDE_API_KEY`).
- Key live-tested against `gemini-3.5-flash-lite:generateContent` — confirmed working.

---

## Testing

Mirror `test/agent_test.dart`'s existing `ClaudeClient` pattern for `GeminiClient`, using `MockClient` from `package:http/testing.dart`:
- Sends `systemInstruction` and mapped `contents`/role, parses reply text from `candidates[0].content.parts[0].text`.
- Throws on non-200.
- Role mapping: an `assistant` `ChatMessage` is sent as Gemini role `"model"`.

New: a small test for the provider factory (`buildLlmClient` returns a `ClaudeClient` for `.claude`, `GeminiClient` for `.gemini`) and for `Agent67.setLlm` preserving `_history` across a swap.

Manual, on-device: switch providers mid-conversation via the settings sheet, confirm the reply still arrives and history-dependent follow-ups still resolve correctly; restart the app, confirm the last-selected provider is still active.

---

## Out of scope

- `lib/agent/` folder split, `lib/prompts.dart` extraction — deferred, not part of this design.
- Any third provider.
- Streaming responses (both clients remain single-shot request/response, matching current `ClaudeClient` behavior).

---

## Success signal

Settings sheet shows a Claude/Gemini toggle; switching it mid-conversation gets a reply from the other provider without losing conversation context; the choice survives an app restart; `flutter test` passes including new `GeminiClient`/provider tests.
