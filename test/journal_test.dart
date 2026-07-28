import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/agent.dart';
import 'package:robot67/journal.dart';

class FakeJournalSink implements JournalSink {
  final List<String> turns = [];
  final List<String> insights = [];

  /// All lines this sink has ever seen, for the "no transcript ever reaches
  /// the sink" assertion.
  List<String> get all => [...turns, ...insights];

  @override
  Future<void> appendTurn(String jsonLine) async => turns.add(jsonLine);

  @override
  Future<void> appendInsight(String jsonLine) async => insights.add(jsonLine);
}

class ThrowingJournalSink implements JournalSink {
  @override
  Future<void> appendTurn(String jsonLine) async => throw Exception('disk full');

  @override
  Future<void> appendInsight(String jsonLine) async =>
      throw Exception('disk full');
}

/// Returns a fixed text reply and records what it was asked.
class FakeLlm implements LlmClient {
  FakeLlm(this.reply);
  final String reply;
  final List<String> systemPrompts = [];
  final List<List<ChatMessage>> histories = [];
  final List<List<ToolDef>> toolsSeen = [];
  int calls = 0;

  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    calls++;
    systemPrompts.add(systemPrompt);
    histories.add(history);
    toolsSeen.add(tools);
    return TextReply(reply);
  }
}

/// Helper: drive [journal] through [n] turns with distinct transcripts.
Future<void> pumpTurns(Journal journal, int n, {int startIndex = 0}) async {
  for (var k = 0; k < n; k++) {
    await journal.recordTurn(
      index: startIndex + k,
      transcript: 'why is the sky blue number $k',
      reply: 'because of scattering number $k',
      trigger: 'tap',
      sttMs: 100,
      agentMs: 200,
      ttsMs: 300,
      outcome: 'ok',
    );
  }
}

