# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

robot67 is a Flutter voice-assistant app that is the "brain and face" of a physical
robot named **6-7** ("six-seven"), running on a Pixel 7a. It's a proof-of-concept:
prove the voice conversation loop (and now, tool-calling to control Spotify) works
before building physical hardware around it. Target users are two specific kids,
"E" (age 7) and "Moo" (age 10), each with their own system-prompt profile.

## Commands

```powershell
# Run on the connected Pixel (dart_defines.env is gitignored — holds API keys)
flutter run --dart-define-from-file=dart_defines.env

# Run the full test suite
flutter test

# Run a single test file
flutter test test/agent_test.dart

# Build a debug APK
flutter build apk --debug --dart-define-from-file=dart_defines.env

# Static analysis
flutter analyze
```

`dart_defines.env` (gitignored) must define: `CLAUDE_API_KEY`, `GEMINI_API_KEY`,
`SPOTIFY_CLIENT_ID`, `SPOTIFY_REDIRECT_URL` (see `lib/main.dart`'s
`String.fromEnvironment(...)` consts for the full list).

## Architecture

The app is one continuous voice loop driven by a single state machine
(`AppState`: idle → listening → processing → speaking → idle) in
`lib/main.dart`'s `_Home67State`. Tapping the face (or the wake-word detector
firing) starts listening; `speech_to_text` transcribes; the transcript goes to
`Agent67`; the reply is spoken with `flutter_tts`.

