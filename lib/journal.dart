import 'dart:convert';

/// WS17 — the turn journal and insight digest.
///
/// Two append-only JSONL files live under the app's external files dir so
/// `adb pull` can read them with no `run-as` and no root:
///
///   turns.jsonl    — one metadata row per turn, plus barge-in markers
///   insights.jsonl — one row per rollup, holding aggregate pattern lines
///
/// Neither file ever contains a transcript. Transcripts live in RAM for the
/// length of one rollup window and are discarded — on success and on failure.

// ── The rollup prompt — this is feature B; everything else is plumbing ───────
//
// Kept as a versioned constant so a change to the digest's character shows up
// in git history rather than being invisible.
const String kRollupPrompt = '''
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
''';

/// Longest insight line kept, measured after quote-stripping. A genuine
/// pattern line is short; a smuggled verbatim quote is long.
const int kMaxInsightLineChars = 120;

/// Straight and curly quotes, plus backtick. Written as \u escapes on
/// purpose: the literal characters have been silently lost to encoding
/// before.
final RegExp _quoteChars = RegExp("[\"'\u2018\u2019\u201c\u201d`]");

/// Cheap backstop against a model that ignores the "never quote" rule.
///
/// This is a guard against model sloppiness, **not** against an adversarial
/// model — the model itself is the real redaction boundary, which is a soft
/// guarantee. Returns null for a line that should not be written at all.
String? sanitizeInsightLine(String line) {
  final stripped = line.replaceAll(_quoteChars, '').trim();
  if (stripped.isEmpty) return null;
  if (stripped.length > kMaxInsightLineChars) return null;
  return stripped;
}

/// UTC, second precision — `2026-07-27T14:03:12Z`.
String _isoSeconds(DateTime at) =>
    at.toUtc().toIso8601String().replaceFirst(RegExp(r'\.\d+'), '');

/// One completed turn. Metadata only — [charsIn]/[charsOut] are length
/// proxies, never content.
String encodeTurnRow({
  required DateTime at,
  required int index,
  required String trigger, // 'tap' | 'wake'
  required int sttMs,
  required int agentMs,
  required int ttsMs,
  String? tool, // 'play_music' | 'control_playback' | null
  required String outcome, // 'ok' | 'error'
  required int charsIn,
  required int charsOut,
  required bool repeat,
}) =>
    jsonEncode({
      't': _isoSeconds(at),
      'i': index,
      'trigger': trigger,
      'stt_ms': sttMs,
      'agent_ms': agentMs,
      'tts_ms': ttsMs,
      'tool': tool,
      'outcome': outcome,
      'chars_in': charsIn,
      'chars_out': charsOut,
      'repeat': repeat,
    });

/// A barge-in: the kid cut 6-7 off mid-sentence. Written as its own row
/// correlated by [index], because it happens *after* the turn row is written.
String encodeBargeInRow({required DateTime at, required int index}) =>
    jsonEncode({'t': _isoSeconds(at), 'i': index, 'event': 'barge_in'});

/// One rollup's worth of aggregate pattern lines, covering turns
/// [from]..[to] inclusive.
String encodeInsightRow({
  required DateTime at,
  required int from,
  required int to,
  required List<String> lines,
}) =>
    jsonEncode({
      't': _isoSeconds(at),
      'from': from,
      'to': to,
      'lines': lines,
    });
