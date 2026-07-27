# WS15: Feedback loop — learning what the kids ask — design

**Date:** 2026-07-27
**Status:** Approved
**Depends on:** WS10 (Agent67/LlmClient seam), WS11 (latency instrumentation)

## Goal

Let Josh learn what E and Moo actually ask 6-7, and how the conversations go,
without creating a durable readable record of two children's private
conversations.

## Umbrella: the four pieces, and which ones get built

The original ask ("learn what they ask, how they react") decomposes into four
separable subsystems. Only **A and B** are in scope for WS15.

| | Piece | What it is | Depends on | Status |
|---|---|---|---|---|
| **A** | Turn journal | Capped on-device log of per-turn behavioural metadata | — | **WS15** |
| **B** | Insight digest | LLM rolls a batch of turns into short pattern lines | A | **WS15** |
| **C** | Kid memory | Bounded per-kid fact list injected into the system prompt | A, B | Future workstream |
| **D** | Voice ID | Speaker embedding to tell E from Moo without a tap | — | **Recommended: do not build** |

### Ordering rationale

**A+B first** because it is the half that works with no new ML, and because it
is the half that tells you what C should remember. Building C first means
guessing at what is worth persisting; after a few weeks of digests, that is a
question with an evidence-based answer.

**C after**, built on top of A+B's log rather than replacing it. C wants a small
bounded document that is revised in place — the "self-revising digest" shape
rejected for B below. That shape is right for a prompt input and wrong for a
learning record, so C gets its own file derived from B's log.

**D is recommended against, not merely deferred.** It was chosen to stop the
digest blending a 7-year-old and a 10-year-old. But the reader is their father,
who can identify which kid asked about shark anatomy without the app labelling
it. The blur is a blur to a stranger, not to Josh. Against that modest payoff:
speaker embeddings are biometric identifiers derived from the kids' bodies, an
enrollment flow is required, off-the-shelf models are weakest on children's
voices, and those voices drift over months. If attribution turns out to be a
real problem after reading real digests, the cheap fix is 6-7 asking "who's
this?" at wake time — one turn, no new models, no biometrics.

**Decision: run A+B for several weeks, read the digests, and only then revisit
whether attribution is a problem worth solving at all.**

## Constraints / decisions locked in during brainstorming

- **Signals captured: behavioural metadata + LLM-derived patterns.** Explicitly
  chosen over storing transcripts, capturing audio, or having 6-7 solicit
  feedback from the kids.
- **Transcripts never persist.** They live in RAM for the length of a rollup
  window and are discarded — on success *and* on failure. This is the core
  privacy property of the design; everything else falls out of it.
- **This forces the extraction on-device and online.** The transcript exists
  nowhere else, so the LLM pass cannot be deferred to a desktop. If the phone is
  offline when a rollup fires, that window's *content* is lost; the metadata
  still lands. This is inherent to the choice, not a defect — and it is why
  there is deliberately **no retry queue** of unsummarised transcripts. A queue
  would quietly recreate the durable transcript store this design exists to
  avoid.
- **Incremental rollup every 10 turns**, not at session end. Survives app kills,
  needs no Android lifecycle handling, and keeps RAM bounded. Cost: the digest
  cannot see a whole-session arc.
- **Append-only, never revised.** Nothing already written is rewritten. A bad
  write costs one line; earlier lines are untouched. Trends over weeks stay
  visible because nothing is thrown away.
- **Entries are unattributed.** No kid label, pending the D decision above.
- **Readout is `adb pull`.** No in-app UI, no share sheet, no backend.
- **The rollup model is pinned to Haiku**, independent of the Claude/Gemini
  toggle in the voice settings sheet. Two reasons: predictable cost, and — more
  importantly — a flipped toggle must not silently change what the digest looks
  like, or week-over-week comparisons stop meaning anything.

### Approaches considered and rejected

**Self-revising bounded digest** (one ~40-line document, merged and evicted on
each rollup). Rejected for B. It is read-modify-write on a single file every
rollup, so a kill mid-write or two overlapping rollups can destroy the entire
accumulated digest with no append-only record to recover from. It is also lossy
in the one dimension that matters here — it shows a snapshot, never a timeline.
Cost was not the deciding factor (~$9/yr vs ~$3.65/yr at realistic volume). This
shape is revisited for C.

**Metadata only, no LLM pass.** Zero cost, zero network, but delivers no content
at all — it can say a turn flopped, never what it was about. That is a narrower
goal than the one asked for.

## Cost and latency

