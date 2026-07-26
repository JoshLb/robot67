import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:robot67/spotify.dart';

class _FakeRemote implements SpotifyRemote {
  _FakeRemote({
    this.token = 'tok',
    this.connectSucceeds = true,
    this.throwOnAction = false,
  });

  final String token;
  final bool connectSucceeds;
  bool throwOnAction;

  int getAccessTokenCalls = 0;
  int connectCalls = 0;
  String? lastPlayedUri;
  bool paused = false;
  bool resumed = false;
  bool skipped = false;

  @override
  Future<String> getAccessToken() async {
    getAccessTokenCalls++;
    return token;
  }

  @override
  Future<bool> connect(String accessToken) async {
    connectCalls++;
    return connectSucceeds;
  }

  @override
  Future<void> play(String uri) async {
    if (throwOnAction) throw PlatformException(code: 'err');
    lastPlayedUri = uri;
  }

  @override
  Future<void> pause() async {
    if (throwOnAction) throw PlatformException(code: 'err');
    paused = true;
  }

  @override
  Future<void> resume() async {
    if (throwOnAction) throw PlatformException(code: 'err');
    resumed = true;
  }

  @override
  Future<void> skipNext() async {
    if (throwOnAction) throw PlatformException(code: 'err');
    skipped = true;
  }
}

http.Client _mockSearch(Map<String, dynamic> responseBody, {int status = 200}) {
  return MockClient((request) async => http.Response(jsonEncode(responseBody), status));
}

/// Returns 401 on the first call and 200 with [responseBody] on every call
/// after that — used to exercise the expired-token reconnect-and-retry path.
http.Client _mockSearchExpiredThenOk(Map<String, dynamic> responseBody) {
  var callCount = 0;
  return MockClient((request) async {
    callCount++;
    if (callCount == 1) {
      return http.Response('{}', 401);
    }
    return http.Response(jsonEncode(responseBody), 200);
  });
}

