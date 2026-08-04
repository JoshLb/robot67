# WS16 — Learning Modes & Bilingual 6-7: Design Spec

**Date:** 2026-07-27
**Status:** Draft — awaiting review
**Depends on:** WS10 (single adaptive agent + memory), WS14 (tool-calling,
Spotify), and **WS15 (streaming TTS + voice picker) — currently in flight.**

> **WS15 overlap — read this first.** WS15 changes the same two seams this
> workstream builds on: it adds `askStream`/`AgentEvent` to `LlmClient`, and it
> reworks voice selection and persistence. WS16 assumes WS15 lands first, and
> three of its decisions below are shaped by that. Building WS16 against
> pre-WS15 `main.dart` would mean redoing the speak path twice.

---

## Goal

Give 6-7 two structured activities — **maths practice** grounded in the
Victorian Curriculum, and **made-up adventure stories** driven by the kid — and
make it able to run either one (and ordinary conversation) in **French or
English**.

The personality does not change. There is no second agent, no second persona,
and still exactly one model call per turn. What changes is what goes *into*
that call.

---

## The three questions this answers

1. **How does a kid trigger an activity?** They don't. They just talk, and the
   model calls a tool — the same way "put some music on" already reaches
   `play_music` without anyone learning a magic phrase.
2. **Do we need more agents?** No. WS10 rejected sub-agents (a second
   sequential model call per turn, and persona drift). Activities are
   *session state* that layers onto the spine.
3. **How does the personality stay the same?** `_spine` is never edited, never
   overridden, and always comes first in the assembled prompt.

---

## Architecture

### Prompt assembly (per turn)

```
systemPrompt = _spine
             + languageLayer(_lang)
             + activityLayer()      // maths or story, or nothing
```

`Agent67.systemPrompt` becomes mutable (it is `final` today), set before each
turn — mirroring the existing `setLlm()` precedent. This must cover
**both** `requestReply` and WS15's `requestReplyStream`, since after WS15 the
streaming path is the one plain-text turns actually take. `_spine` itself is
untouched by this workstream.

### Session state (`_Home67State`)

```dart
MathsSession? _maths;   // non-null iff maths practice is active
StoryState?   _story;   // non-null iff a story is running
Lang          _lang = Lang.en;
```

At most one activity is live at a time. Starting one ends the other.

### Tools — transitions only

| Tool | Args | Fires on kid-speech like |
|---|---|---|
| `start_maths_practice` | `skill`: `times_tables` \| `skip_count` | "quiz me", "test my tables", "I've got maths homework" |
| `start_story` | `premise` (optional string) | "tell me a story", "one where I'm a pirate", "I'm bored" |
| `set_language` | `lang`: `en` \| `fr` | "can we do it in French", "parle français" |
| `end_activity` | — | "I'm done", "boring", "something else" |

**The tool list is static — all seven (these four plus the two Spotify tools),
on every call, in every mode.** This is deliberate. If tools were swapped per
mode, the model would *lose* the ability to call `start_story` or `end_activity`
while inside maths practice. A static list means the kid can always talk their
way out. Calls that make no sense in the current state are guarded in
`_runTool` and answered conversationally, the same way `a7883a0` guards
malformed Spotify args.

**Note the tool set does not include `answer_question`.** Answering is not a
tool call — see below.

### Activity entry lines are templated, not generated

WS15 establishes that a tool-call turn does not stream and speaks an
**app-templated** confirmation built after the tool runs — the
`spotifyConfirmation()` pattern. Activity transitions are tool calls, so the
same rule applies: the line that *enters* an activity is a template, not model
prose.

This is a real constraint and it is the right trade. The entry line is where
the first maths question has to be exact and where a wrong-language reply would
be most jarring, so determinism is worth more than variety there. Each
transition gets a small pure function (`activityConfirmation(...)`, mirroring
`spotifyConfirmation`), with a handful of phrasings per language so it does not
become word-for-word identical every time. Every turn *after* entry is fully
model-generated and carries the personality as normal.

### Answers never go through the model

When `_maths != null`, the transcript is marked in **pure Dart before the model
is called**, and the verdict is injected into the prompt as established fact:

> The child was asked 7 × 8 and said "fifty four". That is WRONG. The answer is
> 56. Do not say the answer. Give one short hint.

The model chooses words. It does not decide correctness, and it cannot
accidentally accept a wrong answer — the single worst failure mode this feature
has. Latency is unchanged: still one model call per turn.

---

## Maths mode

### `lib/maths.dart` — pure, LLM-ignorant, no Flutter binding

