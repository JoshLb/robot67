# WS13 Emoji Stripping Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Strip emoji from Claude's replies before TTS speaks them, since relying on the system prompt to never emit emoji is unreliable.

**Architecture:** New `lib/speech.dart` holds a pure, testable `prepareForSpeech(String text)` function (emoji-stripping regex + the existing "6-7" pronunciation fix, consolidated). `lib/main.dart`'s two `_toSpeech` call sites (`_sendToClaude`, `_previewVoice`) switch to it, and the old private `_toSpeech` method is deleted.

**Tech Stack:** Flutter, `dart:core` `RegExp` with the `unicode: true` flag — no new dependency.

## Global Constraints

- SDK: Dart ≥ 3.12.1
- No new pub.dev dependencies
- Test imports use `package:robot67/...` (matches `pubspec.yaml` `name: robot67`)
- This plan must run **first** among WS11/WS12/WS13 — see Sequencing note below

## Sequencing Note (read before dispatching any of WS11/WS12/WS13)

WS11, WS12, and WS13 all modify `lib/main.dart`, and their edits are not confined to disjoint regions: WS11 and WS13 both touch the TTS call line inside `_sendToClaude`; WS11 and WS12 both touch `_onMicTap`. **Do not dispatch implementer subagents for WS11/WS12/WS13 concurrently against the same working tree** — `superpowers:subagent-driven-development` explicitly forbids parallel implementation dispatches for exactly this reason (conflicting edits).

Recommended order, smallest/most-certain first: **WS13 → WS11 → WS12**. This plan (WS13) is written against `lib/main.dart` as it exists today (post-WS10). The WS11 plan is written assuming WS13 has already landed (its `_sendToClaude` snippet already calls `prepareForSpeech`, not `_toSpeech`). The WS12 plan is written assuming both WS13 and WS11 have landed.

If true parallelism across separate git worktrees is wanted instead of this sequential order, that's a legitimate alternative — but it trades away conflict-free application for merge-conflict resolution afterward on the known overlapping lines, which isn't worth it for changes this small. Sequential dispatch is the recommended approach.

---

## File Map

| File | Action | Responsibility |
|------|--------|-----------------|
| `lib/speech.dart` | Create | `prepareForSpeech(String) -> String`: strip emoji, fix "6-7" pronunciation, collapse whitespace |
| `test/speech_test.dart` | Create | Unit tests for `prepareForSpeech` |
| `lib/main.dart` | Modify | Remove `_toSpeech`; import and call `prepareForSpeech` at both call sites |

---

## Task 1: `lib/speech.dart` — `prepareForSpeech`

**Files:**
- Create: `lib/speech.dart`
- Create: `test/speech_test.dart`

**Interfaces:**
- Produces: `String prepareForSpeech(String text)` — used by `lib/main.dart` in Task 2

- [ ] **Step 1: Write the failing tests**

Create `test/speech_test.dart`:

```dart
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/speech.dart';

void main() {
  group('prepareForSpeech', () {
    test('strips a plain trailing emoji', () {
      expect(prepareForSpeech('Great job! 🎉'), 'Great job!');
    });

    test('strips a plain leading emoji', () {
      expect(prepareForSpeech('🦈 Sharks are amazing'), 'Sharks are amazing');
    });

    test('strips an emoji in the middle of a sentence without eating punctuation', () {
      expect(
        prepareForSpeech('Whoa, sharks are older than trees! 🦈 Isn\'t that wild?'),
        'Whoa, sharks are older than trees! Isn\'t that wild?',
      );
    });

    test('strips a combined/ZWJ emoji sequence (family emoji) leaving no stray characters', () {
      // Family emoji: man + ZWJ + woman + ZWJ + girl
      const family = '\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}';
      expect(prepareForSpeech('Just like your family $family is special'),
          'Just like your family is special');
    });

    test('strips multiple emoji in a row without leaving multiple spaces', () {
      expect(prepareForSpeech('So cool! 🎉🎊🥳 Right?'), 'So cool! Right?');
    });

    test('keeps the existing 6-7 pronunciation fix', () {
      expect(prepareForSpeech("Hi, I'm 6-7!"), "Hi, I'm 6 7!");
    });

    test('combines emoji stripping and the 6-7 fix in one string', () {
      expect(prepareForSpeech("I'm 6-7! 🤖"), "I'm 6 7!");
    });

    test('returns text unchanged when there is nothing to strip', () {
      expect(prepareForSpeech('Nothing unusual here.'), 'Nothing unusual here.');
    });
  });
}
```

