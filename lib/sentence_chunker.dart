// lib/sentence_chunker.dart

/// Accumulates streamed text deltas and hands back complete sentences as soon
/// as they finish, so speech can begin before the whole reply has generated.
///
/// A sentence ends at `.`/`!`/`?` **only when the next character is
/// whitespace** — this both waits for more input when a boundary char is the
/// last thing seen so far, and avoids splitting inside numbers like `3.5` or
/// the robot's own written name. The trailing partial sentence is returned by
/// [flush] when the stream ends.
class SentenceChunker {
  final StringBuffer _buffer = StringBuffer();

  List<String> add(String delta) {
    _buffer.write(delta);
    final text = _buffer.toString();
    final out = <String>[];
    var start = 0;
    for (var i = 0; i < text.length; i++) {
      final c = text[i];
      if ((c == '.' || c == '!' || c == '?') &&
          i + 1 < text.length &&
          _isWhitespace(text[i + 1])) {
        final sentence = text.substring(start, i + 1).trim();
        if (sentence.isNotEmpty) out.add(sentence);
        start = i + 1;
      }
    }
    final remainder = text.substring(start);
    _buffer
      ..clear()
      ..write(remainder);
    return out;
  }

  String? flush() {
    final remainder = _buffer.toString().trim();
    _buffer.clear();
    return remainder.isEmpty ? null : remainder;
  }

  bool _isWhitespace(String c) =>
      c == ' ' || c == '\n' || c == '\t' || c == '\r';
}
