import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'agent.dart';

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

// ── JournalSink — the file-I/O seam ──────────────────────────────────────────

/// Where journal lines go. Abstracted purely so [Journal] is testable without
/// touching the filesystem — the same seam pattern as `SpotifyRemote` and
/// `LlmClient`.
abstract class JournalSink {
  Future<void> appendTurn(String jsonLine);
  Future<void> appendInsight(String jsonLine);
}

/// One buffered turn, held in RAM only, never written anywhere.
typedef _BufferedTurn = ({String transcript, String reply});

// ── Journal — per-turn metadata now, aggregate insight every N turns ────────

class Journal {
  Journal({
    required this.sink,
    required this.llm,
    this.turnsPerRollup = 10,
  });

  final JournalSink sink;

  /// A **pinned** client — deliberately not `Agent67`'s swappable one, so
  /// flipping the Claude/Gemini toggle cannot change what the digest looks
  /// like week over week.
  final LlmClient llm;

  final int turnsPerRollup;

  /// Transcripts and replies awaiting the next rollup. RAM only. Never
  /// written to [sink], never persisted, discarded on every path.
  final List<_BufferedTurn> _buffer = [];

  String? _lastTranscript;

  /// Index of the first turn in the current buffer, for the insight row's
  /// `from` field. Introduced here rather than in Task 3 because nothing read
  /// it until the rollup existed.
  int? _bufferFromIndex;

  /// Serializes rollups so two can never run concurrently against the same
  /// client — the same chained-Future technique `wake_word.dart` uses to keep
  /// overlapping async ONNX calls off one session.
  Future<void> _rollupChain = Future<void>.value();

  /// Completes when every in-flight rollup has finished. Production code
  /// never awaits this — it exists so tests need no arbitrary delays.
  Future<void> get rollupSettled => _rollupChain;

  /// How many turns are waiting for the next rollup. Visible so tests can
  /// assert the privacy guarantee directly.
  int get bufferedTurns => _buffer.length;

  static String _normalize(String s) =>
      s.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');

  /// Appends one turn's metadata immediately, and buffers [transcript] and
  /// [reply] in RAM for the next rollup. Neither string is ever written to
  /// [sink]. Never throws — a journalling failure must never interrupt a
  /// conversation.
  Future<void> recordTurn({
    required int index,
    required String transcript,
    required String reply,
    required String trigger,
    required int sttMs,
    required int agentMs,
    required int ttsMs,
    String? tool,
    required String outcome,
  }) async {
    final repeat = _lastTranscript != null &&
        _normalize(transcript) == _normalize(_lastTranscript!);
    _lastTranscript = transcript;

    try {
      await sink.appendTurn(encodeTurnRow(
        at: DateTime.now(),
        index: index,
        trigger: trigger,
        sttMs: sttMs,
        agentMs: agentMs,
        ttsMs: ttsMs,
        tool: tool,
        outcome: outcome,
        charsIn: transcript.length,
        charsOut: reply.length,
        repeat: repeat,
      ));
    } catch (_) {
      // Lost data, not a broken conversation.
    }

    // Buffering happens even if the metadata write failed — the two are
    // independent, and the rollup is the more interesting of the two.
    _bufferFromIndex ??= index;
    _buffer.add((transcript: transcript, reply: reply));

    if (_buffer.length >= turnsPerRollup) _fireRollup(index);
  }

  /// Appends a standalone barge-in marker correlated to a turn index.
  /// Never throws.
  Future<void> recordBargeIn(int turnIndex) async {
    try {
      await sink.appendTurn(
        encodeBargeInRow(at: DateTime.now(), index: turnIndex),
      );
    } catch (_) {
      // As above.
    }
  }

