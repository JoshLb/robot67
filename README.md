# 6-7 (robot67)

A voice-assistant robot for kids, built as a Flutter app running on a Pixel 7a.
**6-7** ("six-seven") is a friendly, patient voice helper — not a person, not a
friend, and honest about it — that talks with kids, helps with curiosity and
homework (coaching, never doing it for them), plays simple games, and plays
music through Spotify on request.

This repo is a proof-of-concept: prove the voice conversation loop (and the
tool-calling needed to act on the world) works well before building physical
hardware around it.

## What 6-7 can do

### Talking

- **Hands-free wake word.** Say **"hey 67"** and the robot wakes up. Detection
  runs fully on-device through a three-stage openWakeWord ONNX pipeline
  (melspectrogram → embedding → classifier) over a live 16 kHz mic stream. No
  audio leaves the phone for wake-word detection. Tapping the face works too.
- **Full voice loop.** wake/tap → speech-to-text → LLM → text-to-speech, and
  back to idle.
- **Speaks while it thinks.** The model's reply is streamed and split into
  sentences as tokens arrive, so 6-7 starts talking before the whole answer
  exists instead of pausing for the full response.
- **Barge-in.** Tap the face mid-sentence and 6-7 stops immediately — kids
  don't have to wait out an answer they've lost interest in. Tapping while it's
  listening cancels the turn.
- **Remembers the conversation.** A rolling ~20 turns of history is kept for
  the session, so follow-ups like "tell me more" work. History is in memory
  only and resets when the app restarts.
- **Speech clean-up before it talks.** Emoji are stripped and "6-7" is rewritten
  to "6 7" so its own name is spoken as two digits rather than misread.

### How it behaves with a kid

One adaptive persona (the "spine" prompt in `lib/main.dart`), which:

- **Answers direct questions directly** — opinions, recommendations and facts
  get an answer, not a deflection.
- **Handles open curiosity in layers** — a short simple answer, then an offer to
  go deeper, rather than a lecture.
- **Coaches schoolwork, never does it.** It asks what's been tried, gives a hint
  instead of a solution, breaks the problem smaller, and credits the kid.
- **Plays real games with real rules** — 20 Questions, I Spy, Would You Rather,
  tracking game state through the conversation.
- **Disagrees kindly** when the kid has something wrong, and shows its working.
- **Keeps replies short** (1–3 sentences) because it's speaking out loud.

Its safety rules are part of the same prompt: it never pretends to be human,
never keeps secrets from grown-ups, redirects anything serious or scary to a
trusted adult, steers away from grown-up topics, and says "I'm not sure" instead
of bluffing.

### Music

- **Real tool-calling, not keyword matching.** The model decides when a request
  means "play music" versus just talking about music, and calls one of two
  tools: `play_music` (search and play a track, artist, or mood/genre playlist)
  or `control_playback` (pause, resume, skip).
- **Spotify Web API for search, Android App Remote SDK for playback** — no
  Spotify UI is shown; the robot just starts playing.
