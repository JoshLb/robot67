# WS14: Spotify music playback — design

## Goal

Let 67 play music directly through Spotify when a kid asks — no need to hand the
phone over or open the Spotify app. "Play some Taylor Swift" should just start
playing.

## Constraints / decisions locked in during brainstorming

- **Direct playback, no Spotify UI.** Not a deep-link that opens the Spotify app —
  actual playback control from within 67, via Spotify's Android App Remote SDK.
- **Spotify Premium confirmed** on the account that will be logged into the Pixel.
  App Remote's playback commands (play/pause/resume/skip) require Premium; a free
  account would connect but reject most commands.
- **Real LLM tool-calling**, not keyword/regex detection. The model decides when a
  kid means "play music" vs. just talking about it, and extracts the query. This
  requires adding tool-use support to both `ClaudeClient` and `GeminiClient` in
  `lib/agent.dart`, which today only exchange plain text.
- **Controls: play + pause/stop + skip.** No volume control, no queueing, no
  playlist browsing.
- **Explicit content is filtered out** of search results before picking what to
  play.
- **Confirmations are app-templated, not a second LLM call** ("Playing X by Y!").
  One LLM call decides the tool call; the app executes it and speaks a templated
  line. This keeps music-request latency close to today's plain-text turns,
  instead of adding a full second round trip per request.

## Architecture

Two additions layer onto the existing voice loop (`STT → Agent67 → TTS`), kept
separate from each other:

**1. Tool-calling in `lib/agent.dart` (provider-agnostic).**

- New sealed type:
  ```dart
  sealed class AgentReply {}
  class TextReply extends AgentReply { final String text; }
  class ToolCallReply extends AgentReply { final String name; final Map<String, dynamic> args; }
  ```
- `LlmClient.ask()` is replaced by a method that accepts tool definitions and
  returns `AgentReply` instead of `String`. Both `ClaudeClient` and
  `GeminiClient` translate a single provider-agnostic tool-def list into their
  own wire format (Anthropic `tools` / `input_schema` blocks vs. Gemini
  `functionDeclarations`), and parse `tool_use` content blocks / `functionCall`
  parts back into `ToolCallReply`.
- `Agent67` splits its current `ask()`:
  - `Future<AgentReply> requestReply(String userText)` — calls the LLM with the
    tentative turn history, returns the reply, **no history side effect**.
  - `void completeTurn(String userText, String spokenText)` — records the user
    turn and the actual spoken text into history. Called once the final spoken
    text is known, which differs for plain replies (the text itself) vs. tool
    calls (the templated confirmation built after the Spotify action runs).
- `agent.dart` stays entirely ignorant of Spotify — it only knows "the model can
  call named tools" and returns structured data about that.