Measured against Claude Haiku 4.5 pricing ($1.00/MTok input, $5.00/MTok output).

| | Per rollup | Realistic (~50 turns/day) | Heavy (200 turns/day) |
|---|---|---|---|
| Input | ~1,200 tok | | |
| Output | ~150 tok | | |
| **Cost** | **~$0.002** | **~$3.65/yr** | **~$15/yr** |

That is roughly 9% more API calls and 5% more input tokens than the
conversation already spends resending its 40-message history each turn.

**Added conversational latency: zero.** The rollup is fire-and-forget, kicked
off on return to idle, never awaited on the path to the kid. Token estimates for
children's speech are estimates; the order of magnitude survives being wrong by
3×.

## Architecture

### `lib/journal.dart` (new)

Follows the repo's established seam pattern: the external dependency (file I/O)
is behind an abstract interface so the controller is unit-testable with a fake,
exactly as `LlmClient` and `SpotifyRemote` are.

```dart
/// Where journal lines go. Abstracted purely so [Journal] is testable
/// without touching the filesystem — same seam pattern as SpotifyRemote.
abstract class JournalSink {
  Future<void> appendTurn(String jsonLine);
  Future<void> appendInsight(String jsonLine);
}

/// Real implementation: two JSONL files in the app's external files dir.
class FileJournalSink implements JournalSink { ... }

class Journal {
  Journal({required this.sink, required this.llm, this.turnsPerRollup = 10});

  final JournalSink sink;
  final LlmClient llm;          // pinned Haiku instance, NOT Agent67's swappable one
  final int turnsPerRollup;

  /// Appends one turn's metadata immediately, and buffers [transcript] and
  /// [reply] in RAM for the next rollup. Neither string is ever written to
  /// [sink]. Never throws — a journalling failure must never interrupt a
  /// conversation.
  Future<void> recordTurn({
    required int index,
    required String transcript,
    required String reply,
    required String trigger,   // 'tap' | 'wake'
    required int sttMs,
    required int agentMs,
    required int ttsMs,
    String? tool,              // 'play_music' | 'control_playback' | null
    required String outcome,   // 'ok' | 'error'
  });

  /// Appends a standalone barge-in marker correlated to a turn index.
  Future<void> recordBargeIn(int turnIndex);
}
```

### Data model

Two files, both JSONL, both append-only.

**`turns.jsonl`** — one row per turn. Metadata only; no transcript, no reply
text. Two row shapes, correlated by turn index `i`:

```jsonc
// a completed turn
{"t":"2026-07-27T14:03:12Z","i":42,"trigger":"tap","stt_ms":1800,"agent_ms":900,
 "tts_ms":300,"tool":"play_music","outcome":"ok","chars_in":34,"chars_out":128,
 "repeat":false}

// a barge-in: the kid tapped the face to cut 6-7 off mid-sentence
{"t":"2026-07-27T14:03:20Z","i":42,"event":"barge_in"}
```

`chars_in`/`chars_out` are length proxies, not content. `repeat` is set by
comparing the transcript to the previous turn's *in RAM* — a strong "6-7
misheard or flopped" signal that persists as a boolean, not as text.

Barge-in is a separate row because it happens *after* the turn record is
written (the kid interrupts during TTS playback). Emitting a second correlated
row avoids restructuring `main.dart`'s state machine to defer the turn write.

~150 bytes/turn. A heavy year is ~11 MB.

**`insights.jsonl`** — one row per rollup:

```jsonc
{"t":"2026-07-27T14:31:00Z","from":40,"to":49,
 "lines":["four science questions, two about sharks",
          "one five-turn follow-up chain about deep sea pressure",
          "asked it to repeat itself twice"]}
```

~200 bytes/rollup. **No retention cap** — 12 MB/year on a 128 GB phone does not
justify the code. Revisit if it ever does.

### Rollup flow

1. `_sendToClaude` calls `Journal.recordTurn(...)`. Metadata is appended to
   `turns.jsonl`; transcript and reply go into an in-RAM buffer.
2. When the buffer reaches `turnsPerRollup`, a rollup fires — unawaited,
   serialized through a chained `Future` so two rollups can never run
   concurrently (the same technique `wake_word.dart` uses to keep overlapping
   async ONNX calls off one session).
3. The rollup builds a one-shot prompt from the buffered turns, calls the pinned
   Haiku client via `LlmClient.ask()` with no tools, and expects a `TextReply`.
4. Each returned line passes through `sanitizeInsightLine` before being written.
5. **The buffer is cleared unconditionally** — on success, on failure, on
   timeout. This is the privacy guarantee, and it is why it is not conditional
   on the call succeeding.