void main() {
  group('sanitizeInsightLine', () {
    test('passes an ordinary pattern line through unchanged', () {
      expect(
        sanitizeInsightLine('four science questions, two about sharks'),
        'four science questions, two about sharks',
      );
    });

    test('strips straight and curly quote characters', () {
      // Straight double quotes
      expect(
        sanitizeInsightLine('asked "why is the sky blue" twice'),
        'asked why is the sky blue twice',
      );
      // Curly double quotes (U+201C U+201D)
      expect(
        sanitizeInsightLine('\u201cdeep sea\u201d came up in three turns'),
        'deep sea came up in three turns',
      );
      // Straight single quotes
      expect(
        sanitizeInsightLine("used the word 'gigantic' a lot"),
        'used the word gigantic a lot',
      );
      // Curly single quotes (U+2018 U+2019)
      expect(
        sanitizeInsightLine('\u2018gigantic\u2019 in speech'),
        'gigantic in speech',
      );
    });

    test('rejects a line longer than the cap, measured after stripping', () {
      final long = 'x' * (kMaxInsightLineChars + 1);
      expect(sanitizeInsightLine(long), isNull);
    });

    test('accepts a line exactly at the cap', () {
      final atCap = 'x' * kMaxInsightLineChars;
      expect(sanitizeInsightLine(atCap), atCap);
    });

    test('measures length after stripping, not before', () {
      // 120 real chars plus 4 quotes = 124 raw, 120 stripped -> accepted.
      final padded = '""${'x' * kMaxInsightLineChars}""';
      expect(sanitizeInsightLine(padded), 'x' * kMaxInsightLineChars);
    });

    test('rejects a line that is empty or only whitespace/quotes', () {
      expect(sanitizeInsightLine(''), isNull);
      expect(sanitizeInsightLine('   '), isNull);
      expect(sanitizeInsightLine('""'), isNull);
    });

    test('trims surrounding whitespace', () {
      expect(sanitizeInsightLine('  two follow-ups  '), 'two follow-ups');
    });
  });

  group('row encoders', () {
    final at = DateTime.utc(2026, 7, 27, 14, 3, 12);

    test('encodeTurnRow emits the documented turn shape', () {
      final row = jsonDecode(encodeTurnRow(
        at: at,
        index: 42,
        trigger: 'tap',
        sttMs: 1800,
        agentMs: 900,
        ttsMs: 300,
        tool: 'play_music',
        outcome: 'ok',
        charsIn: 34,
        charsOut: 128,
        repeat: false,
      )) as Map<String, dynamic>;

      expect(row, {
        't': '2026-07-27T14:03:12Z',
        'i': 42,
        'trigger': 'tap',
        'stt_ms': 1800,
        'agent_ms': 900,
        'tts_ms': 300,
        'tool': 'play_music',
        'outcome': 'ok',
        'chars_in': 34,
        'chars_out': 128,
        'repeat': false,
      });
    });

    test('encodeTurnRow carries a null tool through as null', () {
      final row = jsonDecode(encodeTurnRow(
        at: at,
        index: 1,
        trigger: 'wake',
        sttMs: 0,
        agentMs: 0,
        ttsMs: 0,
        tool: null,
        outcome: 'error',
        charsIn: 0,
        charsOut: 0,
        repeat: true,
      )) as Map<String, dynamic>;

      expect(row['tool'], isNull);
      expect(row['trigger'], 'wake');
      expect(row['outcome'], 'error');
      expect(row['repeat'], isTrue);
    });

    test('encodeTurnRow normalises a local timestamp to UTC seconds', () {
      final local = DateTime.utc(2026, 7, 27, 14, 3, 12, 456).toLocal();
      final row = jsonDecode(encodeTurnRow(
        at: local,
        index: 1,
        trigger: 'tap',
        sttMs: 0,
        agentMs: 0,
        ttsMs: 0,
        outcome: 'ok',
        charsIn: 0,
        charsOut: 0,
        repeat: false,
      )) as Map<String, dynamic>;

      expect(row['t'], '2026-07-27T14:03:12Z');
    });

    test('encodeBargeInRow emits the correlated marker shape', () {
      final row = jsonDecode(encodeBargeInRow(at: at, index: 42))
          as Map<String, dynamic>;
      expect(row, {'t': '2026-07-27T14:03:12Z', 'i': 42, 'event': 'barge_in'});
    });

    test('encodeInsightRow emits the documented insight shape', () {
      final row = jsonDecode(encodeInsightRow(
        at: at,
        from: 40,
        to: 49,
        lines: ['four science questions', 'one five-turn chain'],
      )) as Map<String, dynamic>;

      expect(row, {
        't': '2026-07-27T14:03:12Z',
        'from': 40,
        'to': 49,
        'lines': ['four science questions', 'one five-turn chain'],
      });
    });

    test('every encoder emits exactly one line with no embedded newline', () {
      expect(encodeTurnRow(
        at: at, index: 1, trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0,
        outcome: 'ok', charsIn: 0, charsOut: 0, repeat: false,
      ), isNot(contains('\n')));
      expect(encodeBargeInRow(at: at, index: 1), isNot(contains('\n')));
      expect(
        encodeInsightRow(at: at, from: 0, to: 9, lines: ['a', 'b']),
        isNot(contains('\n')),
      );
    });
  });

  group('kRollupPrompt', () {
    test('carries the redaction rules the digest depends on', () {
      expect(kRollupPrompt, contains('Never quote the child'));
      expect(kRollupPrompt, contains('Never include names'));
      expect(kRollupPrompt, contains('Do not invent'));
    });
  });

  group('Journal.recordTurn', () {
    test('appends exactly one correctly-shaped row per turn', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a line'),
        turnsPerRollup: 100, // never fires in this group
      );

      await journal.recordTurn(
        index: 7,
        transcript: 'tell me about sharks',
        reply: 'sharks are fish!',
        trigger: 'wake',
        sttMs: 1800,
        agentMs: 900,
        ttsMs: 300,
        tool: 'play_music',
        outcome: 'ok',
      );

      expect(sink.turns, hasLength(1));
      final row = jsonDecode(sink.turns.single) as Map<String, dynamic>;
      expect(row['i'], 7);
      expect(row['trigger'], 'wake');
      expect(row['stt_ms'], 1800);
      expect(row['agent_ms'], 900);
      expect(row['tts_ms'], 300);
      expect(row['tool'], 'play_music');
      expect(row['outcome'], 'ok');
      expect(row['chars_in'], 'tell me about sharks'.length);
      expect(row['chars_out'], 'sharks are fish!'.length);
      expect(row['repeat'], isFalse);
    });

    test('writes no transcript or reply text into the row', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await journal.recordTurn(
        index: 0,
        transcript: 'tell me about sharks',
        reply: 'sharks are fish',
        trigger: 'tap',
        sttMs: 0,
        agentMs: 0,
        ttsMs: 0,
        outcome: 'ok',
      );

      expect(sink.turns.single, isNot(contains('sharks')));
      expect(sink.turns.single, isNot(contains('tell me')));
    });

    test('flags repeat when the transcript matches the previous turn', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      for (var i = 0; i < 2; i++) {
        await journal.recordTurn(
          index: i,
          transcript: 'What is a shark?',
          reply: 'a fish',
          trigger: 'tap',
          sttMs: 0,
          agentMs: 0,
          ttsMs: 0,
          outcome: 'ok',
        );
      }

      final first = jsonDecode(sink.turns[0]) as Map<String, dynamic>;
      final second = jsonDecode(sink.turns[1]) as Map<String, dynamic>;
      expect(first['repeat'], isFalse);
      expect(second['repeat'], isTrue);
    });

    test('repeat detection ignores case and surrounding whitespace', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await journal.recordTurn(
        index: 0, transcript: 'What is a shark?', reply: 'r',
        trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0, outcome: 'ok',
      );
      await journal.recordTurn(
        index: 1, transcript: '  what is a SHARK?  ', reply: 'r',
        trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0, outcome: 'ok',
      );

      expect((jsonDecode(sink.turns[1]) as Map)['repeat'], isTrue);
    });

    test('a different transcript clears the repeat flag again', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await journal.recordTurn(
        index: 0, transcript: 'same', reply: 'r',
        trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0, outcome: 'ok',
      );
      await journal.recordTurn(
        index: 1, transcript: 'same', reply: 'r',
        trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0, outcome: 'ok',
      );
      await journal.recordTurn(
        index: 2, transcript: 'different now', reply: 'r',
        trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0, outcome: 'ok',
      );

      expect((jsonDecode(sink.turns[2]) as Map)['repeat'], isFalse);
    });

    test('a sink that throws does not propagate out of recordTurn', () async {
      final journal = Journal(
        sink: ThrowingJournalSink(),
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await expectLater(
        journal.recordTurn(
          index: 0, transcript: 't', reply: 'r',
          trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0, outcome: 'ok',
        ),
        completes,
      );
    });

    test('a failed metadata write still buffers the turn for rollup', () async {
      final journal = Journal(
        sink: ThrowingJournalSink(),
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await pumpTurns(journal, 3);

      expect(journal.bufferedTurns, 3);
    });
  });

  group('Journal.recordBargeIn', () {
    test('appends a correlated row carrying the same turn index', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await journal.recordTurn(
        index: 42, transcript: 't', reply: 'r',
        trigger: 'tap', sttMs: 0, agentMs: 0, ttsMs: 0, outcome: 'ok',
      );
      await journal.recordBargeIn(42);

      expect(sink.turns, hasLength(2));
      final marker = jsonDecode(sink.turns[1]) as Map<String, dynamic>;
      expect(marker['i'], 42);
      expect(marker['event'], 'barge_in');
    });

    test('does not propagate a sink failure', () async {
      final journal = Journal(
        sink: ThrowingJournalSink(),
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await expectLater(journal.recordBargeIn(1), completes);
    });

    test('does not add anything to the rollup buffer', () async {
      final journal = Journal(
        sink: FakeJournalSink(),
        llm: FakeLlm('a line'),
        turnsPerRollup: 100,
      );

      await journal.recordBargeIn(1);

      expect(journal.bufferedTurns, 0);
    });
  });
}
