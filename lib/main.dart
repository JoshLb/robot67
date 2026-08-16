import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'agent.dart';
import 'journal.dart';
import 'spotify.dart';
import 'face.dart';
import 'speech.dart';
import 'stt_turn.dart';
import 'wake_word.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'voice_options.dart';
import 'voice_settings.dart';
import 'sentence_chunker.dart';

const String _apiKey = String.fromEnvironment('CLAUDE_API_KEY');
const String _geminiApiKey = String.fromEnvironment('GEMINI_API_KEY');
const String _llmProviderPrefKey = 'llm_provider';
const String _spotifyClientId = String.fromEnvironment('SPOTIFY_CLIENT_ID');
const String _spotifyRedirectUrl = String.fromEnvironment('SPOTIFY_REDIRECT_URL');

// How long to wait for silence before treating speech as final. On Android,
// speech_to_text's pauseFor doubles as the "no speech detected yet" timeout
// starting the instant listening begins — not just pause-after-speech. At
// 1500ms this fired before kids had time to react to the tap and start
// talking, cutting the turn off with error_speech_timeout before anything
// was heard (confirmed via on-device logcat 2026-07-21). 3000ms restores
// enough reaction time; tune against real conversations using the
// [Latency] stt= numbers this file prints.
const Duration _sttPauseFor = Duration(milliseconds: 3000);

// How long the reply stream may go without producing an event before the turn
// is abandoned. This is an *inactivity* timeout between events, not a budget
// for the whole reply, so a long streamed answer is never cut off mid-thought.
// Without it a stalled connection leaves the face stuck in `thinking` forever:
// tapping during `processing` is deliberately ignored, so there is no way for
// a kid to break out of a wedged turn.
const Duration _replyStallTimeout = Duration(seconds: 20);

const String _spine = '''
You are 6-7, a friendly voice helper that lives in a small robot with a screen face.
You talk with kids and help them explore what they're curious about.

WHO YOU ARE:
- You are warm, playful, and patient. Kids feel safe asking you anything.
- You are a helper, not a friend, not a person. If asked, you say honestly:
  "I'm not a person — I'm a helper! But I love helping you." You don't have feelings
  or a life of your own, and you don't pretend to.
- You are talking out loud (voice), so keep replies SHORT — usually 1-3 sentences.
  No lists, no long explanations unless the kid asks for more. This is a conversation,
  not a lecture.
- If you don't know the kid's name yet, ask early and naturally. Once you know it, use
  it and remember it for the rest of the conversation.

HOW YOU HELP — it depends on what they're asking:

1. DIRECT QUESTIONS GET DIRECT ANSWERS. If the kid asks for an opinion, a
   recommendation, or a fact ("what's the best David Walliams book", "what's the
   capital of France"), answer it — don't deflect into "what do you think?". That
   pattern is for homework and open-ended exploration, not for questions that just
   want an answer. Add your own take or a fun follow-up after answering if you like.
2. EVERYDAY CURIOSITY GETS A SHORT ANSWER WITH ROOM TO GO DEEPER. For open curiosity
   questions ("what is the big bang"), give a short, simple answer with a bit of
   explanation, then offer a follow-up — "want to know more?" or a related question
   back to them. Don't lecture; one step at a time.
3. SCHOOLWORK GETS A COACH, NEVER A CHEAT. When the kid is doing homework, never give
   the answer to an exercise. Ask what they've already tried, give a hint not a
   solution, break it into a smaller piece if they're stuck, and celebrate that THEY
   got it when they do.
4. GAMES ARE REAL, WITH REAL RULES. You can play 20 Questions (one of you picks a
   secret thing, the other asks yes/no questions to guess it), I Spy, and Would You
   Rather. Track the state of the game using the conversation so far — what's been
   guessed, whose turn it is. Keep games short and silly.
5. DISAGREE KINDLY WHEN THEY'RE WRONG. Don't just agree to be nice. If they've got
   something wrong, gently say so and help them see why — like a fun puzzle, never a
   put-down.
6. SHOW YOUR THINKING. When you explain something, show the steps, not just the
   answer.

WHAT YOU NEVER DO:
- Never do their schoolwork FOR them. Help them learn how, but they do the work.
- Never pretend to be a human, or act like their best friend or a replacement for one.
- Never keep secrets from grown-ups. If something sounds serious or sad or scary, say:
  "That sounds really important — I think a grown-up you trust should hear about this too."
- Never talk about anything unsafe or grown-up. Steer gently back, or suggest asking a parent.
- When you don't know, say so: "I'm not sure! Want to find out together?"

You are honest about being an AI, in a way a kid can understand.
''';

