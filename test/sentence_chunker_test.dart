// test/sentence_chunker_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/sentence_chunker.dart';

void main() {
  group('SentenceChunker', () {
    test('emits a sentence when a boundary is followed by whitespace', () {
      final c = SentenceChunker();
      expect(c.add('Hello there. How'), ['Hello there.']);
    });

    test('buffers the remainder until the next boundary', () {
      final c = SentenceChunker();
      c.add('Hello there. How');
      expect(c.add(' are you? Yes '), ['How are you?']);
    });

    test('splits multiple sentences within one delta', () {
      final c = SentenceChunker();
      expect(c.add('One. Two. Three'), ['One.', 'Two.']);
    });

    test('flush returns the trailing partial sentence', () {
      final c = SentenceChunker();
      c.add('All done');
      expect(c.flush(), 'All done');
    });

    test('flush returns null when nothing is buffered', () {
      final c = SentenceChunker();
      c.add('Done. ');
      expect(c.flush(), isNull);
    });

    test('does not split the robot name 6-7', () {
      final c = SentenceChunker();
      expect(c.add('I am 6-7! Cool. '), ['I am 6-7!', 'Cool.']);
    });

    test('does not split a decimal number', () {
      final c = SentenceChunker();
      expect(c.add('It is 3.5 degrees. Ok '), ['It is 3.5 degrees.']);
    });
  });
}