**`lib/agent.dart` — the LLM seam.** `LlmClient` is an abstract interface
implemented by `ClaudeClient` (Anthropic Messages API) and `GeminiClient`
(Google Generative Language API); either can be swapped at runtime via
`Agent67.setLlm()` (the settings sheet's Claude/Gemini toggle). Both clients
support real tool-calling: a provider-agnostic `ToolDef` (JSON-Schema-shaped
`parameters`) gets translated into each provider's own wire format
(Anthropic `tools`/`input_schema` vs. Gemini `functionDeclarations`), and a
reply comes back as a `sealed class AgentReply` — either `TextReply` (plain
text to speak) or `ToolCallReply` (a tool name + args to execute). `Agent67`
holds the conversation history and the fixed tool list, and splits a turn into
two steps: `requestReply(userText)` hits the LLM and returns the reply without
touching history; `completeTurn(userText, spokenText)` records the turn once
the caller knows what was actually said out loud (the model's own text, or a
templated confirmation built after running a tool). This split exists so a
tool-call turn's history entry is the human-readable confirmation, not a raw
tool-call/tool-result protocol pair — there is no "unanswered tool call"
history state to reconcile on the next turn.

**`lib/spotify.dart` — Spotify domain logic, LLM-ignorant.** `spotifyTools`
defines the two tools exposed to the model (`play_music`, `control_playback`).
`SpotifyController` resolves a text query to a playable Spotify URI via the
Web API search endpoint (filtering out `explicit == true` track results —
note: playlist/artist search results carry no `explicit` flag at all, so that
filter is a no-op for those two query types; the Spotify account's own
"block explicit content" setting is the real backstop), then issues
play/pause/resume/skip through Spotify's Android App Remote SDK. The SDK
itself is wrapped behind an abstract `SpotifyRemote` interface
(`SdkSpotifyRemote` is the real implementation) purely so `SpotifyController`
is unit-testable with a fake, the same seam pattern as `LlmClient`. Every
public method returns a `SpotifyActionResult` (never throws) — Spotify
failures are a normal conversational beat (a friendly spoken line), never the
generic connection-error path.

**`lib/main.dart` is the integration seam** between the two above: it builds
the `Agent67`/`SpotifyController` pair, dispatches a `ToolCallReply` to
`SpotifyController`, and turns the result into spoken text via the pure
`spotifyConfirmation(action, result)` function.

**`lib/wake_word.dart`** runs a fully on-device three-stage openWakeWord
pipeline (melspectrogram → embedding → classifier ONNX models, bundled under
`assets/wake_word/`) over a live 16kHz mono PCM mic stream, so the robot can
be woken by saying its name instead of requiring a tap. Frame processing is
serialized through a chained `Future` so overlapping async ONNX inference
calls never run concurrently against the same session. `WakeWordPipelineState`
is kept as an isolated, separately-testable class specifically so its rolling
buffers/reset logic can be tested without the concrete audio/ONNX I/O.

The mic is open **only while the app is `AppLifecycleState.resumed` and the
state machine is idle** — the pure `shouldWakeWordListen()` predicate decides,
and `_Home67State._syncWakeWord()` is the only caller of the detector's
`start()`/`stop()` so screen state and turn state can't drift apart. This app
deliberately declares no foreground service (`AndroidManifest.xml` grants only
`RECORD_AUDIO`), so Android revokes mic access the moment 6-7 leaves the
foreground; listening only when `resumed` keeps the app's belief matched to
what the OS actually permits. If you ever want wake-on-screen-off, that needs
a foreground service + notification, not a change to this predicate.

**`lib/stt_turn.dart`'s `SttTurnAccumulator`** exists because some platform STT
backends mark results `finalResult: true` at every natural pause mid-sentence,
not just at the end of a turn — it joins every chunk seen during a turn and
only hands back the transcript when the caller (STT's own pauseFor/listenFor
timeout) decides the turn itself has ended.

**`lib/face.dart`** is the self-contained animated face module (`FaceWidget`,
`FacePainter`, `FaceVisualState`) — a `CustomPainter` face with distinct
sleep/idle/listening/thinking/talking visual states, driven by `AppState`.

**`lib/speech.dart`**'s `prepareForSpeech()` is a small text-cleanup pass run
on every string before it's handed to TTS: strips emoji, and rewrites "6-7" to
"6 7" so it's spoken as two digits rather than misread.

## Working conventions in this repo

- Design/planning work for non-trivial features follows a spec → plan →
  implementation cycle, with artifacts kept under `docs/superpowers/specs/`
  and `docs/superpowers/plans/` (dated, workstream-numbered — e.g.
  `2026-07-26-ws14-spotify-integration-design.md`). Check there for the
  rationale behind existing architecture before assuming something is
  undocumented.
- Every `LlmClient` implementation and `SpotifyRemote` implementation exists
  specifically to keep the corresponding controller (`Agent67`,
  `SpotifyController`) unit-testable against a fake — follow that seam
  pattern rather than reaching for a mocking framework when adding new
  external integrations.

## Android / Spotify build notes (non-obvious gotchas)

- **`applicationId` is `com.joshlb.robot67`, but `namespace` (and
  `MainActivity`'s package) is still `com.example.robot67`.** That mismatch is
  intentional and valid: Spotify's auth flow matches the *installed* package
  (`applicationId`) against the Android package registered in the Spotify
  Developer Dashboard, and Spotify rejects `com.example.*` as a placeholder —
  so the applicationId had to become a real ID. The internal namespace is
  cosmetic and wasn't worth the churn of moving `MainActivity.kt`. If you
  change the `applicationId`, you must re-register the new package (with the
  debug keystore SHA-1) in the Spotify Dashboard or auth breaks with
  `AUTHENTICATION_SERVICE_UNAVAILABLE`.
- **The `:spotify-app-remote` Gradle module is committed by hand** under
  `android/spotify-app-remote/` (the `.aar` plus a Groovy `build.gradle`), and
  wired in via `include(":spotify-app-remote")` in `settings.gradle.kts` plus
  `manifestPlaceholders` in `app/build.gradle.kts`. The `spotify_sdk` plugin's
  own `dart run spotify_sdk:android_setup` script only knows how to edit Groovy
  `.gradle` files and silently does nothing on this Kotlin-DSL (`.kts`) project
  — so the module is maintained manually. If `spotify_sdk` is upgraded, re-check
  whether a newer `.aar` needs downloading (its filename is version-pinned in
  that module's `build.gradle`).
- The Spotify auth library declares its own `RedirectUriReceiverActivity` in
  its manifest via the `redirectSchemeName`/`redirectHostName` placeholders — do
  **not** also declare that activity in this app's `AndroidManifest.xml` (it
  was removed for exactly this reason).
