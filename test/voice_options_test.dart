import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/voice_options.dart';

void main() {
  group('classifyVoices', () {
    test('sorts local voices before network voices', () {
      final result = classifyVoices([
        {'name': 'en-us-x-sfg-network', 'locale': 'en-US'},
        {'name': 'en-us-x-iol-local', 'locale': 'en-US'},
      ]);
      expect(result.map((v) => v.name).toList(),
          ['en-us-x-iol-local', 'en-us-x-sfg-network']);
      expect(result.first.isNetwork, isFalse);
      expect(result.last.isNetwork, isTrue);
    });

    test('detects network from an explicit flag key when present', () {
      final result = classifyVoices([
        {'name': 'voiceA', 'locale': 'en-GB', 'network_required': 'true'},
      ]);
      expect(result.single.isNetwork, isTrue);
    });

    test('falls back to the name heuristic when no flag is present', () {
      final result = classifyVoices([
        {'name': 'en-gb-x-gba-local', 'locale': 'en-GB'},
      ]);
      expect(result.single.isNetwork, isFalse);
    });

    test('reads locale from the language key when locale is absent', () {
      final result = classifyVoices([
        {'name': 'voiceA', 'language': 'en-AU'},
      ]);
      expect(result.single.locale, 'en-AU');
    });

    test('sorts by name within the same network group', () {
      final result = classifyVoices([
        {'name': 'zeta-local', 'locale': 'en-US'},
        {'name': 'alpha-local', 'locale': 'en-US'},
      ]);
      expect(result.map((v) => v.name).toList(), ['alpha-local', 'zeta-local']);
    });
  });
}