**2. `lib/spotify.dart` — a new module wrapping the `spotify_sdk` Flutter plugin**
(wraps Spotify's Android App Remote SDK + auth library).

- Owns: lazy connect/auth on first music request, resolving a text query to a
  playable URI via Spotify's Web API search, filtering explicit results, and
  issuing play/pause/resume/skip commands.
- Knows nothing about the LLM or conversation state — a plain "given a query, do
  a thing, tell me what happened" controller.
- Auth: `SpotifySdk.getAccessToken(clientId, redirectUrl, scope:
  'app-remote-control')` returns a token usable both for `connectToSpotifyRemote`
  and for calling the Web API directly (no separate client-secret /
  client-credentials flow needed — confirmed via the plugin's docs, which note
  the token from `getAccessToken` can be reused for Web API calls to avoid a
  second OAuth prompt).

**`main.dart` is the seam.** It asks the agent for a reply; if it's a tool call,
it dispatches to `SpotifyController`, builds a short templated confirmation from
the result, speaks that, then calls `completeTurn` with whatever text actually
got spoken. The state machine is unchanged (`idle → listening → processing →
speaking → idle`) — the Spotify call just happens during `processing`, same as
the LLM call does today.

## Tool schema

Two tools, exposed identically to both providers (translated into each
provider's native schema format):

```
play_music(query: string, type: "track" | "playlist" | "artist" = "track")
  — call when the kid asks to play/hear specific music: a song, artist, or
    mood/genre ("play Shake It Off", "play some Taylor Swift", "play something
    upbeat" → type: playlist)

control_playback(action: "pause" | "resume" | "skip")
  — call for "stop/pause the music", "keep playing" / "unpause",
    "skip/next song"
```

## Components

```dart
class SpotifyController {
  Future<SpotifyActionResult> play({required String query, String type = 'track'});
  Future<SpotifyActionResult> pause();
  Future<SpotifyActionResult> resume();
  Future<SpotifyActionResult> skip();
}

class SpotifyActionResult {
  final bool success;
  final String? trackName;     // for play: resolved title
  final String? artistName;    // for play: resolved artist (null for playlists)
  final String? failureReason; // 'not_found' | 'not_connected' | 'no_premium'
                                // | 'network' | 'nothing_playing'
}
```

`play()` internally: ensure connected (lazy `getAccessToken` +
`connectToSpotifyRemote`) → Web API `GET /v1/search?q=<query>&type=<type>` →
drop items where `explicit == true` → take first remaining match → `SpotifySdk
.play(spotifyUri: uri)`.

Confirmation templates live in `main.dart` as a small pure function (easy to
unit test in isolation from any Spotify/LLM call):

| Case | Spoken line |
|---|---|
| play success, track w/ artist | `"Playing {trackName} by {artistName}!"` |
| play success, playlist/artist (no single artist) | `"Playing {trackName}!"` |
| play failure: not_found | `"I couldn't find that on Spotify."` |
| play failure: not_connected / no_premium / network | `"Spotify isn't hooked up right now."` |
| pause | `"Pausing the music!"` |
| resume | `"Here we go again!"` |
| skip | `"Skipping to the next song!"` |
| pause/resume/skip failure: nothing_playing | `"There's no music playing right now."` |

## Data flow

```
kid speaks → STT transcript → _sendToClaude(text)
  → _agent.requestReply(text)          // one LLM call, tools attached
  ├─ TextReply(text)
  │    → speak(text) → _agent.completeTurn(text, text)
  └─ ToolCallReply(name, args)
       → dispatch to SpotifyController
       → SpotifyActionResult
       → templated confirmation string
       → speak(confirmation) → _agent.completeTurn(text, confirmation)
```

## Error handling

- **Spotify app not installed / not logged in / connect fails:**
  `SpotifyController` catches the SDK's connection exception, returns
  `failureReason: 'not_connected'`. Spoken aloud, not a hard app error — the kid
  hears "Spotify isn't hooked up right now" and the conversation continues
  normally.
- **No Premium** (shouldn't happen given the confirmed account, but the SDK can
  still surface this): App Remote returns an error on `play`/`resume`; mapped to
  `'no_premium'`, same friendly phrasing as `not_connected`.
- **No search results, or all matches filtered out as explicit:**
  `failureReason: 'not_found'`.
- **Network failure on search:** `failureReason: 'network'`.
- **pause/resume/skip with nothing playing:** App Remote errors caught and
  treated as a soft failure (`'nothing_playing'`), not an exception.
- None of the above should ever propagate past `_sendToClaude`'s existing
  try/catch as an unhandled exception, and none of them should trigger the
  existing generic `_setError('Connection error...')` path — a Spotify hiccup is
  a normal conversational beat, not a connectivity failure, so it's always
  spoken in-character rather than shown as an error state.

## Testing

**Unit-testable (pure logic, no device/network needed):**
- Tool-call parsing for both `ClaudeClient` and `GeminiClient` against mocked
  HTTP responses, verifying the resulting `AgentReply` shape.
- The explicit-filter + first-match search-resolution logic, given a mocked
  Web API search response.
- The confirmation-templating function, given various `SpotifyActionResult`
  values.

**Not unit-testable — manual on-device verification** (same approach already
used for STT/TTS in this project): the actual Spotify auth/connect flow; real
search → play → pause → resume → skip on the Pixel with the Premium account;
the full voice-loop-to-Spotify round trip end to end.

## Setup requirements (not code, but needed before implementation can run)

- Register an app in the Spotify Developer Dashboard: get a Client ID, add the
  Pixel build's package name + SHA-1 debug fingerprint, and register a redirect
  URI (e.g. `robot67://callback`).
- Add `SPOTIFY_CLIENT_ID` (and the redirect URI, not secret) to
  `dart_defines.env`, following the existing pattern of `CLAUDE_API_KEY` /
  `GEMINI_API_KEY` — no client secret is needed since auth goes through the
  SDK's user-facing flow, not a client-credentials flow.
- Android manifest: add `com.spotify.music` to `<queries>` (Android 11+ package
  visibility). The redirect URI's intent filter does NOT need to be declared in
  this app's manifest — the `com.spotify.android:auth` library declares
  `RedirectUriReceiverActivity` in its own manifest, templated with
  `${redirectSchemeName}`/`${redirectHostName}` placeholders (see below).
- **Add the `spotify_sdk` package to `pubspec.yaml`, then set up the
  `:spotify-app-remote` Gradle module by hand** — the plugin's own
  `dart run spotify_sdk:android_setup` script and its docs both assume Groovy
  `android/settings.gradle`/`android/app/build.gradle`, but a `flutter create`
  project on a recent Flutter version uses Kotlin DSL
  (`settings.gradle.kts`/`build.gradle.kts`) by default, which the script
  doesn't detect (it errors or silently no-ops). This was discovered by
  actually running `flutter run` and hitting `Project with path
  ':spotify-app-remote' could not be found` — the setup script's own claims
  (including a since-corrected earlier version of this doc, which wrongly
  said "no manual AAR downloads required") don't hold for a `.kts` project.
  Manual equivalent, mirroring exactly what the script does for Groovy
  projects:
  1. Download the latest `spotify-app-remote-release-*.aar` from
     `https://github.com/spotify/android-sdk/releases/latest` into a new
     `android/spotify-app-remote/` directory.
  2. Add `android/spotify-app-remote/build.gradle` (plain Groovy is fine here
     — Gradle allows per-subproject DSL mixing):
     ```groovy
     configurations.maybeCreate("default")
     artifacts.add("default", file('spotify-app-remote-release-0.8.0.aar'))
     ```
  3. Add `include(":spotify-app-remote")` to `android/settings.gradle.kts`.
  4. Add to `android/app/build.gradle.kts`'s `defaultConfig` block:
     ```kotlin
     manifestPlaceholders["redirectSchemeName"] = "spotify-sdk"
     manifestPlaceholders["redirectHostName"] = "auth"
     ```
  These four steps are exactly what `AndroidModuleCreator` in the plugin's
  own `bin/android_module_creator.dart` does for a Groovy project — just
  hand-applied because the script can't find `.kts` files by that name.
- **Enable "Block explicit content" on the logged-in Spotify account.** The
  explicit-content filter in `SpotifyController` only inspects the `explicit`
  flag on track objects — Spotify's playlist and artist objects don't carry
  that flag at all, so a `play_music` request resolved as `type: playlist` or
  `type: artist` bypasses the app-level filter entirely and defers fully to
  Spotify's own content controls. For this to be safe for kids, the account's
  own explicit-content block (Spotify app → Settings → Content restrictions)
  must be turned on — the code cannot substitute for it on those two paths.

## Out of scope (deliberately, per YAGNI)

- Volume control, queueing, playlist browsing/management.
- iOS (this app targets the Pixel 7a only right now).
- Any Spotify-side content restriction beyond the explicit-flag filter — relies
  on the account's own Spotify settings otherwise.
- The two-call round-trip / model-voiced confirmation approach (Option B from
  brainstorming) — deferred; templated confirmations are used instead.
