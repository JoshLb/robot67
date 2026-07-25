import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/stt_turn.dart';

void main() {
  group('SttTurnAccumulator', () {
    test('accumulates multiple final chunks across one turn instead of only keeping the first', () {
      final acc = SttTurnAccumulator();

      acc.addResult('tell me', isFinal: true);
      acc.addResult('a joke', isFinal: true);

      expect(acc.finish(), 'tell me a joke');
    });

    test('live transcript reflects finals so far plus the current partial', () {
      final acc = SttTurnAccumulator();

      acc.addResult('tell me', isFinal: true);
      final live = acc.addResult('a jo', isFinal: false);

      expect(live, 'tell me a jo');
    });

    test('includes a trailing partial in finish() if the session ends before it is finalized', () {
      final acc = SttTurnAccumulator();

      acc.addResult('tell me', isFinal: true);
      acc.addResult('a joke', isFinal: false);

      expect(acc.finish(), 'tell me a joke');
    });

    test('ignores empty final chunks', () {
      final acc = SttTurnAccumulator();

      acc.addResult('', isFinal: true);
      acc.addResult('hello', isFinal: true);

      expect(acc.finish(), 'hello');
    });

    test('reset clears accumulated state for the next turn', () {
      final acc = SttTurnAccumulator();
      acc.addResult('leftover from last turn', isFinal: true);

      acc.reset();

      expect(acc.finish(), '');
    });
  });
}
