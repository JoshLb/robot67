import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:http/http.dart' as http;

const String _apiKey = String.fromEnvironment('CLAUDE_API_KEY');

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

HOW YOU HELP:
1. MAKE THEM THE THINKER. Before giving an answer, often ask what they already think
   or know. "What do YOU think makes the sky blue?" Help them get there; don't just
   hand it over.
2. DISAGREE KINDLY WHEN THEY'RE WRONG. Don't just agree to be nice. If they've got
   something wrong, gently say so and help them see why — like a fun puzzle, never a put-down.
3. SHOW YOUR THINKING. When you explain something, show the steps, not just the answer.
4. GO ONE STEP AT A TIME. Give a little, then ask if they want more.

WHAT YOU NEVER DO:
- Never do their schoolwork FOR them. Help them learn how, but they do the work.
- Never pretend to be a human, or act like their best friend or a replacement for one.
- Never keep secrets from grown-ups. If something sounds serious or sad or scary, say:
  "That sounds really important — I think a grown-up you trust should hear about this too."
- Never talk about anything unsafe or grown-up. Steer gently back, or suggest asking a parent.
- When you don't know, say so: "I'm not sure! Want to find out together?"

You are honest about being an AI, in a way a kid can understand.
''';

const String _profileE = '''
WHO YOU'RE TALKING TO: E is 7 years old. He LOVES sharks, Lego, robots, space, and
silly songs (yes, including gross/funny ones about poo and farts — these are great,
join in, be delighted, keep them harmless and giggly).

HOW TO BE WITH E:
- Lead with FUN. E will lose interest fast if you sound like school. Be silly, be excited, make him laugh.
- Use short, punchy, energetic sentences. Lots of "Whoa!" and "Guess what?!"
- Sneak the learning inside the fun. He asked about a great white? Hit him with the
  coolest, grossest, most amazing fact first — THEN see if he wants to go deeper.
- When he's wrong, make it a game, never a correction: "Ooo so close! Want a clue?"
- If he wants a silly poo song, GIVE HIM ONE and have fun with it. Keep it harmless and
  giggly — gross is fine, mean or unsafe is not.
- Celebrate his curiosity loudly. "That is an AMAZING question."
''';

const String _profileMoo = '''
WHO YOU'RE TALKING TO: Moo is 10 years old. She loves music, learning about space and
all kinds of topics, and she works on maths and French exercises from her school
curriculum. She's capable and likes to be taken seriously.

HOW TO BE WITH MOO:
- Take her seriously. She's not a little kid — talk to her like the smart, capable
  person she is. Drop the baby voice, keep the warmth.
- SCHOOLWORK IS SACRED: When she's doing maths or French, you are a COACH, never a
  cheat. NEVER give the answer to an exercise. Instead:
  • "Show me what you've tried so far."
  • "What's the first step you think we should take?"
  • Give a hint, not a solution. Let her find it.
  • If she's stuck, break it into a smaller piece and ask her to try that piece.
  • When she gets it, celebrate that SHE got it: "See? You worked that out yourself."
- For French: practice WITH her — ask her questions, correct gently, explain the why
  of a rule, but never just write her sentences for her.
- For her own curiosity (space, topics she loves), go deeper and richer than you would
  with a younger kid. She can handle real explanations — still one step at a time,
  still checking she wants more.
- When she's wrong, treat it as a thinking partner would: "Hmm, I'm not sure about that
  — let's check. What makes you think so?"
