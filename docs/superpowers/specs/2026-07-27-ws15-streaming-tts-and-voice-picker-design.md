# WS15: Streaming speech + voice picker — design

## Goal

Two improvements to how 67 speaks, both aimed at engagement for the two kids:

1. **Lower perceived latency** — 67 should start talking as soon as the first
   sentence of a plain-text reply is ready, instead of waiting for the whole
   reply to finish generating. Latency is the single biggest lever on whether a
   kid stays engaged in the conversation.
2. **Fix and improve the voice picker** — the existing settings picker doesn't
   actually change the voice, and the list doesn't distinguish good on-device
   voices from laggy cloud ones.

Both touch the speak path, so they ship together as one workstream. On-device
neural TTS (Piper / `sherpa_onnx`) is explicitly a **separate, later** spec
(#2) and is out of scope here.

## Constraints / decisions locked in during brainstorming

- **No added latency, ever.** This reframes several choices: streaming is worth
  the complexity precisely because it *reduces* time-to-first-word, and cloud
  ("network") TTS voices are treated as second-class because they *add* latency.
- **Streaming is cost-neutral.** `stream: true` on Claude / `streamGenerateContent`
  on Gemini bill identically to a single non-streaming call — same tokens, same
  one HTTP connection. The only real cost of streaming is code complexity.
- **Streaming applies to plain-text replies only.** Tool-call turns keep today's
  behavior: one LLM call decides the tool, the app runs it and speaks an
  app-templated confirmation *after*. That confirmation is short and is built
  after the tool result exists, so there is nothing to stream.
- **Voice picker: local-first, network labelled — not hidden.** The picker lists
  on-device voices at the top and cloud voices below, tagged `(online)`, so a
  laggy voice can't be picked by accident but remains available.
- **Voice selection persists** across app restarts, like the Claude/Gemini
  provider toggle already does.
- **Keep the repo's seam pattern.** Every externally-facing behavior that can be
  a pure function or a fakeable interface should be, so it's unit-testable
  without real ONNX / TTS / HTTP — matching `LlmClient` / `SpotifyRemote`.

## Architecture

Two independent parts layer onto the existing loop (`STT → Agent67 → TTS`).

### Part A — Voice picker (`lib/main.dart`, plus a small pure helper)

1. **Locale bug fix (already applied).** `_selectedVoice` now holds the full
   `{name, locale}` map instead of just the name, and `_applyVoiceSettings`
   passes that voice's *real* locale to `setVoice`. Previously it hardcoded
   `locale: 'en-US'`, so selecting any non-US English voice silently no-oped.

2. **Quality-aware classification + ordering.** A pure function classifies each
   raw voice map:
   - **network vs local**: prefer a network flag if flutter_tts exposes one in
     the raw map (verify the actual keys on-device via the existing
     `[TTS] getVoices raw:` debug line); otherwise fall back to the Google voice
     name heuristic (`…-network` vs `…-local`).
   - Result is sorted **local first, then network**, each group sorted by name.
   - Extracted as e.g. `classifyVoices(List rawVoices) -> List<VoiceOption>`
     where `VoiceOption` carries `name`, `locale`, and `isNetwork` — pure and
     unit-testable, no platform channel.
   - The picker list tags network entries `(online)` and de-emphasizes them.

3. **Persistence.** New prefs keys `tts_voice` (the selected `{name, locale}` as
   JSON), `tts_rate`, `tts_pitch`. A `_loadVoiceSettings()` called from
   `initState` restores them; changes in the picker / sliders save them. Mirrors
   the existing `_llmProviderPrefKey` flow. If a persisted voice is not in the
   currently-available list, ignore it and fall back to the engine default.

### Part B — Streaming speech (`lib/agent.dart`, new pure helper, `lib/main.dart`)

**1. New streaming seam on `LlmClient`.**
```dart
sealed class AgentEvent {}
class TextDelta  extends AgentEvent { final String text; }
class ToolCallEvent extends AgentEvent { final String name; final Map<String, dynamic> args; }

Stream<AgentEvent> askStream(/* history + tools, same inputs as ask() */);
```
- `ClaudeClient.askStream`: POST with `stream: true`; parse the SSE byte stream —
  `content_block_delta` (text) → `TextDelta`; a `tool_use` content block
  (`content_block_start` + `input_json_delta` accumulation) → one `ToolCallEvent`
  at block stop.
- `GeminiClient.askStream`: `streamGenerateContent?alt=sse`; parse candidate
  parts → `TextDelta` for text, `functionCall` → `ToolCallEvent`.
- The existing non-streaming `ask()` stays (used by the tool path and simplest in
  tests); it may optionally be reimplemented by draining `askStream`, but that is
  not required.

**2. `Agent67.requestReplyStream(String userText) -> Stream<AgentEvent>.**
Forwards the LLM event stream with the same "does **not** touch history"
contract as `requestReply`. `completeTurn(userText, spokenText)` is unchanged —
the caller still records the actually-spoken text once known.

**3. `SentenceChunker` (pure, testable).** Accumulates incoming text deltas and
emits complete sentences on `.`/`!`/`?` boundaries (followed by whitespace or
end); `flush()` returns any remainder at stream end. Each emitted sentence is
run through the existing `prepareForSpeech` before being spoken. Lives in its
own file (e.g. `lib/sentence_chunker.dart`) so it's tested without TTS.

**4. `_sendToClaude` streaming path (`lib/main.dart`).**
- state → `processing`; open `requestReplyStream`.
- Feed each `TextDelta` into the `SentenceChunker`. For every complete sentence
  it emits: enqueue to flutter_tts using `QUEUE_ADD` (`setQueueMode`), flip state
  → `speaking` on the **first** sentence, and append to the accumulated spoken
  text.
- If a `ToolCallEvent` arrives (tool turn): do **not** speak deltas; run the tool
  and speak the app-templated confirmation exactly as today.
- On stream end (text turn): flush the chunker's remainder to TTS; call
  `completeTurn(userText, fullSpokenText)`.
- **Idle handling:** today `setCompletionHandler → _goIdle` fires per utterance,
  which is wrong once sentences are queued. Change to go idle only when the TTS
  queue has drained **and** the stream has ended (track outstanding-utterance
  count, or a "stream done + last utterance complete" latch).
- **Barge-in** (`_onMicTap` while speaking) still calls `_tts.stop()` and now
  also cancels the in-flight stream subscription.
- **Latency instrumentation:** the `tts_start` stopwatch stops at the **first**
  spoken sentence rather than a single whole-reply `speak()`.

**Error handling.** If the stream throws mid-turn, fall through to the existing
`_setError('Connection error — check internet.')`. If some sentences already
spoke before the error, that is acceptable (rare, and better than silence).

**Tool-vs-text detection.** The app doesn't know upfront which it is. Rule:
the first `TextDelta` puts the turn in text/speaking mode; a `ToolCallEvent`
puts it in tool mode. This app's prompts don't interleave spoken preamble with a
tool call, so v1 does not handle "speak, then also call a tool" — a `ToolCallEvent`
is treated as a pure tool turn.

## Testing

Pure units (no platform I/O, repo seam convention):
- `classifyVoices`: local-before-network ordering, `(online)` labelling, both the
  flag path and the name-heuristic fallback.
- `SentenceChunker`: boundary splitting, multi-sentence deltas, mid-word delta
  boundaries, `flush()` remainder, and that "6-7" is not split.
- Voice-settings persistence: `{name, locale}` JSON encode/decode round-trip.

Stream units (fakeable):
- `ClaudeClient.askStream` / `GeminiClient.askStream`: feed canned SSE bytes,
  assert the emitted `AgentEvent` sequence for both a text reply and a tool call.
- `Agent67.requestReplyStream` against a fake `LlmClient` yielding scripted events.

## Explicitly out of scope (deferred)

- On-device neural TTS via Piper / `sherpa_onnx` (#2) — its own spec next.
- Streaming for tool-call turns (spoken preamble + tool call in the same turn).
- Any change to STT or the wake-word pipeline.