- [ ] **Step 2: Run tests — expect failure (speech.dart doesn't exist yet)**

```
flutter test test/speech_test.dart
```

Expected: compile error — `package:robot67/speech.dart` not found.

- [ ] **Step 3: Create `lib/speech.dart`**

```dart
final RegExp _emojiPattern = RegExp(
  r'[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}\u{1F1E6}-\u{1F1FF}\u{2190}-\u{21FF}\u{2300}-\u{23FF}\u{FE0F}\u{200D}]',
  unicode: true,
);

/// Prepares model output for TTS: strips emoji (common Unicode ranges plus
/// the variation selector and zero-width joiner used to build combined
/// emoji like family/skin-tone sequences), fixes "6-7" to be spoken as two
/// digits, and collapses any whitespace left behind by removed characters.
String prepareForSpeech(String text) {
  final withoutEmoji = text.replaceAll(_emojiPattern, '');
  final numberFixed = withoutEmoji.replaceAll('6-7', '6 7');
  return numberFixed.replaceAll(RegExp(r' {2,}'), ' ').trim();
}
```

- [ ] **Step 4: Run tests — expect pass**

```
flutter test test/speech_test.dart
```

Expected: 8 tests pass, 0 failures.

- [ ] **Step 5: Commit**

```bash
git add lib/speech.dart test/speech_test.dart
git commit -m "feat: add prepareForSpeech to strip emoji before TTS"
```

---

## Task 2: Wire `prepareForSpeech` into `main.dart`

**Files:**
- Modify: `lib/main.dart`

**Interfaces:**
- Consumes: `prepareForSpeech(String) -> String` from Task 1 (`lib/speech.dart`)

- [ ] **Step 1: Add the import**

In `lib/main.dart`, the current imports are:

```dart
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'agent.dart';
import 'face.dart';
```

Add `speech.dart` after `face.dart`:

```dart
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'agent.dart';
import 'face.dart';
import 'speech.dart';
```

- [ ] **Step 2: Remove `_toSpeech`**

Delete this method entirely:

```dart
  // Ensures "6-7" is spoken as "six seven" (individual digits) by TTS
  String _toSpeech(String text) => text.replaceAll('6-7', '6 7');
```

- [ ] **Step 3: Update the `_sendToClaude` call site**

In `_sendToClaude`, replace:

```dart
      await _tts.speak(_toSpeech(reply));
```

With:

```dart
      await _tts.speak(prepareForSpeech(reply));
```

- [ ] **Step 4: Update the `_previewVoice` call site**

Replace:

```dart
  Future<void> _previewVoice() async {
    await _tts.stop();
    await _applyVoiceSettings();
    await _tts.speak(_toSpeech("Hi, I'm 6-7! Whoa, did you know sharks have been around longer than trees?"));
  }
```

With:

```dart
  Future<void> _previewVoice() async {
    await _tts.stop();
    await _applyVoiceSettings();
    await _tts.speak(prepareForSpeech("Hi, I'm 6-7! Whoa, did you know sharks have been around longer than trees?"));
  }
```

- [ ] **Step 5: Static-analyze and run the full test suite**

```
flutter analyze
flutter test
```

Expected: no new analyzer issues (in particular, no reference to the removed `_toSpeech`), all tests pass (13 existing + 8 new = 21).

- [ ] **Step 6: Commit**

```bash
git add lib/main.dart
git commit -m "feat: strip emoji from spoken replies via prepareForSpeech"
```

---

## Self-Review Checklist

- [x] **Spec coverage:** `prepareForSpeech` function (Task 1), both `_toSpeech` call sites updated including the `_previewVoice` one the original spec draft missed (Task 2 Step 4), `_toSpeech` deleted (Task 2 Step 2), no new dependency, testable via `test/speech_test.dart` — all covered.
- [x] **No placeholders:** every step has literal, complete code.
- [x] **Type consistency:** `prepareForSpeech(String) -> String` used identically in Task 1's implementation, Task 1's tests, and both Task 2 call sites.
