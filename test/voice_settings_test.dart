// test/voice_settings_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/voice_settings.dart';

void main() {
  group('voice_settings', () {
    test('encode then decode round-trips name and locale', () {
      final raw = encodeVoice('en-us-x-iol-local', 'en-US');
      final decoded = decodeVoice(raw);
      expect(decoded, isNotNull);
      expect(decoded!.name, 'en-us-x-iol-local');
      expect(decoded.locale, 'en-US');
    });

    test('decode returns null for null input', () {
      expect(decodeVoice(null), isNull);
    });

    test('decode returns null for malformed json', () {
      expect(decodeVoice('not json'), isNull);
    });

    test('decode returns null when required keys are missing', () {
      expect(decodeVoice('{"name":"only-name"}'), isNull);
    });
  });
}
