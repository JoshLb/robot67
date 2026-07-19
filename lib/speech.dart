final RegExp _emojiPattern = RegExp(
  r'[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}\u{1F1E6}-\u{1F1FF}\u{2190}-\u{21FF}\u{2300}-\u{23FF}\u{FE0F}\u{200D}]',
  unicode: true,
);

/// Prepares model output for TTS: strips emoji (common Unicode ranges plus
/// the variation selector and zero-width joiner used to build combined
/// emoji like family/skin-tone sequences), fixes "6-7" to be spoken as two
/// digits, and collapses any whitespace left behind by removed characters.
String prepareForSpeech(String text) {
  final withoutEmoji = text.replaceAll(_emojiPattern, '');
  final numberFixed = withoutEmoji.replaceAll('6-7', '6 7');
  return numberFixed.replaceAll(RegExp(r' {2,}'), ' ').trim();
}
