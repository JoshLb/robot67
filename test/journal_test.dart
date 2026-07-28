import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/journal.dart';

void main() {
  group('sanitizeInsightLine', () {
    test('passes an ordinary pattern line through unchanged', () {
      expect(
        sanitizeInsightLine('four science questions, two about sharks'),
        'four science questions, two about sharks',
      );
    });

    test('strips straight and curly quote characters', () {
      expect(
        sanitizeInsightLine('asked "why is the sky blue" twice'),
        'asked why is the sky blue twice',
      );
      expect(
        sanitizeInsightLine('"deep sea" came up in three turns'),
        'deep sea came up in three turns',
      );
      expect(
        sanitizeInsightLine("used the word 'gigantic' a lot"),
        'used the word gigantic a lot',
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
}