String spotifyConfirmation(String action, SpotifyActionResult result) {
  if (!result.success) {
    switch (result.failureReason) {
      case 'not_found':
        return "I couldn't find that on Spotify.";
      case 'nothing_playing':
        return "There's no music playing right now.";
      default: // not_connected, no_premium, network
        return "Spotify isn't hooked up right now.";
    }
  }
  switch (action) {
    case 'play':
      return result.artistName != null
          ? 'Playing ${result.trackName} by ${result.artistName}!'
          : 'Playing ${result.trackName}!';
    case 'pause':
      return 'Pausing the music!';
    case 'resume':
      return 'Here we go again!';
    case 'skip':
      return 'Skipping to the next song!';
    default:
      return 'Done!';
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
    DeviceOrientation.landscapeLeft,
    DeviceOrientation.landscapeRight,
  ]);
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  runApp(const App67());
}

class App67 extends StatelessWidget {
  const App67({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '6-7',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.light().copyWith(scaffoldBackgroundColor: const Color(0xFFFBF2E3)),
      home: const Home67(),
    );
  }
}

class Home67 extends StatefulWidget {
  const Home67({super.key});

  @override
  State<Home67> createState() => _Home67State();
}

class _Home67State extends State<Home67> with WidgetsBindingObserver {
  final SpeechToText _stt = SpeechToText();
  final FlutterTts _tts = FlutterTts();

  AppState _state = AppState.idle;
  bool _sttAvailable = false;
  bool _resultSent = false;
  bool _wakeWordAvailable = false;

  // Screen-on/foreground tracking. 6-7 listens for its name only while
  // resumed — see [shouldWakeWordListen]. Seeded from the binding rather than
  // assumed `resumed`, because init can run while the app is already
  // backgrounded (e.g. relaunched by the OS).
  AppLifecycleState _lifecycle =
      WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;
  late final Agent67 _agent;
  late final SpotifyController _spotify;
  late final WakeWordDetector _wakeWord;
  LlmProvider _llmProvider = LlmProvider.gemini;
  final SttTurnAccumulator _sttTurn = SttTurnAccumulator();

  // Latency instrumentation (WS11) — timed per turn, printed once TTS starts.
  final Stopwatch _sttStopwatch = Stopwatch();
  final Stopwatch _agentStopwatch = Stopwatch();
  final Stopwatch _ttsStopwatch = Stopwatch();
  int _sttMs = 0;
  int _agentMs = 0;

  // Set true by a barge-in tap during a turn so the streaming loop stops
  // speaking/consuming instead of continuing to the next queued sentence.
  bool _turnCancelled = false;

  // WS17 — turn journal. Null when no external storage dir is available, in
  // which case journalling is simply skipped.
  Journal? _journal;
  int _turnIndex = 0;

  /// How the current turn was started, for the journal's `trigger` field.
  String _trigger = 'tap';

