import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/main.dart' hide main;
import 'package:robot67/spotify.dart';

void main() {
  group('spotifyConfirmation', () {
    test('play success with an artist', () {
      const result = SpotifyActionResult(
        success: true,
        trackName: 'Shake It Off',
        artistName: 'Taylor Swift',
      );
      expect(spotifyConfirmation('play', result), 'Playing Shake It Off by Taylor Swift!');
    });

    test('play success without an artist (playlist)', () {
      const result = SpotifyActionResult(success: true, trackName: 'Happy Hits');
      expect(spotifyConfirmation('play', result), 'Playing Happy Hits!');
    });

    test('play failure: not_found', () {
      const result = SpotifyActionResult(success: false, failureReason: 'not_found');
      expect(spotifyConfirmation('play', result), "I couldn't find that on Spotify.");
    });

    test('play failure: not_connected', () {
      const result = SpotifyActionResult(success: false, failureReason: 'not_connected');
      expect(spotifyConfirmation('play', result), "Spotify isn't hooked up right now.");
    });

    test('pause success', () {
      const result = SpotifyActionResult(success: true);
      expect(spotifyConfirmation('pause', result), 'Pausing the music!');
    });

    test('resume success', () {
      const result = SpotifyActionResult(success: true);
      expect(spotifyConfirmation('resume', result), 'Here we go again!');
    });

    test('skip success', () {
      const result = SpotifyActionResult(success: true);
      expect(spotifyConfirmation('skip', result), 'Skipping to the next song!');
    });

    test('control action failure: nothing_playing', () {
      const result = SpotifyActionResult(success: false, failureReason: 'nothing_playing');
      expect(spotifyConfirmation('pause', result), "There's no music playing right now.");
    });
  });
}