```dart
class MathsSession {
  MathsSession({required CurriculumLevel level, Random? rng});

  Question get current;
  Mark mark(String spokenAnswer, Lang lang);
  bool get isComplete;
  SessionSummary get summary;
}
```

`Mark` is a sealed result: `Correct`, `Wrong(expected)`, or `Unparsed` (the mic
produced nothing numeric). `Question` carries the operands and the expected
answer; the *wording* is the prompt layer's job, not the engine's.

The engine takes its curriculum as a plain Dart object passed to the
constructor. **It never touches `rootBundle`** — `main.dart` loads the asset
once at init. If the engine loaded its own asset, every unit test would need a
Flutter test binding, giving back exactly what this architecture was chosen for.

### Curriculum store — `assets/curriculum/vcaa_maths.json`

Bundled in the APK and committed to git. **No runtime fetch, ever**: the robot
must work with no wifi, a fetch would delay the first question, and a kids' toy
should not break because VCAA reshuffled a web page.

What is stored is the *spec*, not a question bank — the fact sets are generated
by a Dart loop, not enumerated:

```json
{
  "source":    "Victorian Curriculum F–10 Mathematics, VCAA",
  "url":       "…",
  "retrieved": "2026-07-27",
  "levels": [
    { "level": 1, "code": "…", "skill": "skip_count",
      "label":  "Skip counting by twos, fives and tens",
      "params": { "steps": [2, 5, 10], "upTo": 100 } },

    { "level": 4, "code": "…", "skill": "times_tables",
      "label":  "Multiplication facts up to 10 × 10 and related division facts",
      "params": { "maxFactor": 10, "includeDivision": true } }
  ]
}
```

`code`, `url` and the exact `label` wording are filled in **at retrieval time
against the real VCAA document** — they are not to be written from memory.

**Victorian, not English, boundaries.** Victorian Level 4 is multiplication
facts **up to 10 × 10**, not the 12 × 12 that England's Multiplication Tables
Check drills. Getting this wrong means practice that doesn't match school.

### Spoken-answer parsing

STT returns `"54"`, `"fifty four"`, `"fifty-four"`, and sometimes a genuine
mishearing. A pure `parseSpokenNumber(String, Lang)` handles digit form and
word form in both languages.

**French number words are the fiddliest part of this entire workstream** and
should not be underestimated in the plan. Answers reach 100, which means
`soixante-dix`, `quatre-vingts`, `quatre-vingt-dix`, and hyphenation variants
all have to parse. This deserves its own test table.

### Session rules

Chosen defaults, all named constants — **overrule any of these in review:**

- **10 questions** per session, then it ends itself and 6-7 gives a warm summary.
- **Wrong answer:** one hint, one retry. Still wrong → give the answer kindly,
  move on. Never grind on one fact.
- **Unparsed answer:** re-ask once ("sorry, say that again?"). Does **not**
  count as wrong. Your son must never be marked down for the microphone.
- **Missed facts** are re-queued later in the same session, not immediately.
- Progress is **in-memory and session-only**, consistent with WS10. It dies
  with the app.

---

## Story mode

Much lighter — no engine, because there is nothing to get objectively wrong.

`StoryState` holds the premise, a beat count, and the named characters the kid
has introduced. The prompt layer instructs: tell one short beat, then hand
control back with a real choice ("what do you do?"). The kid drives; 6-7 never
runs three beats unprompted. Continuity comes from the existing conversation
history, not from special state.

Soft-lands after ~12 beats toward an ending rather than stopping dead, and ends
early on `end_activity`.

**One real code change this forces:** both `ClaudeClient` and `GeminiClient`
hardcode `max_tokens`/`maxOutputTokens` to **120**. That is right for
conversation and tight for a story beat. Both gain an optional `maxTokens`
parameter, defaulting to 120, raised for story turns only.

**This must be applied to `askStream` as well as `ask`** — WS15 adds the
streaming path, and story turns are exactly the long plain-text replies that
stream. Applying it to `ask` alone would silently leave stories truncated at
120 tokens in the path they actually take.

---

## Bilingual mode

Language is session state, exactly like an activity — which is why it is nearly
free once the mechanism exists.

**What has to change, none of it in the LLM:**

- `_initTts` hardcodes `setLanguage('en-US')` and filters the voice list to
  `locale.startsWith('en')` — **French voices are currently invisible to the app
  by construction.** The filter becomes en + fr.
- **Voice selection becomes per-language, extending WS15 rather than fighting
  it.** WS15 persists a single `tts_voice` key; WS16 splits that into
  `tts_voice_en` / `tts_voice_fr`, and `_applyVoiceSettings` picks by `_lang`.
  WS15's `classifyVoices` helper is reused unchanged. If WS15 has already
  shipped the single-key form, this is a small migration, not a rewrite —
  worth telling whoever implements WS15 so they leave room for it.
