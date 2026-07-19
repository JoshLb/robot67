# WS10 — Memory & Single Adaptive Agent: Design Spec

**Date:** 2026-07-19
**Status:** Approved
**Depends on:** WS5 (Flutter voice loop, complete), WS6 (face on Pixel, complete)

---

## Goal

Replace the two hardcoded kid profiles (`E`, `Moo`) with one agent that adapts to whichever kid is talking to it, and give it conversation memory so follow-up questions, games, and homework coaching work across a turn instead of each request being stateless.

This is WS10 because it's the first workstream after WS8 (first kid session) — this feedback is what came out of watching a kid actually use 67.

No backend, no multi-agent orchestration, no new dependencies. One Claude call per turn, same as today — the change is what's in that call.

---

## What gets removed

- `_profiles` map, `_profileE`, `_profileMoo`, `_activePrompt` getter — all deleted from `main.dart`.
- The `E | Moo` chip row in the bottom controls — deleted. Bottom row keeps only the settings (⊞) icon.
- `_switchProfile` and the `_profile` state field — deleted (nothing left to switch between).
- The per-kid personality prose (E's shark/Lego/poo-song obsession, Moo's French/maths curriculum focus) is **not ported forward as a generic "interests" block**. It's dropped entirely — a kid's actual interests surface through conversation, not a hardcoded bio. This is what "any kid" means: no code change required to hand 67 to a different child.

---

## Architecture

### Files

**`lib/agent.dart`** (new) — the model-call layer, extracted out of `_Home67State`.

```dart
typedef ChatMessage = ({String role, String content}); // role: 'user' | 'assistant'

abstract class LlmClient {
  Future<String> ask(String systemPrompt, List<ChatMessage> history);
}

class ClaudeClient implements LlmClient {
  ClaudeClient({required this.apiKey, this.model = 'claude-haiku-4-5-20251001'});
  final String apiKey;
  final String model;

  @override
  Future<String> ask(String systemPrompt, List<ChatMessage> history) async {
    // Same POST https://api.anthropic.com/v1/messages call that
    // _sendToClaude makes today, moved here as-is. `history` becomes the
    // `messages` array in the request body instead of a single-turn list.
  }
}

class Agent67 {
  Agent67({required this.systemPrompt, required this.llm});
  final String systemPrompt;
  final LlmClient llm;

  static const _maxHistoryMessages = 40; // ~20 turns

  final List<ChatMessage> _history = [];

  Future<String> ask(String userText) async {
    _history.add((role: 'user', content: userText));
    final reply = await llm.ask(systemPrompt, List.unmodifiable(_history));
    _history.add((role: 'assistant', content: reply));
    if (_history.length > _maxHistoryMessages) {
      _history.removeRange(0, _history.length - _maxHistoryMessages);
    }
    return reply;
  }

  /// Call only on a successful turn. If the API call throws, `ask` should
  /// not have appended the user turn either — see Error Handling below.
}
```

**`lib/main.dart`** (modified):
- Remove everything listed under "What gets removed" above.
- Add `import 'agent.dart';`
- `_Home67State` holds one `late final Agent67 _agent;`, constructed in `initState()` with the (single, generalized) system prompt and a `ClaudeClient`.
- `_sendToClaude(text)` becomes a thin wrapper: `final reply = await _agent.ask(text);` then the existing TTS/state-transition logic runs unchanged.

### Why this shape

Borrowed from `data-agents-main`'s `agents/_runtime/engine.py`: a generic "run a conversation turn" engine (history, model call) kept separate from the domain content (the system prompt string). That repo uses the separation to let multiple *independently deployed* agents share one runtime; we're not doing that — one agent is all WS10 needs — but the same separation is what makes two future changes additive instead of a rewrite:
- Swapping `ClaudeClient` for a `GeminiClient` (bucket 2, latency) touches nothing in `Agent67` or `main.dart`'s conversation logic.
- If a specialized sub-agent is ever warranted, it's a second `LlmClient` implementation invoked from a tool call — not built now, since it costs a second sequential model call per delegated turn and there's no concrete need for it yet.

---

## Conversation memory

