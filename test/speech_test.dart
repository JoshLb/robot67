import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/speech.dart';

void main() {
  group('prepareForSpeech', () {
    test('strips a plain trailing emoji', () {
      expect(prepareForSpeech('Great job! 🎉'), 'Great job!');
    });

    test('strips a plain leading emoji', () {
      expect(prepareForSpeech('🦈 Sharks are amazing'), 'Sharks are amazing');
    });

    test('strips an emoji in the middle of a sentence without eating punctuation', () {
      expect(
        prepareForSpeech('Whoa, sharks are older than trees! 🦈 Isn\'t that wild?'),
        'Whoa, sharks are older than trees! Isn\'t that wild?',
      );
    });

    test('strips a combined/ZWJ emoji sequence (family emoji) leaving no stray characters', () {
      // Family emoji: man + ZWJ + woman + ZWJ + girl
      const family = '\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}';
      expect(prepareForSpeech('Just like your family $family is special'),
          'Just like your family is special');
    });

    test('strips multiple emoji in a row without leaving multiple spaces', () {
      expect(prepareForSpeech('So cool! 🎉🎊🥳 Right?'), 'So cool! Right?');
    });

    test('keeps the existing 6-7 pronunciation fix', () {
      expect(prepareForSpeech("Hi, I'm 6-7!"), "Hi, I'm 6 7!");
    });

    test('combines emoji stripping and the 6-7 fix in one string', () {
      expect(prepareForSpeech("I'm 6-7! 🤖"), "I'm 6 7!");
    });

    test('returns text unchanged when there is nothing to strip', () {
      expect(prepareForSpeech('Nothing unusual here.'), 'Nothing unusual here.');
    });
  });
}
