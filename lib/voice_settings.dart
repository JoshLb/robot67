import 'dart:convert';

/// SharedPreferences keys for the persisted TTS voice settings.
const String kVoicePrefKey = 'tts_voice';
const String kRatePrefKey = 'tts_rate';
const String kPitchPrefKey = 'tts_pitch';

/// Serializes a selected voice (name + locale) for storage.
String encodeVoice(String name, String locale) =>
    jsonEncode({'name': name, 'locale': locale});

/// Parses a stored voice string back into name + locale, or null if the value
/// is absent or malformed (e.g. an old/corrupt pref, or a key that changed).
({String name, String locale})? decodeVoice(String? raw) {
  if (raw == null) return null;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return null;
    final name = decoded['name'];
    final locale = decoded['locale'];
    if (name is! String || locale is! String) return null;
    return (name: name, locale: locale);
  } catch (_) {
    return null;
  }
}