  /// Hands the buffered batch to a serialized background rollup.
  ///
  /// The buffer is snapshotted and cleared **synchronously, here** — before
  /// the network call is even started. That is deliberate and is the whole
  /// privacy guarantee: there is no path (success, failure, timeout, app
  /// kill) on which unsummarised transcripts survive in RAM, and no queue
  /// that could quietly become the durable transcript store this design
  /// exists to avoid.
  void _fireRollup(int toIndex) {
    final batch = List<_BufferedTurn>.of(_buffer);
    final from = _bufferFromIndex ?? toIndex;
    _buffer.clear();
    _bufferFromIndex = null;

    // Unawaited by design: the rollup must add zero latency to the turn.
    // catchError is mandatory — an unhandled async exception is a crash in
    // Flutter, and a failed rollup is not worth crashing over. It is also
    // defence-in-depth rather than a reachable path today: every await inside
    // _runRollup is already guarded by its own local try/catch, so nothing
    // currently escapes to here. It exists so a future edit that adds an
    // unguarded await inside _runRollup fails safe instead of crashing.
    _rollupChain = _rollupChain
        .then((_) => _runRollup(batch, from, toIndex))
        .catchError((Object _) {});
    unawaited(_rollupChain);
  }

  Future<void> _runRollup(List<_BufferedTurn> batch, int from, int to) async {
    final batchText = batch
        .map((t) => 'Child: ${t.transcript}\nRobot: ${t.reply}')
        .join('\n\n');

    // One attempt, then exactly one retry. Then the batch is gone for good.
    String? text;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        // A stalled connection with no timeout would hang here forever.
        // Because rollups are serialized through _rollupChain, a hung
        // attempt would block every later rollup's `.then`, pinning their
        // batches' transcripts in RAM indefinitely — exactly the durable
        // backlog this design exists to avoid. The timeout bounds that: a
        // stall becomes an ordinary failure, caught below and sent through
        // the normal retry-then-drop path.
        final reply = await llm.ask(
          kRollupPrompt,
          [(role: 'user', content: batchText)],
        ).timeout(const Duration(seconds: 30));
        if (reply is! TextReply) return; // a tool call here is nonsense
        text = reply.text;
        break;
      } catch (_) {
        // Fall through to the retry; on the second failure, give up.
      }
    }
    if (text == null) return;

    final lines = text
        .split('\n')
        .map(sanitizeInsightLine)
        .whereType<String>()
        .toList();
    if (lines.isEmpty) return;

    try {
      await sink.appendInsight(
        encodeInsightRow(at: DateTime.now(), from: from, to: to, lines: lines),
      );
    } catch (_) {
      // Lost insight, not a broken conversation.
    }
  }
}

// ── FileJournalSink — two append-only JSONL files ────────────────────────────

/// Writes to the app's **external** files dir
/// (`/sdcard/Android/data/com.joshlb.robot67/files/`), which `adb pull` reads
/// directly. The internal dir would need `adb shell run-as`, which is enough
/// friction that the readout would not happen.
///
/// Trade-off, stated plainly: external app-specific storage is reachable by
/// anyone with USB access to an unlocked phone. Under Android 10+ scoped
/// storage other apps cannot read it. Given the contents are aggregate
/// pattern lines rather than transcripts, that exposure is acceptable — but
/// it is a real widening versus internal storage.
class FileJournalSink implements JournalSink {
  FileJournalSink(this.dir);

  /// Resolves the platform's external files dir. Returns null when the
  /// platform has none (iOS, desktop, or a device with no external storage),
  /// in which case the caller should simply not journal.
  static Future<FileJournalSink?> create() async {
    try {
      final dir = await getExternalStorageDirectory();
      if (dir == null) return null;
      return FileJournalSink(dir);
    } catch (_) {
      return null;
    }
  }

  final Directory dir;

  String get turnsPath => '${dir.path}${Platform.pathSeparator}turns.jsonl';
  String get insightsPath =>
      '${dir.path}${Platform.pathSeparator}insights.jsonl';

  @override
  Future<void> appendTurn(String jsonLine) => _append(turnsPath, jsonLine);

  @override
  Future<void> appendInsight(String jsonLine) =>
      _append(insightsPath, jsonLine);

  Future<void> _append(String path, String jsonLine) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    await file.writeAsString(
      '$jsonLine\n',
      mode: FileMode.append,
      flush: true,
    );
  }
}
