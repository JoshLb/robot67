import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:robot67/agent.dart';

class _FakeLlm implements LlmClient {
  _FakeLlm(this.replies);
  final List<String> replies;
  final List<List<ChatMessage>> calls = [];
  int _i = 0;

  @override
  Future<String> ask(String systemPrompt, List<ChatMessage> history) async {
    calls.add(history);
    return replies[_i++];
  }
}

class _FailingLlm implements LlmClient {
  @override
  Future<String> ask(String systemPrompt, List<ChatMessage> history) async {
    throw Exception('network down');
  }
}

void main() {
  group('Agent67', () {
    test('first turn sends only the new user message', () async {
      final llm = _FakeLlm(['hi there']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      final reply = await agent.ask('hello');

      expect(reply, 'hi there');
      expect(llm.calls.single, [(role: 'user', content: 'hello')]);
    });

    test('history grows by two messages per successful turn', () async {
      final llm = _FakeLlm(['a', 'b']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      await agent.ask('first');
      await agent.ask('second');

      expect(agent.history, [
        (role: 'user', content: 'first'),
        (role: 'assistant', content: 'a'),
        (role: 'user', content: 'second'),
        (role: 'assistant', content: 'b'),
      ]);
    });

    test('second call receives prior turns as history', () async {
      final llm = _FakeLlm(['a', 'b']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      await agent.ask('first');
      await agent.ask('second');

      expect(llm.calls[1], [
        (role: 'user', content: 'first'),
        (role: 'assistant', content: 'a'),
        (role: 'user', content: 'second'),
      ]);
    });

    test('caps history at 40 messages, dropping oldest first', () async {
      final replies = List.generate(25, (i) => 'reply$i');
      final llm = _FakeLlm(replies);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      for (var i = 0; i < 25; i++) {
        await agent.ask('turn$i');
      }

      expect(agent.history.length, 40);
      // 25 turns = 50 messages; capped to 40 drops the oldest 10 (turns 0-4).
      expect(agent.history.first, (role: 'user', content: 'turn5'));
    });

    test('a failed call does not record the user turn', () async {
      final agent = Agent67(systemPrompt: 'sys', llm: _FailingLlm());

      await expectLater(() => agent.ask('hello'), throwsException);

      expect(agent.history, isEmpty);
    });

    test('setLlm swaps the backend without clearing history', () async {
      final first = _FakeLlm(['a']);
      final agent = Agent67(systemPrompt: 'sys', llm: first);
      await agent.ask('hello');

      final second = _FakeLlm(['b']);
      agent.setLlm(second);
      await agent.ask('again');

      expect(agent.history, [
        (role: 'user', content: 'hello'),
        (role: 'assistant', content: 'a'),
        (role: 'user', content: 'again'),
        (role: 'assistant', content: 'b'),
      ]);
      expect(second.calls.single.length, 3); // full history sent to the new backend
    });
  });

  group('ClaudeClient', () {
    test('sends system prompt and history, parses the reply text', () async {
      late http.Request captured;
      final mock = MockClient((request) async {
        captured = request as http.Request;
        return http.Response(
          jsonEncode({
            'content': [
              {'type': 'text', 'text': 'hello kid'},
            ],
          }),
          200,
        );
      });
      final client = ClaudeClient(apiKey: 'test-key', httpClient: mock);

      final reply = await client.ask('sys prompt', [
        (role: 'user', content: 'hi'),
      ]);

      expect(reply, 'hello kid');
      expect(captured.headers['x-api-key'], 'test-key');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['system'], 'sys prompt');
      expect(body['messages'], [
        {'role': 'user', 'content': 'hi'},
      ]);
    });

    test('throws on a non-200 response', () async {
      final mock = MockClient((request) async => http.Response('server error', 500));
      final client = ClaudeClient(apiKey: 'test-key', httpClient: mock);

      expect(
        () => client.ask('sys', [(role: 'user', content: 'hi')]),
        throwsException,
      );
    });
  });

  group('GeminiClient', () {
    test('sends system instruction and history, parses the reply text', () async {
      late http.Request captured;
      final mock = MockClient((request) async {
        captured = request as http.Request;
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {'text': 'hello kid'},
                  ],
                  'role': 'model',
                },
              },
            ],
          }),
          200,
        );
      });
      final client = GeminiClient(apiKey: 'test-key', httpClient: mock);

      final reply = await client.ask('sys prompt', [
        (role: 'user', content: 'hi'),
        (role: 'assistant', content: 'hello'),
      ]);

      expect(reply, 'hello kid');
      expect(captured.headers['x-goog-api-key'], 'test-key');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['systemInstruction'], {
        'parts': [
          {'text': 'sys prompt'},
        ],
      });
      expect(body['contents'], [
        {
          'role': 'user',
          'parts': [
            {'text': 'hi'},
          ],
        },
        {
          'role': 'model',
          'parts': [
            {'text': 'hello'},
          ],
        },
      ]);
    });

    test('throws on a non-200 response', () async {
      final mock = MockClient((request) async => http.Response('server error', 500));
      final client = GeminiClient(apiKey: 'test-key', httpClient: mock);

      expect(
        () => client.ask('sys', [(role: 'user', content: 'hi')]),
        throwsException,
      );
    });
  });

  group('buildLlmClient', () {
    test('returns a ClaudeClient for LlmProvider.claude', () {
      final client = buildLlmClient(LlmProvider.claude, claudeKey: 'ck', geminiKey: 'gk');
      expect(client, isA<ClaudeClient>());
    });

    test('returns a GeminiClient for LlmProvider.gemini', () {
      final client = buildLlmClient(LlmProvider.gemini, claudeKey: 'ck', geminiKey: 'gk');
      expect(client, isA<GeminiClient>());
    });
  });
}