- WS15's local-first voice ordering matters *more* in French: a device may have
  no local fr-FR voice at all, so the network voice may be the only option.
  The `(online)` label stays; it should not be filtered out for French.
- `_stt.listen()` must be passed `localeId` (`en-AU` / `fr-FR`). It is not
  passed today.
- The `setVoice` hardcoded-`en-US` bug is **already fixed** in WS15's working
  tree (`_selectedVoice` now carries the voice's real locale). WS16 assumes
  that fix and does not redo it.
- `prepareForSpeech()` rewrites `"6-7"` → `"6 7"`; in French it must produce
  `"six sept"` or the robot's own name is mangled. The function gains a `Lang`
  parameter.
- **Device prerequisite:** the Pixel needs fr-FR voice data installed. This is a
  settings-app download, not a code change, and must be verified on-device
  before the French path can be tested at all.

### The asymmetry, and the escape hatch

`speech_to_text` recognises **one locale at a time**. There is no auto-detect.
So:

- **Into French works well.** The kid asks in English, English STT hears it
  cleanly, the model calls `set_language`.
- **Out of French is fragile.** "Speak English" spoken to a French recogniser
  will garble.

**Language and activity are orthogonal.** Ending a maths session does *not*
snap back to English — if the kid switched to French to chat, they stay in
French. Only the tap resets both. (An earlier draft had activity-end reset the
language; that contradicted treating them as independent state, and would have
yanked a French conversation back to English for no reason the kid could see.)

So there are exactly two ways out of French, in order of reliability:
**tapping the face**, which always works because it never goes near the
recogniser; and the model calling `set_language` when it sees garbled input,
which is best-effort. The tap is the one to rely on and the one to teach the
kids.

---

## Safety, in priority order

1. **The spine outranks everything.** If something sad or scary comes up
   mid-activity, the "tell a grown-up you trust" rule fires and the activity
   ends immediately.
2. **Tap the face → idle, no activity, English.** Always available.
3. **Activities self-terminate.** Nothing runs forever.

No activity may ever trap a kid inside it. This is why the tool list is static.

---

## Testing

Unit (no network, no Flutter binding):

- `parseSpokenNumber` — digits, English words, French words including
  `soixante-dix` / `quatre-vingt-dix` forms, and junk input → `Unparsed`.
- `MathsSession` — marking is exact; a wrong answer never marks correct;
  session ends after N; missed facts re-queue; seeded `Random` makes question
  order deterministic in tests.
- Curriculum parsing — Level 4 generates facts up to 10 × 10 and **not** beyond.
- Prompt assembly — the spine is present and first in every mode and language.
- `_runTool` guards — `end_activity` with nothing active, `start_maths_practice`
  with a bogus `skill`, all answered conversationally rather than crashing.
- `activityConfirmation` — a line in the right language for every transition,
  and the first maths question embedded correctly.

On-device manual:

- "Quiz me on my times tables" → practice starts without any structured phrase.
- Deliberately answer one wrong → hint, not the answer; then a kind reveal.
- Mumble a number → re-asked, not marked wrong.
- Mid-maths: "this is boring, tell me a story" → clean switch, no trap.
- "Can we do it in French?" → French question, French answer accepted.
- Tap the face mid-French → back to English idle.

---

## Deferred — explicitly not in WS16

- **Parent-set daily goals** and **earn-it gating** (stories/music unlock after
  practice). Wanted, agreed, later. Both need persisted cross-session progress,
  a parent settings screen, and day-boundary logic — and gating needs refusal
  behaviour that cuts against the warm-helper spine, so it deserves its own
  design pass.
- **Persisted per-kid progress.** Same build as the above.
- **Reading aloud / pronunciation coaching.** Dropped deliberately: Android STT
  auto-corrects toward real words and exposes no phonemes, so a mispronounced
  word comes back spelled correctly and the error is invisible. It needs a
  different audio path entirely, not a tweak to this one.
- **School-specific bilingual scope-and-sequence.** Caulfield PS and Camberwell
  PS do not publish theirs in retrievable structured form. The store is VCAA
  Mathematics, taught in either language.
- Extracting an `Activity` interface. Two implementations is not enough evidence
  for the right abstraction; revisit if a third arrives.

---

## Success signal

Your son says "quiz me" in his own words and gets ten Level-4 questions marked
correctly, in French if he asks, with a hint instead of an answer when he's
stuck — and can always get out by saying he's bored or tapping the face.