void main() {
  group('SpotifyController.play', () {
    test('resolves a track match, filters explicit results, and plays it', () async {
      final remote = _FakeRemote();
      final mockClient = _mockSearch({
        'tracks': {
          'items': [
            {
              'name': 'Explicit Song',
              'uri': 'spotify:track:explicit',
              'explicit': true,
              'artists': [
                {'name': 'Some Artist'},
              ],
            },
            {
              'name': 'Shake It Off',
              'uri': 'spotify:track:clean',
              'explicit': false,
              'artists': [
                {'name': 'Taylor Swift'},
              ],
            },
          ],
        },
      });
      final controller = SpotifyController(remote: remote, httpClient: mockClient);

      final result = await controller.play(query: 'Taylor Swift');

      expect(result.success, isTrue);
      expect(result.trackName, 'Shake It Off');
      expect(result.artistName, 'Taylor Swift');
      expect(remote.lastPlayedUri, 'spotify:track:clean');
    });

    test('returns not_found when every match is explicit', () async {
      final remote = _FakeRemote();
      final mockClient = _mockSearch({
        'tracks': {
          'items': [
            {
              'name': 'Explicit Song',
              'uri': 'spotify:track:explicit',
              'explicit': true,
              'artists': [
                {'name': 'Some Artist'},
              ],
            },
          ],
        },
      });
      final controller = SpotifyController(remote: remote, httpClient: mockClient);

      final result = await controller.play(query: 'anything');

      expect(result.success, isFalse);
      expect(result.failureReason, 'not_found');
      expect(remote.lastPlayedUri, isNull);
    });

    test('returns not_found when search has no items', () async {
      final remote = _FakeRemote();
      final mockClient = _mockSearch({
        'tracks': {'items': []},
      });
      final controller = SpotifyController(remote: remote, httpClient: mockClient);

      final result = await controller.play(query: 'nothing matches this');

      expect(result.success, isFalse);
      expect(result.failureReason, 'not_found');
    });

    test('does not require an explicit flag for playlist matches', () async {
      final remote = _FakeRemote();
      final mockClient = _mockSearch({
        'playlists': {
          'items': [
            {'name': 'Happy Hits', 'uri': 'spotify:playlist:happy'},
          ],
        },
      });
      final controller = SpotifyController(remote: remote, httpClient: mockClient);

      final result = await controller.play(query: 'upbeat music', type: 'playlist');

      expect(result.success, isTrue);
      expect(result.trackName, 'Happy Hits');
      expect(result.artistName, isNull);
      expect(remote.lastPlayedUri, 'spotify:playlist:happy');
    });

    test('returns not_connected when the remote fails to connect', () async {
      final remote = _FakeRemote(connectSucceeds: false);
      final mockClient = _mockSearch({});
      final controller = SpotifyController(remote: remote, httpClient: mockClient);

      final result = await controller.play(query: 'anything');

      expect(result.success, isFalse);
      expect(result.failureReason, 'not_connected');
    });

    test('reuses the connection on a second call instead of reconnecting', () async {
      final remote = _FakeRemote();
      final mockClient = _mockSearch({
        'tracks': {
          'items': [
            {
              'name': 'Song',
              'uri': 'spotify:track:1',
              'explicit': false,
              'artists': [
                {'name': 'Artist'},
              ],
            },
          ],
        },
      });
      final controller = SpotifyController(remote: remote, httpClient: mockClient);

      await controller.play(query: 'a');
      await controller.play(query: 'b');

      expect(remote.getAccessTokenCalls, 1);
      expect(remote.connectCalls, 1);
    });

    test('reconnects and retries once when the token has expired (401)', () async {
      final remote = _FakeRemote();
      final mockClient = _mockSearchExpiredThenOk({
        'tracks': {
          'items': [
            {
              'name': 'Shake It Off',
              'uri': 'spotify:track:clean',
              'explicit': false,
              'artists': [
                {'name': 'Taylor Swift'},
              ],
            },
          ],
        },
      });
      final controller = SpotifyController(remote: remote, httpClient: mockClient);

      final result = await controller.play(query: 'Taylor Swift');

      expect(result.success, isTrue);
      expect(result.trackName, 'Shake It Off');
      expect(result.artistName, 'Taylor Swift');
      expect(remote.lastPlayedUri, 'spotify:track:clean');
      // The initial connect happens once, then the 401 forces exactly one
      // reconnect (a second getAccessToken/connect pair) before the retry.
      expect(remote.getAccessTokenCalls, 2);
      expect(remote.connectCalls, 2);
    });
  });

  group('SpotifyController control actions', () {
    test('pause calls through to the remote on success', () async {
      final remote = _FakeRemote();
      final controller = SpotifyController(remote: remote, httpClient: _mockSearch({}));

      final result = await controller.pause();

      expect(result.success, isTrue);
      expect(remote.paused, isTrue);
    });

    test('resume calls through to the remote on success', () async {
      final remote = _FakeRemote();
      final controller = SpotifyController(remote: remote, httpClient: _mockSearch({}));

      final result = await controller.resume();

      expect(result.success, isTrue);
      expect(remote.resumed, isTrue);
    });

    test('skip calls through to the remote on success', () async {
      final remote = _FakeRemote();
      final controller = SpotifyController(remote: remote, httpClient: _mockSearch({}));

      final result = await controller.skip();

      expect(result.success, isTrue);
      expect(remote.skipped, isTrue);
    });

    test('a control action reports nothing_playing when the remote throws', () async {
      final remote = _FakeRemote(throwOnAction: true);
      final controller = SpotifyController(remote: remote, httpClient: _mockSearch({}));

      final result = await controller.pause();

      expect(result.success, isFalse);
      expect(result.failureReason, 'nothing_playing');
    });

    test('nothing_playing does not drop the connection for the next action', () async {
      final remote = _FakeRemote(throwOnAction: true);
      final controller = SpotifyController(remote: remote, httpClient: _mockSearch({}));

      final failed = await controller.pause();
      expect(failed.failureReason, 'nothing_playing');
      expect(remote.getAccessTokenCalls, 1);
      expect(remote.connectCalls, 1);

      remote.throwOnAction = false;
      final result = await controller.resume();

      expect(result.success, isTrue);
      // The connection established for the first (failed) action should
      // still be considered valid — no extra getAccessToken/connect calls.
      expect(remote.getAccessTokenCalls, 1);
      expect(remote.connectCalls, 1);
    });

    test('reports not_connected when the remote fails to connect', () async {
      final remote = _FakeRemote(connectSucceeds: false);
      final controller = SpotifyController(remote: remote, httpClient: _mockSearch({}));

      final result = await controller.skip();

      expect(result.success, isFalse);
      expect(result.failureReason, 'not_connected');
    });
  });
}
