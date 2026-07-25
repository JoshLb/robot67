/// Accumulates speech-to-text results across a single listening turn.
///
/// Some platform STT backends (e.g. the Windows plugin, which marks every
/// SAPI phrase-level recognition as `finalResult: true`) mark "final"
/// mid-sentence, at every natural pause — not just when the whole turn is
/// over. Treating the first final chunk as "the user is done talking" cuts
/// the turn off after a second or so. This instead joins every chunk seen
/// during the turn and only hands back the transcript when the caller
/// decides the turn itself has ended (the STT engine's own pauseFor/
/// listenFor session timeout), not when any single chunk's final flag says so.
class SttTurnAccumulator {
  final List<String> _finalChunks = [];
  String _partial = '';

  /// Feed one `onResult` callback into the accumulator. Returns the
  /// transcript to show live in the UI (accumulated finals + current partial).
  String addResult(String recognizedWords, {required bool isFinal}) {
    if (isFinal) {
      if (recognizedWords.isNotEmpty) _finalChunks.add(recognizedWords);
      _partial = '';
    } else {
      _partial = recognizedWords;
    }
    return liveTranscript;
  }

  String get liveTranscript =>
      [..._finalChunks, if (_partial.isNotEmpty) _partial].join(' ').trim();

  /// Call when the STT session itself has ended. Returns the full
  /// accumulated transcript for the turn, including any trailing partial
  /// that never got marked final before the session closed.
  String finish() => liveTranscript;

  void reset() {
    _finalChunks.clear();
    _partial = '';
  }
}