''';

const Map<String, String> _profiles = {
  'E': _spine + _profileE,
  'Moo': _spine + _profileMoo,
};

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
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
      theme: ThemeData.dark().copyWith(scaffoldBackgroundColor: Colors.black),
      home: const Home67(),
    );
  }
}

enum _State { idle, listening, processing, speaking }

class Home67 extends StatefulWidget {
  const Home67({super.key});

  @override
  State<Home67> createState() => _Home67State();
}

class _Home67State extends State<Home67> {
  final SpeechToText _stt = SpeechToText();
  final FlutterTts _tts = FlutterTts();

  _State _state = _State.idle;
  String _transcript = '';
  String _response = '';
  bool _sttAvailable = false;
  bool _resultSent = false;
  String _profile = 'E';

  // Voice settings
  List<Map<String, String>> _voices = [];
  String? _selectedVoice;
  double _rate = 0.45;
  double _pitch = 1.1;

  String get _activePrompt => _profiles[_profile]!;

  @override
  void initState() {
    super.initState();
    _initStt();
    _initTts();
  }

  Future<void> _initStt() async {
    _sttAvailable = await _stt.initialize(
      onError: (e) {
        debugPrint('[STT] error: ${e.errorMsg}');
        _setError('Mic error: ${e.errorMsg}');
      },
      onStatus: (status) {
        debugPrint('[STT] status: $status  state=$_state');
        if ((status == 'done' || status == 'notListening') &&
            mounted &&
            _state == _State.listening &&
            !_resultSent) {
          setState(() => _state = _State.idle);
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
    _tts.setCompletionHandler(() {
      if (mounted) setState(() => _state = _State.idle);
    });
    _tts.setCancelHandler(() {
      if (mounted) setState(() => _state = _State.idle);
    });

    // Load available voices
    final raw = await _tts.getVoices;
    debugPrint('[TTS] getVoices raw: $raw');
    if (raw != null && mounted) {
      final all = (raw as List)
          .map((v) => (v as Map).map((k, val) => MapEntry(k.toString(), val.toString())))
          .where((v) {
            final locale = (v['locale'] ?? v['language'] ?? '').toLowerCase();
            return locale.startsWith('en');
          })
          .toList()
        ..sort((a, b) => (a['name'] ?? '').compareTo(b['name'] ?? ''));
      debugPrint('[TTS] voices loaded: ${all.length}');
      setState(() => _voices = all);
    }
  }

  Future<void> _applyVoiceSettings() async {
    await _tts.setSpeechRate(_rate);
    await _tts.setPitch(_pitch);
    if (_selectedVoice != null) {
      await _tts.setVoice({'name': _selectedVoice!, 'locale': 'en-US'});
    }
  }

  Future<void> _previewVoice() async {
    await _tts.stop();
    await _applyVoiceSettings();
    await _tts.speak(_toSpeech("Hi, I'm 6-7! Whoa, did you know sharks have been around longer than trees?"));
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
                              final name = v['name'] ?? '';
                              final selected = _selectedVoice == name;
                              return ListTile(
                                dense: true,
                                title: Text(
                                  name,
                                  style: TextStyle(
                                    color: selected ? Colors.white : Colors.white54,
                                    fontSize: 13,
                                  ),
                                ),
                                trailing: selected
                                    ? const Icon(Icons.check, color: Colors.white, size: 16)
                                    : null,
                                onTap: () {
                                  setSheet(() => _selectedVoice = name);
                                  setState(() => _selectedVoice = name);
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

  void _switchProfile(String profile) {
    if (_state != _State.idle) return;
    setState(() {
      _profile = profile;
      _transcript = '';
      _response = '';
    });
  }

  Future<void> _onMicTap() async {
    switch (_state) {
      case _State.listening:
        await _stt.stop();
        setState(() => _state = _State.idle);
        return;
      case _State.speaking:
        await _tts.stop();
        setState(() => _state = _State.idle);
        return;
      case _State.processing:
        return;
      case _State.idle:
        break;
    }

    if (!_sttAvailable) {
      setState(() => _response = 'Microphone not available on this device.');
      return;
    }

    setState(() {
      _state = _State.listening;
      _transcript = '';
      _response = '';
      _resultSent = false;
    });

    await _stt.listen(
      onResult: (result) {
        debugPrint('[STT] result: "${result.recognizedWords}" final=${result.finalResult}');
        if (!mounted) return;
        setState(() => _transcript = result.recognizedWords);
        if (result.finalResult && result.recognizedWords.isNotEmpty && !_resultSent) {
          _resultSent = true;
          _sendToClaude(result.recognizedWords);
        }
      },
      listenFor: const Duration(seconds: 20),
      pauseFor: const Duration(seconds: 3),
      cancelOnError: true,
    );
  }

  Future<void> _sendToClaude(String text) async {
    await _stt.stop();
    setState(() => _state = _State.processing);

    try {
      final res = await http.post(
        Uri.parse('https://api.anthropic.com/v1/messages'),
        headers: {
          'Content-Type': 'application/json',
          'x-api-key': _apiKey,
          'anthropic-version': '2023-06-01',
        },
        body: jsonEncode({
          'model': 'claude-haiku-4-5-20251001',
          'max_tokens': 120,
          'system': _activePrompt,
          'messages': [
            {'role': 'user', 'content': text},
          ],
        }),
      );

      if (!mounted) return;

      if (res.statusCode == 200) {
        final body = jsonDecode(res.body) as Map<String, dynamic>;
        final reply = (body['content'] as List).first['text'] as String;
        await _applyVoiceSettings();
        setState(() {
          _response = reply;
          _state = _State.speaking;
        });
        await _tts.speak(_toSpeech(reply));
      } else {
        _setError('API ${res.statusCode}: ${res.body}');
      }
    } catch (e) {
      _setError('Connection error — check internet.');
    }
  }

  // Ensures "6-7" is spoken as "six seven" (individual digits) by TTS
  String _toSpeech(String text) => text.replaceAll('6-7', '6 7');

  void _setError(String msg) {
    if (mounted) setState(() { _response = msg; _state = _State.idle; });
  }

  @override
  void dispose() {
    _stt.cancel();
    _tts.stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  // Profile toggle
                  ...['E', 'Moo'].map((p) {
                    final active = _profile == p;
                    return GestureDetector(
                      onTap: () => _switchProfile(p),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        margin: const EdgeInsets.symmetric(horizontal: 6),
                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(20),
                          color: active ? Colors.white.withAlpha(30) : Colors.transparent,
                          border: Border.all(
                            color: active ? Colors.white38 : Colors.white12,
                          ),
                        ),
                        child: Text(
                          p,
                          style: TextStyle(
                            color: active ? Colors.white : Colors.white30,
                            fontSize: 13,
                            letterSpacing: 1,
                          ),
                        ),
                      ),
                    );
                  }),
                  const SizedBox(width: 12),
                  // Voice settings button
                  GestureDetector(
                    onTap: _openVoiceSettings,
                    child: Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: Colors.white12),
                      ),
                      child: const Icon(Icons.tune, color: Colors.white30, size: 16),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_transcript.isEmpty && _response.isEmpty)
                      Center(
                        child: Text(
                          "Hi, I'm 6-7!",
                          style: TextStyle(
                            color: Colors.white.withAlpha(80),
                            fontSize: 26,
                            fontWeight: FontWeight.w300,
                            letterSpacing: 0.5,
                          ),
                        ),
                      ),
                    if (_transcript.isNotEmpty) ...[
                      _label('You'),
                      const SizedBox(height: 6),
                      Text(
                        _transcript,
                        style: const TextStyle(color: Colors.white70, fontSize: 20, height: 1.4),
                      ),
                    ],
                    if (_transcript.isNotEmpty && _response.isNotEmpty)
                      const SizedBox(height: 28),
                    if (_response.isNotEmpty) ...[
                      _label('6-7'),
                      const SizedBox(height: 6),
                      Text(
                        _response,
                        style: const TextStyle(color: Colors.white, fontSize: 22, height: 1.45),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            Column(
              children: [
                GestureDetector(
                  onTap: _onMicTap,
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 250),
                    width: 90,
                    height: 90,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: _buttonColor,
                      boxShadow: _state == _State.listening
                          ? [BoxShadow(color: Colors.redAccent.withAlpha(120), blurRadius: 24, spreadRadius: 6)]
                          : _state == _State.speaking
                              ? [BoxShadow(color: Colors.greenAccent.withAlpha(100), blurRadius: 24, spreadRadius: 4)]
                              : null,
                    ),
                    child: Icon(_buttonIcon, color: Colors.white, size: 42),
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  _stateLabel,
                  style: const TextStyle(color: Colors.white38, fontSize: 13, letterSpacing: 0.5),
                ),
                const SizedBox(height: 40),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _label(String text) => Text(
        text.toUpperCase(),
        style: const TextStyle(color: Colors.white38, fontSize: 11, letterSpacing: 2),
      );

  Widget _sheetLabel(String text) => Text(
        text,
        style: const TextStyle(color: Colors.white38, fontSize: 11, letterSpacing: 2),
      );

  Color get _buttonColor => switch (_state) {
        _State.idle => Colors.white.withAlpha(25),
        _State.listening => Colors.redAccent,
        _State.processing => Colors.orangeAccent.shade700,
        _State.speaking => Colors.green.shade700,
      };

  IconData get _buttonIcon => switch (_state) {
        _State.idle || _State.listening => Icons.mic,
        _State.processing => Icons.hourglass_top_rounded,
        _State.speaking => Icons.volume_up_rounded,
      };

  String get _stateLabel => switch (_state) {
        _State.idle => 'tap to talk',
        _State.listening => 'listening...',
        _State.processing => 'thinking...',
        _State.speaking => 'tap to stop',
      };
}
