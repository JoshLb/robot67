import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:robot67/agent.dart';

class _FakeLlm implements LlmClient {
  _FakeLlm(this.replies);
  final List<String> replies;
  final List<List<ChatMessage>> calls = [];
  final List<List<ToolDef>> toolsSeen = [];
  int _i = 0;

  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    calls.add(history);
    toolsSeen.add(tools);
    return TextReply(replies[_i++]);
  }
}

class _FailingLlm implements LlmClient {
  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    throw Exception('network down');
  }
}

void main() {
  group('Agent67', () {
    test('first turn sends only the new user message', () async {
      final llm = _FakeLlm(['hi there']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      final reply = await agent.requestReply('hello');

      expect(reply, isA<TextReply>());
      expect((reply as TextReply).text, 'hi there');
      expect(llm.calls.single, [(role: 'user', content: 'hello')]);
    });

    test('requestReply does not record history on its own', () async {
      final llm = _FakeLlm(['hi there']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      await agent.requestReply('hello');

      expect(agent.history, isEmpty);
    });

    test('completeTurn records the user turn and the spoken text', () async {
      final llm = _FakeLlm(['hi there']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      final reply = await agent.requestReply('hello') as TextReply;
      agent.completeTurn('hello', reply.text);

      expect(agent.history, [
        (role: 'user', content: 'hello'),
        (role: 'assistant', content: 'hi there'),
      ]);
    });

    test('second call receives prior turns as history', () async {
      final llm = _FakeLlm(['a', 'b']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);

      final first = await agent.requestReply('first') as TextReply;
      agent.completeTurn('first', first.text);
      await agent.requestReply('second');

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
        final reply = await agent.requestReply('turn$i') as TextReply;
        agent.completeTurn('turn$i', reply.text);
      }

      expect(agent.history.length, 40);
      // 25 turns = 50 messages; capped to 40 drops the oldest 10 (turns 0-4).
      expect(agent.history.first, (role: 'user', content: 'turn5'));
    });

    test('a failed requestReply does not record anything', () async {
      final agent = Agent67(systemPrompt: 'sys', llm: _FailingLlm());

      await expectLater(() => agent.requestReply('hello'), throwsException);

      expect(agent.history, isEmpty);
    });

    test('setLlm swaps the backend without clearing history', () async {
      final first = _FakeLlm(['a']);
      final agent = Agent67(systemPrompt: 'sys', llm: first);
      final r1 = await agent.requestReply('hello') as TextReply;
      agent.completeTurn('hello', r1.text);

      final second = _FakeLlm(['b']);
      agent.setLlm(second);
      final r2 = await agent.requestReply('again') as TextReply;
      agent.completeTurn('again', r2.text);

      expect(agent.history, [
        (role: 'user', content: 'hello'),
        (role: 'assistant', content: 'a'),
        (role: 'user', content: 'again'),
        (role: 'assistant', content: 'b'),
      ]);
      expect(second.calls.single.length, 3); // full history sent to the new backend
    });

    test('passes its configured tools through to the LLM on every request', () async {
      const tool = ToolDef(name: 't', description: 'd', parameters: {'type': 'object'});
      final llm = _FakeLlm(['hi']);
      final agent = Agent67(systemPrompt: 'sys', llm: llm, tools: const [tool]);

      await agent.requestReply('hello');

      expect(llm.toolsSeen.single, [tool]);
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

      expect(reply, isA<TextReply>());
      expect((reply as TextReply).text, 'hello kid');
      expect(captured.headers['x-api-key'], 'test-key');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['system'], 'sys prompt');
      expect(body['messages'], [
        {'role': 'user', 'content': 'hi'},
      ]);
      expect(body.containsKey('tools'), isFalse);
    });

    test('throws on a non-200 response', () async {
      final mock = MockClient((request) async => http.Response('server error', 500));
      final client = ClaudeClient(apiKey: 'test-key', httpClient: mock);

      expect(
        () => client.ask('sys', [(role: 'user', content: 'hi')]),
        throwsException,
      );
    });

    test('includes tools in the request when tools are supplied', () async {
      late http.Request captured;
      final mock = MockClient((request) async {
        captured = request as http.Request;
        return http.Response(
          jsonEncode({
            'content': [
              {'type': 'text', 'text': 'ok'},
            ],
          }),
          200,
        );
      });
      final client = ClaudeClient(apiKey: 'test-key', httpClient: mock);
      const tool = ToolDef(
        name: 'play_music',
        description: 'Play music',
        parameters: {
          'type': 'object',
          'properties': {
            'query': {'type': 'string'},
          },
          'required': ['query'],
        },
      );

      await client.ask('sys', [(role: 'user', content: 'hi')], tools: const [tool]);

      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['tools'], [
        {
          'name': 'play_music',
          'description': 'Play music',
          'input_schema': {
            'type': 'object',
            'properties': {
              'query': {'type': 'string'},
            },
            'required': ['query'],
          },
        },
      ]);
    });

    test('returns a ToolCallReply when Claude responds with a tool_use block', () async {
      final mock = MockClient((request) async => http.Response(
            jsonEncode({
              'content': [
                {
                  'type': 'tool_use',
                  'id': 'toolu_1',
                  'name': 'play_music',
                  'input': {'query': 'Taylor Swift', 'type': 'track'},
                },
              ],
            }),
            200,
          ));
      final client = ClaudeClient(apiKey: 'test-key', httpClient: mock);

      final reply = await client.ask('sys', [(role: 'user', content: 'play Taylor Swift')]);

      expect(reply, isA<ToolCallReply>());
      final tc = reply as ToolCallReply;
      expect(tc.name, 'play_music');
      expect(tc.args, {'query': 'Taylor Swift', 'type': 'track'});
    });
  });

  group('ClaudeClient maxTokens', () {
    test('defaults to 120 on the wire', () async {
      late Map<String, dynamic> sent;
      final client = ClaudeClient(
        apiKey: 'k',
        httpClient: MockClient((req) async {
          sent = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'content': [
                {'type': 'text', 'text': 'hi'},
              ],
            }),
            200,
          );
        }),
      );

      await client.ask('sys', [(role: 'user', content: 'hello')]);

      expect(sent['max_tokens'], 120);
    });

    test('sends the configured maxTokens when overridden', () async {
      late Map<String, dynamic> sent;
      final client = ClaudeClient(
        apiKey: 'k',
        maxTokens: 300,
        httpClient: MockClient((req) async {
          sent = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'content': [
                {'type': 'text', 'text': 'hi'},
              ],
            }),
            200,
          );
        }),
      );

      await client.ask('sys', [(role: 'user', content: 'hello')]);

      expect(sent['max_tokens'], 300);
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

      expect(reply, isA<TextReply>());
      expect((reply as TextReply).text, 'hello kid');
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
      expect(body.containsKey('tools'), isFalse);
    });

    test('throws on a non-200 response', () async {
      final mock = MockClient((request) async => http.Response('server error', 500));
      final client = GeminiClient(apiKey: 'test-key', httpClient: mock);

      expect(
        () => client.ask('sys', [(role: 'user', content: 'hi')]),
        throwsException,
      );
    });

    test('includes functionDeclarations in the request when tools are supplied', () async {
      late http.Request captured;
      final mock = MockClient((request) async {
        captured = request as http.Request;
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'content': {
                  'parts': [
                    {'text': 'ok'},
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
      const tool = ToolDef(
        name: 'play_music',
        description: 'Play music',
        parameters: {
          'type': 'object',
          'properties': {
            'query': {'type': 'string'},
          },
          'required': ['query'],
        },
      );

      await client.ask('sys', [(role: 'user', content: 'hi')], tools: const [tool]);

      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['tools'], [
        {
          'functionDeclarations': [
            {
              'name': 'play_music',
              'description': 'Play music',
              'parameters': {
                'type': 'object',
                'properties': {
                  'query': {'type': 'string'},
                },
                'required': ['query'],
              },
            },
          ],
        },
      ]);
    });

    test('returns a ToolCallReply when Gemini responds with a functionCall part', () async {
      final mock = MockClient((request) async => http.Response(
            jsonEncode({
              'candidates': [
                {
                  'content': {
                    'parts': [
                      {
                        'functionCall': {
                          'name': 'play_music',
                          'args': {'query': 'Taylor Swift', 'type': 'track'},
                        },
                      },
                    ],
                    'role': 'model',
                  },
                },
              ],
            }),
            200,
          ));
      final client = GeminiClient(apiKey: 'test-key', httpClient: mock);

      final reply = await client.ask('sys', [(role: 'user', content: 'play Taylor Swift')]);

      expect(reply, isA<ToolCallReply>());
      final tc = reply as ToolCallReply;
      expect(tc.name, 'play_music');
      expect(tc.args, {'query': 'Taylor Swift', 'type': 'track'});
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
