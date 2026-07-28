import 'dart:convert';
import 'dart:io';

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

/// Fails [failTimes] calls, then succeeds.
class FlakyLlm implements LlmClient {
  FlakyLlm({required this.failTimes, this.reply = 'recovered line'});
  final int failTimes;
  final String reply;
  int calls = 0;

  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    calls++;
    if (calls <= failTimes) throw Exception('network down');
    return TextReply(reply);
  }
}

/// Returns a ToolCallReply, which the rollup must ignore.
class ToolCallingLlm implements LlmClient {
  int calls = 0;

  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    calls++;
    return ToolCallReply('play_music', {'query': 'x'});
  }
}

/// Records the maximum number of concurrently in-flight `ask` calls.
class ConcurrencyProbeLlm implements LlmClient {
  int inFlight = 0;
  int maxInFlight = 0;
  int calls = 0;

  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    calls++;
    inFlight++;
    maxInFlight = inFlight > maxInFlight ? inFlight : maxInFlight;
    // Yield across several microtask/event-loop turns so an unserialized
    // implementation would genuinely overlap here.
    await Future<void>.delayed(const Duration(milliseconds: 10));
    inFlight--;
    return TextReply('a pattern line');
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

  group('Journal rollup', () {
    test('does not fire before the Nth turn', () async {
      final llm = FakeLlm('a pattern line');
      final journal = Journal(
        sink: FakeJournalSink(),
        llm: llm,
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 9);
      await journal.rollupSettled;

      expect(llm.calls, 0);
      expect(journal.bufferedTurns, 9);
    });

    test('fires exactly once on the Nth turn', () async {
      final sink = FakeJournalSink();
      final llm = FakeLlm('a pattern line');
      final journal = Journal(sink: sink, llm: llm, turnsPerRollup: 10);

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(llm.calls, 1);
      expect(sink.insights, hasLength(1));
    });

    test('sends the pinned rollup prompt and no tools', () async {
      final llm = FakeLlm('a pattern line');
      final journal = Journal(
        sink: FakeJournalSink(),
        llm: llm,
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(llm.systemPrompts.single, kRollupPrompt);
      expect(llm.toolsSeen.single, isEmpty);
      expect(llm.histories.single, hasLength(1));
      expect(llm.histories.single.single.role, 'user');
    });

    test('writes an insight row spanning the batch index range', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a pattern line'),
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10, startIndex: 40);
      await journal.rollupSettled;

      final row = jsonDecode(sink.insights.single) as Map<String, dynamic>;
      expect(row['from'], 40);
      expect(row['to'], 49);
      expect(row['lines'], ['a pattern line']);
    });

    test('splits a multi-line reply into separate sanitized lines', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('four science questions\n"two about sharks"\n\nthird line'),
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      final row = jsonDecode(sink.insights.single) as Map<String, dynamic>;
      expect(row['lines'], [
        'four science questions',
        'two about sharks',
        'third line',
      ]);
    });