- **Explicit tracks are filtered** out of track search results (see
  [Security and privacy](#security-and-privacy) for the limits of this).
- **Failures stay conversational.** "I couldn't find that on Spotify" or
  "Spotify isn't hooked up right now" — never an error screen.
- **Survives token expiry.** An expired access token triggers one silent
  reconnect and retry.

### The face

- An animated `CustomPainter` face with five visual states: **sleep, idle,
  listening, thinking, talking** — breathing, blinking, eye glances, a thinking
  sway, and mouth movement while speaking.
- **Falls asleep** after 5 minutes idle and wakes on tap or wake word.
- **Two layouts.** Portrait shows the face plus a settings button; landscape
  (docked) hands the whole screen to the face.

### Settings

- **Switch LLM backend live** between Claude Haiku and Gemini Flash-Lite; the
  choice is persisted.
- **Voice picker** over the device's English TTS voices, on-device voices listed
  first with network voices labelled `(online)`, plus **speed** and **pitch**
  sliders and a **Preview** button. All persisted.

### Journal and insights (for the builder, not the kid)

- Every turn appends one **metadata-only** row to `turns.jsonl` — timestamp,
  trigger (`tap`/`wake`), STT/agent/TTS latency, which tool ran, outcome,
  character counts, and whether the kid repeated themselves. Barge-ins are
  logged as their own correlated row.
- Every 10 turns, the buffered transcripts are summarised by a pinned Claude
  Haiku call into 3–6 **aggregate pattern lines** appended to `insights.jsonl`
  — what kinds of things get asked, how deep the follow-ups go, where 6-7
  clearly missed.
- **Transcripts are never written to disk.** They live in RAM for one rollup
  window and are dropped on every path — success, failure, timeout, or app kill.
  Insight lines are quote-stripped and length-capped as a backstop against a
  model that ignores the "never quote the child" rule.
- Per-turn `[Latency] stt=… agent=… tts_start=… total=…` lines are printed to
  logcat for tuning.

## How it's built

- **Flutter** (Dart 3), targeting Android (Pixel 7a) first.
- **`speech_to_text`** for STT, **`flutter_tts`** for TTS.
- **Claude (Anthropic Messages API) and Gemini (Google Generative Language
  API)** as interchangeable backends, both with real streaming and real
  tool-calling.
- **Spotify Android App Remote SDK** (`spotify_sdk`) for playback, Spotify Web
  API for search.
- **`flutter_onnxruntime`** running the bundled openWakeWord models under
  `assets/wake_word/`.
- Every external integration sits behind a small abstract interface —
  `LlmClient`, `SpotifyRemote`, `JournalSink` — so the surrounding logic is
  unit-tested against a fake instead of the real network or SDK. 143 tests, no
  mocking framework.
- `tools/wake_word_training/` holds the Colab pipeline used to train the
  `hey_67` classifier from recorded clips.

See `CLAUDE.md` for the fuller architecture breakdown. Design docs and
implementation plans for each feature live under `docs/superpowers/specs/` and
`docs/superpowers/plans/`, if you want the reasoning behind a decision rather
than just the code.

## Running it

```powershell
flutter run --dart-define-from-file=dart_defines.env
flutter test       # run the test suite
flutter analyze    # static analysis
```

`dart_defines.env` is gitignored and must define `CLAUDE_API_KEY`,
`GEMINI_API_KEY`, `SPOTIFY_CLIENT_ID`, and `SPOTIFY_REDIRECT_URL`.

## Security and privacy

Honest about where this stands, because it's a proof-of-concept a child talks
to:

- **API keys are compiled into the app.** `--dart-define` values end up inside
  the built binary and can be recovered from an installed APK. The Anthropic
  and Gemini keys are therefore only as safe as the phone. Do not publish a
  build of this app; a real release needs a backend proxy holding the keys, not
  the client.
- **Release builds are signed with the debug keystore** (see the TODO in
  `android/app/build.gradle.kts`). Fine for a device on a desk, not for
  distribution.
- **The mic is always on while idle** so the wake word can fire. Audio is
  processed locally frame-by-frame and never recorded or uploaded; only the
  transcript of a deliberate turn is sent to the LLM.
- **Explicit-content filtering is partial.** The `explicit` flag only exists on
  Spotify *track* results — playlist and artist searches carry no flag, so the
  filter is a no-op for those. The Spotify account's own "block explicit
  content" setting is the real backstop and should be turned on.
- **Journal files live in external app storage** (`/sdcard/Android/data/…`) so
  `adb pull` can read them without root. Other apps can't read them under
  Android 10+ scoped storage, but anyone with USB access to an unlocked phone
  can. They hold metadata and aggregate lines only — never transcripts.
- **The system prompt is the only content guardrail.** There's no separate
  moderation layer between the model and the speaker.

## Status

Proof-of-concept, actively evolving, running end-to-end on a Pixel 7a: voice
loop, wake word, streaming replies, face, dual LLM backend, voice settings, and
the turn journal all work.

Spotify playback is code-complete and unit-tested, and the Developer Dashboard
app is registered (redirect URI `spotify-sdk://auth`, Android package
`com.joshlb.robot67` with the debug keystore SHA-1). End-to-end playback still
needs one final on-device confirmation pass — the last attempt was cut short by
a flaky USB link before a "play …" command could be heard through to audio.

In flight on branches, not yet on `main`: learning modes (maths, story and
language activities), gating wake-word listening to when the screen is on, and
holding a wakelock while docked in landscape.
