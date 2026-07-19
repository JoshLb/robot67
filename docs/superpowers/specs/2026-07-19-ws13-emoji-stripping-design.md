# WS13 — Strip Emoji Before Speech: Design Spec

**Date:** 2026-07-19
**Status:** Approved
**Depends on:** None (independent of WS10/WS11/WS12)

---

## Goal

67 shouldn't speak emoji characters out loud (TTS engines either skip them silently — inconsistent — or occasionally try to vocalize them). Relying on the system prompt to never emit emoji is unreliable, the same way relying on prompt instructions was unreliable for the recommendation-question bug WS10 fixed structurally. This is a client-side text-processing fix, not a prompt fix.

---

## Architecture

### Files

**`lib/speech.dart`** (new) — pulls `main.dart`'s existing `_toSpeech` out into its own testable file, the same "extract pure/testable logic out of main.dart" pattern WS10 established with `lib/agent.dart`.

```dart
final RegExp _emojiPattern = RegExp(
  r'[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}\u{1F1E6}-\u{1F1FF}\u{2190}-\u{21FF}\u{2300}-\u{23FF}\u{FE0F}\u{200D}]',
  unicode: true,
);

/// Prepares model output for TTS: strips emoji (common Unicode ranges +
/// variation selectors + zero-width joiner for combined emoji like
/// family/skin-tone sequences), fixes "6-7" to be spoken as two digits,
/// and collapses any whitespace left behind by removed characters.
String prepareForSpeech(String text) {
  final withoutEmoji = text.replaceAll(_emojiPattern, '');
  final numberFixed = withoutEmoji.replaceAll('6-7', '6 7');
  return numberFixed.replaceAll(RegExp(r' {2,}'), ' ').trim();
}
```

**`lib/main.dart`** (modified):
- Delete the existing `_toSpeech` method:
  ```dart
  // Ensures "6-7" is spoken as "six seven" (individual digits) by TTS
  String _toSpeech(String text) => text.replaceAll('6-7', '6 7');
  ```
- Add `import 'speech.dart';`
- Replace both call sites: `await _tts.speak(_toSpeech(reply));` in `_sendToClaude`, and `await _tts.speak(_toSpeech("Hi, I'm 6-7! ..."));` in `_previewVoice` — both become `prepareForSpeech(...)`. (Corrected during plan-writing: the original draft of this spec named only the `_sendToClaude` call site; `_previewVoice` has an identical one that would otherwise keep calling a deleted method.)

The regex covers the common emoji Unicode blocks (misc symbols & pictographs, supplemental symbols, emoticons, transport/map symbols, dingbats, regional-indicator flag pairs) plus `\u{FE0F}` (variation selector, forces emoji-style rendering) and `\u{200D}` (zero-width joiner, used to combine emoji into sequences like 👨‍👩‍👧). This is a best-effort match against the ranges that actually show up in normal conversational text, not a byte-for-byte match against the full Unicode emoji database — that level of precision isn't worth a new dependency for this use case.

---

## Testing

Pure string logic — genuinely unit-testable, unlike most of `main.dart`.

**`test/speech_test.dart`** (new):
- Plain emoji stripped: `"Great job! 🎉"` → `"Great job!"`
- Combined/ZWJ emoji sequence stripped (e.g. a family emoji, multiple codepoints joined by `\u{200D}`) leaves no stray characters or double spaces
- Mixed emoji and text mid-sentence collapses correctly, doesn't eat adjacent punctuation
- Existing "6-7" → "6 7" behavior is unchanged
- Text with no emoji is returned unchanged (aside from the 6-7 fix, if present)
- Multiple emoji in a row don't leave multiple spaces behind

---

## Out of scope (WS13)

- Filtering emoji from anywhere other than the TTS path — `_response`/`_transcript` are already established (WS10 final review) as write-only fields nothing displays, so there's no other surface that shows text to a kid or parent.
- A comprehensive/data-table-backed emoji matcher (e.g. via a dedicated package) — the regex approach is sufficient for conversational text and adds no new dependency.

---

## Success signal

Ask 67 something likely to produce emoji-flavored enthusiasm (a lot of models default to some emoji in casual replies) and confirm nothing is spoken except words — verified both by the new unit tests and a quick on-device listen.