    test('drops over-long lines but keeps the good ones', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('good line\n${'x' * (kMaxInsightLineChars + 1)}\nalso good'),
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      final row = jsonDecode(sink.insights.single) as Map<String, dynamic>;
      expect(row['lines'], ['good line', 'also good']);
    });

    test('writes nothing when every line is rejected', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('${'x' * (kMaxInsightLineChars + 1)}\n""'),
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(sink.insights, isEmpty);
    });

    test('ignores a ToolCallReply without writing or crashing', () async {
      final sink = FakeJournalSink();
      final llm = ToolCallingLlm();
      final journal = Journal(sink: sink, llm: llm, turnsPerRollup: 10);

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(sink.insights, isEmpty);
      expect(journal.bufferedTurns, 0);
      expect(llm.calls, 1); // a ToolCallReply must not trigger a retry
    });

    test('the buffer is empty after a successful rollup', () async {
      final journal = Journal(
        sink: FakeJournalSink(),
        llm: FakeLlm('a pattern line'),
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(journal.bufferedTurns, 0);
    });

    test('THE PRIVACY GUARANTEE: the buffer is empty after a FAILED rollup',
        () async {
      final journal = Journal(
        sink: FakeJournalSink(),
        llm: FlakyLlm(failTimes: 99), // never succeeds
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(journal.bufferedTurns, 0);
    });

    test('retries a failed rollup exactly once, then gives up', () async {
      final sink = FakeJournalSink();
      final llm = FlakyLlm(failTimes: 99);
      final journal = Journal(sink: sink, llm: llm, turnsPerRollup: 10);

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(llm.calls, 2); // initial attempt + one retry
      expect(sink.insights, isEmpty);
    });

    test('a retry that succeeds writes the insight row', () async {
      final sink = FakeJournalSink();
      final llm = FlakyLlm(failTimes: 1);
      final journal = Journal(sink: sink, llm: llm, turnsPerRollup: 10);

      await pumpTurns(journal, 10);
      await journal.rollupSettled;

      expect(llm.calls, 2);
      expect(sink.insights, hasLength(1));
      final row = jsonDecode(sink.insights.single) as Map<String, dynamic>;
      expect(row['lines'], ['recovered line']);
    });

    test('a failed rollup does not re-send the dropped batch later', () async {
      final sink = FakeJournalSink();
      final llm = FlakyLlm(failTimes: 2); // first rollup fails both attempts
      final journal = Journal(sink: sink, llm: llm, turnsPerRollup: 10);

      await pumpTurns(journal, 10, startIndex: 0);
      await journal.rollupSettled;
      await pumpTurns(journal, 10, startIndex: 10);
      await journal.rollupSettled;

      // 2 failed calls for batch one, 1 successful for batch two.
      expect(llm.calls, 3);
      final row = jsonDecode(sink.insights.single) as Map<String, dynamic>;
      expect(row['from'], 10);
      expect(row['to'], 19);
    });

    test('two rollups in quick succession never overlap', () async {
      final llm = ConcurrencyProbeLlm();
      final journal = Journal(
        sink: FakeJournalSink(),
        llm: llm,
        turnsPerRollup: 2,
      );

      // Four turns back to back => two rollups fired in quick succession.
      await pumpTurns(journal, 4);
      await journal.rollupSettled;

      expect(llm.calls, 2);
      expect(llm.maxInFlight, 1);
    });

    test('a sink that throws on insight does not escape the rollup', () async {
      final journal = Journal(
        sink: ThrowingJournalSink(),
        llm: FakeLlm('a pattern line'),
        turnsPerRollup: 10,
      );

      await pumpTurns(journal, 10);

      await expectLater(journal.rollupSettled, completes);
      expect(journal.bufferedTurns, 0);
    });

    test('NO TRANSCRIPT TEXT EVER REACHES THE SINK', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a pattern line'),
        turnsPerRollup: 10,
      );

      for (var i = 0; i < 10; i++) {
        await journal.recordTurn(
          index: i,
          transcript: 'SECRETTRANSCRIPT$i about my school',
          reply: 'SECRETREPLY$i',
          trigger: 'tap',
          sttMs: 0,
          agentMs: 0,
          ttsMs: 0,
          outcome: 'ok',
        );
      }
      await journal.rollupSettled;

      expect(sink.all, isNotEmpty);
      for (final line in sink.all) {
        expect(line, isNot(contains('SECRETTRANSCRIPT')));
        expect(line, isNot(contains('SECRETREPLY')));
        expect(line, isNot(contains('school')));
      }
    });

    test('the buffer starts a fresh index range after a rollup', () async {
      final sink = FakeJournalSink();
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a pattern line'),
        turnsPerRollup: 5,
      );

      await pumpTurns(journal, 10, startIndex: 100);
      await journal.rollupSettled;

      expect(sink.insights, hasLength(2));
      final first = jsonDecode(sink.insights[0]) as Map<String, dynamic>;
      final second = jsonDecode(sink.insights[1]) as Map<String, dynamic>;
      expect([first['from'], first['to']], [100, 104]);
      expect([second['from'], second['to']], [105, 109]);
    });
  });

  group('FileJournalSink', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('journal_test');
    });

    tearDown(() async {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    test('writes turns and insights to separate files', () async {
      final sink = FileJournalSink(tmp);

      await sink.appendTurn('{"i":1}');
      await sink.appendInsight('{"from":0}');

      expect(File(sink.turnsPath).readAsStringSync(), '{"i":1}\n');
      expect(File(sink.insightsPath).readAsStringSync(), '{"from":0}\n');
    });

    test('file names are turns.jsonl and insights.jsonl', () async {
      final sink = FileJournalSink(tmp);
      expect(sink.turnsPath, endsWith('turns.jsonl'));
      expect(sink.insightsPath, endsWith('insights.jsonl'));
    });

    test('appends rather than overwriting', () async {
      final sink = FileJournalSink(tmp);

      await sink.appendTurn('{"i":1}');
      await sink.appendTurn('{"i":2}');
      await sink.appendTurn('{"i":3}');

      expect(
        File(sink.turnsPath).readAsLinesSync(),
        ['{"i":1}', '{"i":2}', '{"i":3}'],
      );
    });

    test('a fresh sink over an existing file keeps the earlier lines',
        () async {
      await FileJournalSink(tmp).appendTurn('{"i":1}');
      await FileJournalSink(tmp).appendTurn('{"i":2}');

      expect(File('${tmp.path}/turns.jsonl').readAsLinesSync(),
          ['{"i":1}', '{"i":2}']);
    });

    test('creates the directory if it does not exist yet', () async {
      final nested = Directory('${tmp.path}/nested/deeper');
      final sink = FileJournalSink(nested);

      await sink.appendTurn('{"i":1}');

      expect(File(sink.turnsPath).readAsStringSync(), '{"i":1}\n');
    });

    test('drives a real Journal end to end', () async {
      final sink = FileJournalSink(tmp);
      final journal = Journal(
        sink: sink,
        llm: FakeLlm('a pattern line'),
        turnsPerRollup: 2,
      );

      await pumpTurns(journal, 2);
      await journal.rollupSettled;

      expect(File(sink.turnsPath).readAsLinesSync(), hasLength(2));
      expect(File(sink.insightsPath).readAsLinesSync(), hasLength(1));
      expect(
        File(sink.turnsPath).readAsStringSync(),
        isNot(contains('why is the sky blue')),
      );
    });
  });
}
