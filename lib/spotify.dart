import 'dart:convert';
import 'package:flutter/services.dart' show PlatformException;
import 'package:http/http.dart' as http;
import 'package:spotify_sdk/spotify_sdk.dart';
import 'agent.dart';

// ── Tool definitions exposed to Agent67 ───────────────────────────────────────

const spotifyTools = [
  ToolDef(
    name: 'play_music',
    description:
        'Play a song, artist, or mood/genre playlist on Spotify. Call this '
        'whenever the kid asks to play or hear specific music.',
    parameters: {
      'type': 'object',
      'properties': {
        'query': {
          'type': 'string',
          'description':
              'What to search for, e.g. "Shake It Off" or "Taylor Swift" or '
              '"upbeat music"',
        },
        'type': {
          'type': 'string',
          'enum': ['track', 'playlist', 'artist'],
          'description':
              'track for a specific song or artist name, playlist for a '
              'mood/genre request',
        },
      },
      'required': ['query'],
    },
  ),
  ToolDef(
    name: 'control_playback',
    description: 'Pause, resume, or skip the currently playing Spotify music.',
    parameters: {
      'type': 'object',
      'properties': {
        'action': {
          'type': 'string',
          'enum': ['pause', 'resume', 'skip'],
        },
      },
      'required': ['action'],
    },
  ),
];

// ── Result of a Spotify action, for the caller to turn into spoken text ──────

class SpotifyActionResult {
  const SpotifyActionResult({
    required this.success,
    this.trackName,
    this.artistName,
    this.failureReason,
  });

  final bool success;
  final String? trackName;
  final String? artistName;
  // 'not_found' | 'not_connected' | 'no_premium' | 'network' | 'nothing_playing'
  final String? failureReason;
}

// ── SpotifyRemote — thin seam over the SpotifySdk platform channel ──────────

abstract class SpotifyRemote {
  Future<String> getAccessToken();
  Future<bool> connect(String accessToken);
  Future<void> play(String uri);
  Future<void> pause();
  Future<void> resume();
  Future<void> skipNext();
}

class SdkSpotifyRemote implements SpotifyRemote {
  SdkSpotifyRemote({required this.clientId, required this.redirectUrl});

  final String clientId;
  final String redirectUrl;

  @override
  Future<String> getAccessToken() => SpotifySdk.getAccessToken(
        clientId: clientId,
        redirectUrl: redirectUrl,
        scope: 'app-remote-control',
      );

  @override
  Future<bool> connect(String accessToken) => SpotifySdk.connectToSpotifyRemote(
        clientId: clientId,
        redirectUrl: redirectUrl,
        accessToken: accessToken,
      );

  @override
  Future<void> play(String uri) => SpotifySdk.play(spotifyUri: uri);

  @override
  Future<void> pause() => SpotifySdk.pause();

  @override
  Future<void> resume() => SpotifySdk.resume();

  @override
  Future<void> skipNext() => SpotifySdk.skipNext();
}

// ── SpotifyController — search + playback, Spotify's own domain logic ───────

class _SearchMatch {
  _SearchMatch({required this.uri, required this.name, this.artistName});
  final String uri;
  final String name;
  final String? artistName;
}

/// Signals that a search failed specifically because the access token had
/// expired (HTTP 401), as distinct from a genuine "no results" outcome.
class _TokenExpiredException implements Exception {}

class SpotifyController {
  SpotifyController({required SpotifyRemote remote, http.Client? httpClient})
      : _remote = remote,
        _http = httpClient ?? http.Client();

  final SpotifyRemote _remote;
  final http.Client _http;
  String? _token;
  bool _connected = false;

  Future<SpotifyActionResult> play({
    required String query,
    String type = 'track',
  }) async {
    try {
      final token = await _ensureConnected();
      if (token == null) {
        return const SpotifyActionResult(success: false, failureReason: 'not_connected');
      }
      _SearchMatch? match;
      try {
        match = await _search(token: token, query: query, type: type);
      } on _TokenExpiredException {
        // The cached token expired (Spotify tokens last ~1hr, and this app
        // runs all day). Force a reconnect and retry exactly once.
        final freshToken = await _reconnect();
        if (freshToken == null) {
          return const SpotifyActionResult(success: false, failureReason: 'not_connected');
        }
        try {
          match = await _search(token: freshToken, query: query, type: type);
        } on _TokenExpiredException {
          return const SpotifyActionResult(success: false, failureReason: 'not_found');
        }
      }
      if (match == null) {
        return const SpotifyActionResult(success: false, failureReason: 'not_found');
      }
      await _remote.play(match.uri);
      return SpotifyActionResult(
        success: true,
        trackName: match.name,
        artistName: match.artistName,
      );
    } on PlatformException {
      _connected = false;
      return const SpotifyActionResult(success: false, failureReason: 'no_premium');
    } catch (_) {
      return const SpotifyActionResult(success: false, failureReason: 'network');
    }
  }

  Future<SpotifyActionResult> pause() => _controlAction(_remote.pause);
  Future<SpotifyActionResult> resume() => _controlAction(_remote.resume);
  Future<SpotifyActionResult> skip() => _controlAction(_remote.skipNext);

  Future<SpotifyActionResult> _controlAction(Future<void> Function() action) async {
    try {
      final token = await _ensureConnected();
      if (token == null) {
        return const SpotifyActionResult(success: false, failureReason: 'not_connected');
      }
      await action();
      return const SpotifyActionResult(success: true);
    } on PlatformException {
      return const SpotifyActionResult(success: false, failureReason: 'nothing_playing');
    } catch (_) {
      return const SpotifyActionResult(success: false, failureReason: 'network');
    }
  }

  Future<String?> _ensureConnected() async {
    if (_connected && _token != null) return _token;
    try {
      final token = await _remote.getAccessToken();
      final connected = await _remote.connect(token);
      if (!connected) return null;
      _token = token;
      _connected = true;
      return token;
    } catch (_) {
      return null;
    }
  }

  /// Resets cached connection state and re-establishes it, so a fresh
  /// access token is obtained. Used when a search comes back 401 because
  /// the previously cached token has expired.
  Future<String?> _reconnect() {
    _token = null;
    _connected = false;
    return _ensureConnected();
  }

  Future<_SearchMatch?> _search({
    required String token,
    required String query,
    required String type,
  }) async {
    final res = await _http.get(
      Uri.https('api.spotify.com', '/v1/search', {
        'q': query,
        'type': type,
        'limit': '10',
      }),
      headers: {'Authorization': 'Bearer $token'},
    );
    if (res.statusCode == 401) throw _TokenExpiredException();
    if (res.statusCode != 200) return null;

    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final section = body['${type}s'] as Map<String, dynamic>?;
    final items = (section?['items'] as List?) ?? const [];

    for (final raw in items) {
      if (raw == null) continue; // Spotify can return null slots for unavailable items
      final item = raw as Map<String, dynamic>;
      // Only track objects carry an `explicit` flag — playlists/artists don't.
      if (type == 'track' && item['explicit'] == true) continue;

      final name = item['name'] as String?;
      final uri = item['uri'] as String?;
      if (name == null || uri == null) continue;

      String? artistName;
      if (type == 'track') {
        final artists = item['artists'] as List?;
        if (artists != null && artists.isNotEmpty) {
          artistName = (artists.first as Map<String, dynamic>)['name'] as String?;
        }
      }
      return _SearchMatch(uri: uri, name: name, artistName: artistName);
    }
    return null;
  }
}