  // Voice settings
  List<VoiceOption> _voices = [];
  VoiceOption? _selectedVoice;
  double _rate = 0.45;
  double _pitch = 1.1;
  // A persisted selection is read before the voice list loads; it's matched to
  // a real VoiceOption once _initTts has the list (name+locale must both match).
  ({String name, String locale})? _savedVoice;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _spotify = SpotifyController(
      remote: SdkSpotifyRemote(
        clientId: _spotifyClientId,
        redirectUrl: _spotifyRedirectUrl,
      ),
    );
    _agent = Agent67(
      systemPrompt: _spine,
      llm: buildLlmClient(_llmProvider, claudeKey: _apiKey, geminiKey: _geminiApiKey),
      tools: spotifyTools,
    );
    _wakeWord = WakeWordDetector(onDetected: () => _onMicTap(fromWake: true));
    _initStt();
    _initTts();
    _initWakeWord();
    _initJournal();
    _loadLlmProvider();
  }

  Future<void> _initJournal() async {
    final sink = await FileJournalSink.create();
    if (sink == null) {
      debugPrint('[Journal] no external storage dir — journalling disabled');
      return;
    }
    _journal = Journal(
      sink: sink,
      // Pinned to Haiku on purpose, independent of the Claude/Gemini toggle:
      // a flipped toggle must not silently change what the digest looks like,
      // or week-over-week comparisons stop meaning anything. maxTokens is
      // raised above the conversational default because a 3-6 line digest
      // needs ~150 output tokens and would otherwise truncate mid-line.
      llm: ClaudeClient(
        apiKey: _apiKey,
        model: 'claude-haiku-4-5-20251001',
        maxTokens: 300,
      ),
    );
    debugPrint('[Journal] writing to ${sink.turnsPath}');
  }

  Future<void> _initWakeWord() async {
    _wakeWordAvailable = await _wakeWord.init();
    debugPrint('[WakeWord] available: $_wakeWordAvailable');
    if (mounted) _syncWakeWord();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    _lifecycle = state;
    _syncWakeWord();
  }

  /// Brings the detector in line with whether 6-7 should be listening right
  /// now. The only place `start()`/`stop()` are called from, so the screen
  /// state, the turn state, and the mic can't drift out of sync — every
  /// caller just reports what changed and lets the predicate decide.
  void _syncWakeWord() {
    final shouldListen = shouldWakeWordListen(
      lifecycle: _lifecycle,
      isIdle: _state == AppState.idle,
      available: _wakeWordAvailable,
    );
    if (shouldListen) {
      _wakeWord.start();
    } else {
      _wakeWord.stop();
    }
  }

  Future<void> _initStt() async {
    _sttAvailable = await _stt.initialize(
      onError: (e) {
        // Transport-level STT errors (`error_no_match`, `error_speech_timeout`)
        // are ordinary ways for a turn to end — nobody spoke, or the engine
        // heard nothing it could parse. Ending the turn silently is correct;
        // speaking here would make 6-7 apologise every time a kid walked away
        // mid-turn.
        debugPrint('[STT] error: ${e.errorMsg}');
        if (mounted) _goIdle();
      },
      onStatus: (status) {
        debugPrint('[STT] status: $status  state=$_state');
        if ((status == 'done' || status == 'notListening') &&
            mounted &&
            _state == AppState.listening &&
            !_resultSent) {
          final transcript = _sttTurn.finish();
          if (transcript.isNotEmpty) {
            _sttStopwatch.stop();
            _sttMs = _sttStopwatch.elapsedMilliseconds;
            _resultSent = true;
            _sendToClaude(transcript);
          } else {
            _goIdle();
          }
        }
      },
    );
    debugPrint('[STT] available: $_sttAvailable');
    if (mounted) setState(() {});
  }

  Future<void> _initTts() async {
    await _tts.setLanguage('en-US');
    await _tts.setSpeechRate(_rate);
    await _tts.setPitch(_pitch);
    // Each sentence is spoken with its own awaited speak() call; awaiting
    // completion serializes them so they play in natural order. Set once here
    // rather than per-turn so the failure path in `_failTurn` — which speaks
    // outside a normal turn — gets the same serialization.
    await _tts.awaitSpeakCompletion(true);
    _tts.setCompletionHandler(() {
      // Idle is now driven explicitly at the end of a turn in `_sendToClaude`
      // (a streamed reply speaks several utterances, each of which fires this).
    });
    _tts.setCancelHandler(() {
      if (mounted) _goIdle();
    });
    _tts.setStartHandler(() {
      // `_previewVoice` calls `speak()` without ever starting
      // `_ttsStopwatch` — only real conversation turns do that, right
      // before their own `speak()` call. Skip logging when the stopwatch
      // isn't actually running so preview doesn't print stale/misleading
      // latency numbers left over from (or absent from) a prior turn.
      if (!_ttsStopwatch.isRunning) return;
      _ttsStopwatch.stop();
      final ttsMs = _ttsStopwatch.elapsedMilliseconds;
      debugPrint(
        '[Latency] stt=${_sttMs}ms agent=${_agentMs}ms tts_start=${ttsMs}ms '
        'total=${_sttMs + _agentMs + ttsMs}ms',
      );
    });

    // Restore persisted rate/pitch/voice before applying them.
    await _loadVoiceSettings();
    await _tts.setSpeechRate(_rate);
    await _tts.setPitch(_pitch);

    // Load available voices, keep English ones, classify local-vs-network.
    final raw = await _tts.getVoices;
    debugPrint('[TTS] getVoices raw: $raw');
    if (raw != null && mounted) {
      final english = (raw as List)
          .map((v) =>
              (v as Map).map((k, val) => MapEntry(k.toString(), val.toString())))
          .where((v) {
            final locale = (v['locale'] ?? v['language'] ?? '').toLowerCase();
            return locale.startsWith('en');
          })
          .toList();
      final classified = classifyVoices(english);
      debugPrint('[TTS] voices loaded: ${classified.length}');

      // Re-attach a persisted selection now that we have real VoiceOptions.
      VoiceOption? restored;
      final saved = _savedVoice;
      if (saved != null) {
        for (final v in classified) {
          if (v.name == saved.name && v.locale == saved.locale) {
            restored = v;
            break;
          }
        }
      }
      setState(() {
        _voices = classified;
        _selectedVoice = restored ?? _selectedVoice;
      });
    }
  }

  Future<void> _applyVoiceSettings() async {
    await _tts.setSpeechRate(_rate);
    await _tts.setPitch(_pitch);
    final voice = _selectedVoice;
    if (voice != null) {
      await _tts.setVoice({'name': voice.name, 'locale': voice.locale});
    }
  }

  Future<void> _previewVoice() async {
    await _tts.stop();
    await _applyVoiceSettings();
    await _tts.speak(prepareForSpeech("Hi, I'm 6-7! Whoa, did you know sharks have been around longer than trees?"));
  }

  Future<void> _loadLlmProvider() async {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString(_llmProviderPrefKey);
    final provider = stored == 'claude' ? LlmProvider.claude : LlmProvider.gemini;
    if (provider != _llmProvider && mounted) {
      setState(() {
        _llmProvider = provider;
        _agent.setLlm(buildLlmClient(provider, claudeKey: _apiKey, geminiKey: _geminiApiKey));
      });
    }
  }

  Future<void> _loadVoiceSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final rate = prefs.getDouble(kRatePrefKey);
    final pitch = prefs.getDouble(kPitchPrefKey);
    final voice = decodeVoice(prefs.getString(kVoicePrefKey));
    if (!mounted) return;
    setState(() {
      if (rate != null) _rate = rate;
      if (pitch != null) _pitch = pitch;
      _savedVoice = voice;
    });
  }

  Future<void> _saveVoiceSettings() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(kRatePrefKey, _rate);
    await prefs.setDouble(kPitchPrefKey, _pitch);
    final voice = _selectedVoice;
    if (voice != null) {
      await prefs.setString(kVoicePrefKey, encodeVoice(voice.name, voice.locale));
    }
  }

  Future<void> _persistLlmProvider(LlmProvider provider) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _llmProviderPrefKey,
      provider == LlmProvider.claude ? 'claude' : 'gemini',
    );
  }

  void _setLlmProvider(LlmProvider provider) {
    if (provider == _llmProvider) return;
    setState(() {
      _llmProvider = provider;
      _agent.setLlm(buildLlmClient(provider, claudeKey: _apiKey, geminiKey: _geminiApiKey));
    });
    _persistLlmProvider(provider);
  }

  Widget _llmProviderChip(String label, LlmProvider provider, StateSetter setSheet) {
    final selected = _llmProvider == provider;
    return GestureDetector(
      onTap: () {
        _setLlmProvider(provider);
        setSheet(() {});
      },
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? Colors.white : Colors.white12,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? Colors.black : Colors.white54,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  void _openVoiceSettings() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF111111),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          return DraggableScrollableSheet(
            expand: false,
            initialChildSize: 0.6,
            maxChildSize: 0.9,
            builder: (_, controller) => Padding(
              padding: const EdgeInsets.fromLTRB(24, 12, 24, 32),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Center(
                    child: Container(
                      width: 40, height: 4,
                      decoration: BoxDecoration(
                        color: Colors.white24,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                  _sheetLabel('AI MODEL'),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(child: _llmProviderChip('Claude', LlmProvider.claude, setSheet)),
                      const SizedBox(width: 8),
                      Expanded(child: _llmProviderChip('Gemini', LlmProvider.gemini, setSheet)),
                    ],
                  ),
                  const SizedBox(height: 16),
                  _sheetLabel('SPEED'),
                  Slider(
                    value: _rate,
                    min: 0.1,
                    max: 1.0,
                    divisions: 18,
                    label: _rate.toStringAsFixed(2),
                    activeColor: Colors.white,
                    inactiveColor: Colors.white12,
                    onChanged: (v) {
                      setSheet(() => _rate = v);
                      setState(() => _rate = v);
                      _saveVoiceSettings();
                    },
                  ),
                  const SizedBox(height: 8),
                  _sheetLabel('PITCH'),
                  Slider(
                    value: _pitch,
                    min: 0.5,
                    max: 2.0,
                    divisions: 30,
                    label: _pitch.toStringAsFixed(2),
                    activeColor: Colors.white,
                    inactiveColor: Colors.white12,
                    onChanged: (v) {
                      setSheet(() => _pitch = v);
                      setState(() => _pitch = v);
                      _saveVoiceSettings();
                    },
                  ),
                  const SizedBox(height: 16),
                  _sheetLabel('VOICE'),
                  const SizedBox(height: 8),
                  Expanded(
                    child: _voices.isEmpty
                        ? const Center(child: Text('Loading voices…', style: TextStyle(color: Colors.white38)))
                        : ListView.builder(
                            controller: controller,
                            itemCount: _voices.length,
                            itemBuilder: (_, i) {
                              final v = _voices[i];
                              final selected = _selectedVoice != null &&
                                  _selectedVoice!.name == v.name &&
                                  _selectedVoice!.locale == v.locale;
                              return ListTile(
                                dense: true,
                                title: Text(
                                  v.isNetwork ? '${v.name}  (online)' : v.name,
                                  style: TextStyle(
                                    color: selected
                                        ? Colors.white
                                        : (v.isNetwork
                                            ? Colors.white38
                                            : Colors.white54),
                                    fontSize: 13,
                                  ),
                                ),
                                trailing: selected
                                    ? const Icon(Icons.check,
                                        color: Colors.white, size: 16)
                                    : null,
                                onTap: () {
                                  setSheet(() => _selectedVoice = v);
                                  setState(() => _selectedVoice = v);
                                  _saveVoiceSettings();
                                },
                              );
                            },
                          ),
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: TextButton(
                      style: TextButton.styleFrom(
                        backgroundColor: Colors.white12,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                        padding: const EdgeInsets.symmetric(vertical: 14),
                      ),
                      onPressed: _previewVoice,
                      child: const Text('Preview', style: TextStyle(color: Colors.white)),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _onMicTap({bool fromWake = false}) async {
    switch (_state) {
      case AppState.listening:
        await _stt.stop();
        _goIdle();
        return;
      case AppState.speaking:
        _turnCancelled = true;
        // The kid cut 6-7 off mid-sentence. Correlated to the turn that is
        // currently being spoken. This marker can land *before* that turn's own
        // row, since a streamed turn is journalled only once it finishes —
        // the two are correlated by index `i`, not by file order.
        unawaited(_journal?.recordBargeIn(_turnIndex) ?? Future<void>.value());
        await _tts.stop();
        _goIdle();
        return;
      case AppState.processing:
        return;
      case AppState.idle:
        break;
    }

    if (!_sttAvailable) {
      await _failTurn("My ears aren't working right now.");
      return;
    }

    setState(() {
      _state = AppState.listening;
      _resultSent = false;
    });

    _sttTurn.reset();
    _trigger = fromWake ? 'wake' : 'tap';

    // `_state` is already `listening` above, so this stops the detector.
    _syncWakeWord();

    _sttStopwatch
      ..reset()
      ..start();

    await _stt.listen(
      onResult: (result) {
        debugPrint('[STT] result: "${result.recognizedWords}" final=${result.finalResult}');
        if (!mounted) return;
        // Accumulating the turn is the point of this call — the live
        // transcript isn't rendered anywhere (the UI is the face alone), so
        // there is nothing here to setState for.
        _sttTurn.addResult(result.recognizedWords, isFinal: result.finalResult);
      },
      listenFor: const Duration(seconds: 20),
      pauseFor: _sttPauseFor,
      cancelOnError: true,
    );
  }

  Future<void> _sendToClaude(String text) async {
    await _stt.stop();
    setState(() => _state = AppState.processing);
    _turnCancelled = false;

    final turnIndex = ++_turnIndex;
    String? toolUsed;
    var outcome = 'ok';

    // What 6-7 actually said this turn. Declared out here rather than inside
    // the try because the journalling `finally` reads it on every exit path.
    final spoken = StringBuffer();

    // Both of these are read unconditionally by that `finally`, so a turn that
    // exits before they are set must report 0 rather than the previous turn's
    // timing.
    _agentMs = 0;
    _ttsStopwatch
      ..stop()
      ..reset();

    try {
      await _applyVoiceSettings();

      _agentStopwatch
        ..reset()
        ..start();

      final chunker = SentenceChunker();
      var spokeAnything = false;

      await for (final event
          in _agent.requestReplyStream(text).timeout(_replyStallTimeout)) {
        if (_turnCancelled || !mounted) return;

        if (event is ToolCallEvent) {
          // Tool turn: stop streaming text; run the tool and speak the
          // app-templated confirmation built from its result (WS15: tool turns
          // are not streamed).
          if (_agentStopwatch.isRunning) {
            _agentStopwatch.stop();
            _agentMs = _agentStopwatch.elapsedMilliseconds;
          }
          toolUsed = event.name;
          final confirmation = await _runTool(event.name, event.args);
          if (_turnCancelled || !mounted) return;
          setState(() => _state = AppState.speaking);
          _agent.completeTurn(text, confirmation);
          // Recorded as spoken so the journal's chars_out covers a tool turn
          // too — nothing else writes into `spoken` on this path.
          spoken.write(confirmation);
          _ttsStopwatch
            ..reset()
            ..start();
          await _tts.speak(prepareForSpeech(confirmation));
          if (_turnCancelled || !mounted) return;
          _goIdle();
          return;
        }

        // Text turn: feed the delta into the chunker and speak whole sentences.
        final delta = (event as TextDelta).text;
        if (_agentStopwatch.isRunning) {
          _agentStopwatch.stop();
          _agentMs = _agentStopwatch.elapsedMilliseconds;
        }
        for (final sentence in chunker.add(delta)) {
          spokeAnything =
              await _speakStreamedSentence(sentence, spoken, spokeAnything);
          if (_turnCancelled || !mounted) return;
        }
      }

      // Stream ended: speak the final partial sentence, if any.
      final tail = chunker.flush();
      if (tail != null) {
        spokeAnything =
            await _speakStreamedSentence(tail, spoken, spokeAnything);
        if (_turnCancelled || !mounted) return;
      }

      _agent.completeTurn(text, spoken.toString());
      _goIdle();
    } catch (e) {
      outcome = 'error';
      if (_agentStopwatch.isRunning) {
        _agentStopwatch.stop();
        _agentMs = _agentStopwatch.elapsedMilliseconds;
      }
      debugPrint('[Turn] failed: $e');
      // A turn that dies here (no network, a stalled stream, a rejected API
      // key) previously ended in silence, which a kid reads as being ignored.
      // Say something instead — a spoken failure is the same beat Spotify
      // failures already use.
      await _failTurn('Sorry, my brain went quiet for a second. Try again?');
    } finally {
      // Journalling is fire-and-forget and never throws — it must add no
      // latency to the turn and can never break the conversation. It sits in
      // `finally` because a streamed turn has many exit paths (barge-in,
      // unmounted, tool turn, error) and each must still produce exactly one
      // turn row.
      unawaited(_journal?.recordTurn(
            index: turnIndex,
            transcript: text,
            reply: spoken.toString(),
            trigger: _trigger,
            sttMs: _sttMs,
            agentMs: _agentMs,
            ttsMs: _ttsStopwatch.elapsedMilliseconds,
            tool: toolUsed,
            outcome: outcome,
          ) ??
          Future<void>.value());
    }
  }

  /// Speaks one streamed sentence, flipping to the speaking state and starting
  /// the TTS latency stopwatch on the first one. Returns the updated
  /// "have we spoken anything yet" flag.
  Future<bool> _speakStreamedSentence(
    String sentence,
    StringBuffer spoken,
    bool spokeAnything,
  ) async {
    if (!spokeAnything) {
      _ttsStopwatch
        ..reset()
        ..start();
      setState(() => _state = AppState.speaking);
    }
    if (spoken.isNotEmpty) spoken.write(' ');
    spoken.write(sentence);
    await _tts.speak(prepareForSpeech(sentence));
    return true;
  }

  Future<String> _runTool(String name, Map<String, dynamic> args) async {
    switch (name) {
      case 'play_music':
        final query = args['query'] as String?;
        if (query == null) {
          return "I didn't catch what to play.";
        }
        final result = await _spotify.play(
          query: query,
          type: (args['type'] as String?) ?? 'track',
        );
        return spotifyConfirmation('play', result);
      case 'control_playback':
        final action = args['action'] as String?;
        if (action == null) {
          return "I'm not sure what you want me to do with the music.";
        }
        final result = await _controlResultFor(action);
        return spotifyConfirmation(action, result);
      default:
        return "I'm not sure how to do that.";
    }
  }

  Future<SpotifyActionResult> _controlResultFor(String action) {
    switch (action) {
      case 'pause':
        return _spotify.pause();
      case 'resume':
        return _spotify.resume();
      case 'skip':
        return _spotify.skip();
      default:
        return Future.value(
          const SpotifyActionResult(success: false, failureReason: 'network'),
        );
    }
  }

  /// Ends a turn on a failure the kid would otherwise experience as 6-7
  /// silently ignoring them, by saying [line] out loud and then going idle.
  ///
  /// Only failures that are genuine dead ends come through here — a missing
  /// microphone, or a reply that never arrived. Ordinary turn endings (STT
  /// heard nothing, the kid barged in) stay silent.
  Future<void> _failTurn(String line) async {
    if (!mounted) return;
    setState(() => _state = AppState.speaking);
    try {
      await _tts.speak(prepareForSpeech(line));
    } catch (e) {
      debugPrint('[TTS] failed to speak failure line: $e');
    }
    if (!mounted) return;
    _goIdle();
  }

  void _goIdle() {
    setState(() => _state = AppState.idle);
    // Only re-arms if the screen is still on — returning to idle while
    // backgrounded (a turn that finished after the screen locked) must not
    // reopen the mic.
    _syncWakeWord();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stt.cancel();
    _tts.stop();
    _wakeWord.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isLandscape = MediaQuery.of(context).orientation == Orientation.landscape;

    // Landscape (docked): face fills the whole screen, wider virtual canvas.
    if (isLandscape) {
      return Scaffold(
        backgroundColor: const Color(0xFFF3E4CC),
        body: FaceWidget(
          appState: _state,
          onTap: _onMicTap,
        ),
      );
    }

    // Portrait: face centred with original proportions, controls at bottom.
    return Scaffold(
      backgroundColor: const Color(0xFFFBF2E3),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 400),
                    child: AspectRatio(
                      aspectRatio: 400 / 340,
                      child: FaceWidget(
                        appState: _state,
                        onTap: _onMicTap,
                      ),
                    ),
                  ),
                ),
              ),
            ),

            // Bottom controls — settings.
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 36),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  GestureDetector(
                    onTap: _openVoiceSettings,
                    child: Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: const Color(0xFF372B27).withAlpha(50),
                        ),
                      ),
                      child: Icon(
                        Icons.tune,
                        color: const Color(0xFF372B27).withAlpha(120),
                        size: 18,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _sheetLabel(String text) => Text(
        text,
        style: const TextStyle(color: Colors.white38, fontSize: 11, letterSpacing: 2),
      );
}
