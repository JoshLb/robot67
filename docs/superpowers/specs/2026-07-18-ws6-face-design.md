# WS6 — Face on Pixel: Design Spec

**Date:** 2026-07-18
**Status:** Approved
**Depends on:** WS3 (face design, complete), WS5 (Flutter voice loop, complete)

---

## Goal

Wire the approved WS3 face design into the Flutter app on Pixel 7a. The face animates in sync with the voice pipeline. Five visual states. Tapping the face starts listening. No separate mic button.

Wake word (Porcupine) is explicitly **out of scope** — deferred to a follow-on session after WS8.

---

## Architecture

### Files

**`lib/face.dart`** (new) — self-contained face module. `main.dart` knows nothing about how the face works internally.

- `enum FaceVisualState { sleep, idle, listening, thinking, talking }`
- `class FacePainter extends CustomPainter` — draws the face on a Canvas using the approved WS3 SVG geometry
- `class FaceWidget extends StatefulWidget` — owns all animation controllers, blink timer, sleep timer, and state mapping

**`lib/main.dart`** (modified) — minimal changes:
- Import and place `FaceWidget` in the widget tree
- Pass `_state` (`_State`) to `FaceWidget`
- Pass `onTap: _startListening` callback
- Remove the old mic button
- Move profile toggle (`E | Moo`) and settings (⊞) to a slim row at the bottom

### Interface

```dart
FaceWidget(
  appState: _state,       // _State from main.dart
  onTap: _startListening, // called when face is tapped in idle or sleep
)
```

`FaceWidget` is a black box. `main.dart` does not change its state logic — `_startListening()`, `_processInput()`, `_speak()` all stay as-is.

---

## Visual States

| App `_State`   | Face `FaceVisualState` | What the face does                                              |
|----------------|------------------------|-----------------------------------------------------------------|
| `idle`         | `idle`                 | Slow breathe (5 s), glance left every 7.5 s, smile, cheeks 35% |
| `listening`    | `listening`            | Head tilts −5°, eyes scale up 12%, cheeks 60%, ping ring pulses |
| `processing`   | `thinking`             | Head sways ±3° (2.6 s), eyes shift up-right, 3 dots bob        |
| `speaking`     | `talking`              | Head nods (1.4 s), amplitude-driven mouth, cheeks 50%          |
| *(timer only)* | `sleep`                | Slower breathe (4.6 s), eyes squish to 14%, mouth squishes flat |

Sleep is face-internal. No `_State.sleep` is added to the app.

---

## Face Geometry (from approved WS3 design)

ViewBox: 400 × 340. All coordinates are proportional — CustomPainter scales to widget size.

| Element        | Shape          | Position / Size                              | Color        |
|----------------|----------------|----------------------------------------------|--------------|
| Eye L          | Ellipse        | cx=145, cy=150, rx=30, ry=34                | `#372B27`    |
| Eye R          | Ellipse        | cx=255, cy=150, rx=30, ry=34                | `#372B27`    |
| Bridge         | Line           | (150,150)→(250,150), strokeWidth=9          | `#372B27`    |
| Cheek L        | Ellipse        | cx=96, cy=205, rx=30, ry=20                 | `#FF9E88`    |
| Cheek R        | Ellipse        | cx=304, cy=205, rx=30, ry=20                | `#FF9E88`    |
| Mouth          | Ellipse        | cx=200, cy=228, rx=34, ry=17                | `#372B27`    |
| Smile          | Cubic path     | M168,222 Q200,247 232,222, strokeWidth=9    | `#372B27`    |
| Thought dot 1  | Circle         | cx=285, cy=92, r=6                           | `#FF8B6B`    |
| Thought dot 2  | Circle         | cx=305, cy=80, r=7.5                         | `#FF8B6B`    |
| Thought dot 3  | Circle         | cx=327, cy=66, r=9                           | `#FF8B6B`    |
| Ping ring      | Circle stroke  | cx=200, cy=165, r=150, strokeWidth=4        | `#FF8B6B`    |

---

## Animations

One `AnimationController` per looping animation. Each is started/stopped on state change — no controllers run when not needed.

| Controller      | Duration | Curve              | Active in            | Drives                                 |
|-----------------|----------|--------------------|----------------------|----------------------------------------|
| `_breathe`      | 5.0 s    | easeInOut, repeat  | idle                 | faceGroup scale 1→1.012→1             |
| `_breatheSleep` | 4.6 s    | easeInOut, repeat  | sleep                | scale 1→1.02→1, translateY 0→3→0      |
| `_glance`       | 7.5 s    | easeInOut, repeat  | idle                 | eyes translateX 0→−5→0 (at 64–82%)   |
| `_ping`         | 2.1 s    | easeOut, repeat    | listening            | ring scale 0.72→1.15, opacity 0.5→0  |
| `_sway`         | 2.6 s    | easeInOut, repeat  | thinking             | faceGroup rotate 3→−3→3 deg           |
| `_nod`          | 1.4 s    | easeInOut, repeat  | talking              | faceGroup translateY 0→−3→0          |
| `_mouth`        | continuous | —                | talking              | mock amplitude (see below)             |

**Blink:** `Timer` fires every `2200 + Random().nextInt(2600)` ms during any awake state. Sets a `_blinking` bool for 90 ms, repaint forces eyes to scaleY(0.12).

**Mouth (talking):** Mock amplitude from the HTML design:
```dart
double mockLevel(double t) {
  final word = max(0.0, sin(t * 1.2 * pi * 2));
  final syl  = 0.5 + 0.5 * sin(t * 9 * pi * 2 + sin(t * 3));
  return min(1.0, max(0.0, word * (0.35 + 0.65 * syl)));
}
// Applied as:
// mouthScaleY = 0.22 + level * 1.15
// mouthScaleX = 1.0 - level * 0.12
```
Real amplitude can replace `mockLevel` when/if ElevenLabs streaming is added.

---

## Sleep Behavior

```dart
const kSleepAfter = Duration(minutes: 5);
```

- Timer starts every time `FaceVisualState` becomes `idle`
- If nothing happens for 5 minutes → transition to `sleep`
- Any tap on the face cancels the timer and wakes to `idle`, then calls `onTap`
- If `_state` changes to `listening/processing/speaking`, timer is cancelled
- Timer restarts when `_state` returns to `idle` (i.e., after each conversation turn)

---

## UI Layout

```
┌─────────────────────────────┐
│                             │
│      ┌───────────┐          │
│      │           │          │  ← cream face panel, soft shadow
│      │   face    │          │    fills ~75% of screen height
│      │           │          │
│      └───────────┘          │
│                             │
│    [ E | Moo ]   [ ⊞ ]     │  ← slim bottom row
└─────────────────────────────┘
```

- Background: `#FBF2E3` (warm cream — light, not dark)
- Face panel: `#F3E4CC` (slightly deeper cream), rounded corners (34px radius), warm shadow
- Face panel aspect ratio: 5:4 (from WS3 design), width = min(84vw, 400px) equivalent in Flutter
- Tap anywhere on the face panel → `onTap` (if in idle or sleep)
- Profile toggle and settings remain accessible at bottom

---

## Out of Scope (WS6)

- Wake word / Porcupine (deferred post-WS8)
- Real audio amplitude from TTS (mock is sufficient for prototype)
- Rive — pure Flutter CustomPainter instead
- WebView — not needed

---

## Success Signal

Put the Pixel in the shell and show it to a kid without explaining it. Do they look at the face? Do they talk *to* it rather than *at* it?
