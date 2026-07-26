# 6-7 (robot67)

A voice-assistant robot for two kids, built as a Flutter app running on a
Pixel 7a. **6-7** ("six-seven") is a friendly, patient voice helper — not a
person, not a friend, and honest about it — that talks with kids, helps with
curiosity and homework (coaching, never doing it for them), plays simple
games, and can now play music through Spotify on request.

This repo is a proof-of-concept: prove the voice conversation loop (and the
tool-calling needed to act on the world, e.g. Spotify) works well before
building physical hardware around it.

## What it does

- **Voice loop:** tap the animated face (or say the wake word) → speech-to-text
  → an LLM reply → text-to-speech, all on-device except the LLM call itself.
- **Two kid profiles**, "E" (age 7) and "Moo" (age 10), each with their own
  system prompt layered on a shared "spine" — switch between them from the UI.
- **Choice of LLM backend** (Claude Haiku or Gemini Flash-Lite), toggleable
  live from the settings sheet.
- **On-device wake word** ("hey 67") via a three-stage ONNX pipeline
  (openWakeWord), so the robot can be woken without a tap.
- **Spotify music playback** — the LLM can call real tools (`play_music`,
  `control_playback`) to search, play, pause, resume, or skip tracks directly
  through Spotify's Android App Remote SDK, with no Spotify UI shown and
  explicit-content filtering on search results.
- **Animated face** (`CustomPainter`) with distinct sleep / idle / listening /
  thinking / talking visual states.

## How it's built

- **Flutter** (Dart 3), targeting Android (Pixel 7a) first.
- **`speech_to_text`** for STT, **`flutter_tts`** for TTS.
- **Claude (Anthropic Messages API) and Gemini (Google Generative Language
  API)** as interchangeable LLM backends, both wired for real tool-calling —
  not keyword matching — so the model itself decides when a request means
  "play music" versus just talking about it.
- **Spotify's Android App Remote SDK** (via the `spotify_sdk` plugin) for
  direct playback control, plus the Spotify Web API for search.
- **`flutter_onnxruntime`** running a bundled openWakeWord model pipeline
  (melspectrogram → embedding → classifier) over a live mic stream for local,
  offline wake-word detection.
- Every external integration (LLM provider, Spotify) sits behind a small
  abstract interface (`LlmClient`, `SpotifyRemote`) so the surrounding logic
  is unit-tested against a fake rather than the real network/SDK — see
  `CLAUDE.md` for the fuller architecture breakdown.

Design docs and implementation plans for each feature live under
`docs/superpowers/specs/` and `docs/superpowers/plans/`, in case you want the
reasoning behind a decision rather than just the code.

## Running it

```powershell
flutter run --dart-define-from-file=dart_defines.env
```

`dart_defines.env` is gitignored and must define `CLAUDE_API_KEY`,
`GEMINI_API_KEY`, `SPOTIFY_CLIENT_ID`, and `SPOTIFY_REDIRECT_URL`.

```powershell
flutter test       # run the test suite
flutter analyze    # static analysis
```

## Status

Proof-of-concept, actively evolving. The voice loop, face, and dual LLM
backend are working end-to-end on a Pixel 7a.

Spotify playback is code-complete, unit-tested, and the app builds and runs on
the Pixel. The Spotify Developer Dashboard app is registered (redirect URI
`spotify-sdk://auth`; Android package `com.joshlb.robot67` with the debug
keystore SHA-1). End-to-end playback still needs a final confirmation pass on
the device — the last test session was cut short by a flaky USB link before a
"play …" command could be verified through to audio. See the WS14 docs under
`docs/superpowers/` and the project memory for the exact remaining checks.

The on-device **wake word** ("hey 67") is currently disabled at runtime: its
classifier model (`assets/wake_word/hey_67.onnx`) isn't bundled, so the app
logs `WakeWord init failed` and falls back to tap-to-talk, which works fine.