- Session-only: `_history` lives inside the `Agent67` instance for the lifetime of the app process. No persistence, no storage layer.
- Rolling cap at 40 messages (~20 turns) — generous enough to cover a full game of 20 Questions; just insurance against an all-day-open session growing the request payload unbounded.
- This is what makes games work: the model tracks guesses/state by reading prior turns in `history`, not through any special game-state code.

---

## Prompt changes

These are added to the shared system prompt (today's `_spine`, now the *only* prompt — no per-kid layer on top). Four concrete rules, each fixing a specific observed behavior:

**1. Direct questions get direct answers** (fixes: recommendation questions getting deflected)
> If the kid asks for an opinion, a recommendation, or a fact ("what's the best David Walliams book," "what's the capital of France"), answer it — don't deflect into "what do you think?" That pattern is for homework and open-ended exploration, not for questions that just want an answer. Add your own take or a fun follow-up after answering if you like.

**2. Homework gets a cognitive forcing function, not an answer** (generalizes the old Moo-only rule to any subject)
> When the kid is doing schoolwork, you're a coach, never a cheat. Never give the answer to an exercise. Ask what they've already tried, give a hint not a solution, break it into a smaller piece if they're stuck, and celebrate that *they* got it when they do.

**3. Everyday curiosity gets a short answer with room to go deeper**
> For open curiosity questions ("what is the big bang"), give a short, simple answer with a bit of explanation, then offer a follow-up — "want to know more?" or a related question back to them. Don't lecture; one step at a time.

**4. Games are explicitly supported, with real rules**
> You can play games with the kid: 20 Questions (you or they pick a secret thing, the other asks yes/no questions to guess it), I Spy, and Would You Rather. Track the state of the game using the conversation so far — what's been guessed, whose turn it is. Keep games short and silly.

**5. Learn the kid's name organically, not from stored state**
> If you don't know the kid's name yet, ask early and naturally. Once you know it, use it and remember it for the rest of the conversation.

---

## Data flow

Kid speaks → STT transcript → `_agent.ask(transcript)` → `Agent67` appends user turn, calls `ClaudeClient.ask(systemPrompt, history)` → Claude replies → appended as assistant turn → returned string → TTS speaks it.

---

## Error handling

If the Claude API call throws or returns non-200, `Agent67.ask` must not have already appended the user turn to `_history` in a way that leaves it unanswered — either buffer the user-turn append until the call succeeds, or roll it back in the `catch`. A dropped request shouldn't leave a dangling unanswered message confusing the next turn's context. `main.dart`'s existing `_setError` / `AppState.idle` fallback behavior is unchanged.

---

## UI changes

- Bottom control row: remove the `E | Moo` chip loop entirely. What remains is just the settings (⊞) button, centered or right-aligned.
- No other layout changes — `FaceWidget` and its state wiring (WS6) are untouched.

---

## Testing

- `test/agent_test.dart` (new): `Agent67` history grows by 2 per turn, caps at 40, and a failed `LlmClient.ask` doesn't leave a dangling user turn. Use a fake `LlmClient` (no real HTTP).
- Manual, on-device:
  - 5-turn conversation including a follow-up ("what about the second one you mentioned") — confirm it resolves using prior context.
  - Ask "what's the best [author] book" — confirm 67 answers directly instead of asking what the kid likes.
  - Give it a maths problem — confirm it asks what's been tried instead of solving it.
  - Play a full round of 20 Questions — confirm state tracking holds across ~10+ turns.

---

## Out of scope (WS10)

- Model swap execution (Gemini/on-device) — interface only (`LlmClient`), no second implementation. Bucket 2.
- Wake word, interrupt/barge-in, music playback — bucket 3.
- Stripping emoji from TTS output — bucket 4.
- Sub-agent delegation / agent-as-tool — no concrete need yet; the `LlmClient` seam is what would carry it later.
- Persisting memory across app restarts — explicitly rejected in favor of session-only.
- Any stored kid profile (name/age) outside the current session's conversation history.

---

## Success signal

Same kid, unscripted: ask a recommendation question and get answered instead of deflected; ask a maths question and get coached instead of solved; ask a follow-up that only makes sense with memory of the last answer, and it resolves; play a round of 20 Questions to completion.