### The rollup prompt

The prompt is feature B — everything else is plumbing around it. It is a
constant in `journal.dart`, versioned in git so a change to it is visible in
the history when the digest's character shifts:

```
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
```

The turns themselves are passed as a single user message. Because the prompt is
constant and the batch varies, there is nothing worth prompt-caching here — one
1,200-token call every ten turns is below the point where caching pays for
itself.

### The redaction boundary, and its honest limits

The rollup's system prompt instructs the model to emit only aggregate pattern
lines: never quote the child, never name anyone, never reproduce a question
verbatim. **The model is therefore the redaction boundary, which is a soft
guarantee.** A model told not to quote may still quote.

`sanitizeInsightLine` is a pure function providing a cheap backstop: it strips
quote characters and rejects any line over 120 characters, on the reasoning that
a genuine pattern line is short and a smuggled verbatim quote is long. Being
explicit about what this is: **a guard against model sloppiness, not against an
adversarial model.** Given that the alternative — storing transcripts — was
rejected precisely to avoid a readable record, a soft boundary that usually
holds is meaningfully better than a hard record that always exists.

### Storage location

`getExternalStorageDirectory()` →
`/sdcard/Android/data/com.joshlb.robot67/files/`, which `adb pull` reads
directly with no `run-as` and no root. The app's *internal* files dir would need
`adb shell run-as`, which is enough friction that the readout wouldn't happen.

Trade-off, stated plainly: external app-specific storage is reachable by anyone
with USB access to an unlocked phone. Under Android 10+ scoped storage other
apps cannot read it. Given the contents are aggregate pattern lines rather than
transcripts, that exposure is acceptable — but it is a real widening versus
internal storage, and it is a consequence of choosing `adb pull` as the readout.

### New dependency

`path_provider: ^2.1.0` — required to resolve the Android external files dir.
No platform-channel code, no manifest permissions on Android 10+.

### `lib/main.dart` (modified)

- Build a pinned `ClaudeClient(apiKey: claudeKey, model: 'claude-haiku-4-5-20251001')`
  and a `Journal` alongside the existing `Agent67`/`SpotifyController` pair.
- Call `Journal.recordTurn(...)` at the end of `_sendToClaude`, passing the
  latency figures WS11 already collects (`_sttMs`, `_agentMs`, `_ttsStopwatch`).
- Call `Journal.recordBargeIn(...)` from `_onMicTap`'s `AppState.speaking` branch.
- Maintain a monotonic turn counter for `i`.

## Error handling

Journalling is strictly subordinate to the conversation. Every path is
caught and swallowed:

- `recordTurn` never throws into `_sendToClaude`. A failed file write is lost
  data, not a broken conversation.
- A failed rollup retries **once**, then drops the buffer. No queue, by design.
- The unawaited rollup future has a `catchError` — an unhandled async exception
  in Flutter is a crash, and a failed rollup is not worth crashing over.
- No `setState` from any journal path; `Journal` has no reference to the widget.

## Testing

Unit tests only, no on-device automation. Following the repo pattern of testing
controllers against fakes at the seam:

- **`FakeJournalSink`** — records appended lines in memory.
  - `recordTurn` appends exactly one correctly-shaped row per turn.
  - `recordBargeIn` appends a correlated row carrying the same `i`.
  - A sink that throws does not propagate out of `recordTurn`.
- **`FakeLlmClient`** (already exists for `agent_test.dart`) —
  - No rollup fires before the 10th turn; exactly one fires on the 10th.
  - The transcript buffer is empty after a successful rollup.
  - **The transcript buffer is empty after a *failed* rollup** — the privacy
    guarantee, tested explicitly.
  - **No transcript text ever reaches the sink** — asserted directly against
    every line the fake sink received.
  - Two rollups triggered in quick succession do not overlap.
- **`sanitizeInsightLine`** — pure function, tested directly: strips quotes,
  rejects over-long lines, passes ordinary pattern lines through unchanged.

## Out of scope (WS15)

- C (kid memory) and D (voice ID) — see the umbrella table.
- Any in-app UI for reading the digest.
- Any audio capture or retention.
- Any upload of journal data off the device.
- Attributing entries to a specific kid.
- Session-arc insight (a consequence of incremental rollup).

## Success signal

After a few weeks of real use, `adb pull` produces an `insights.jsonl` that
tells Josh something about what E and Moo ask that he did not already know —
and `turns.jsonl` shows which turns flopped. Nothing in either file is a
readable record of what either child said.
