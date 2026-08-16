import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:robot67/agent.dart';

// A fake that only implements the non-streaming ask(); it inherits LlmClient's
// default askStream() adapter (the behavior under test here).
class _TextOnlyFake extends LlmClient {
  _TextOnlyFake(this.reply);
  final AgentReply reply;
  @override
  Future<AgentReply> ask(String systemPrompt, List<ChatMessage> history,
          {List<ToolDef> tools = const []}) async =>
      reply;
}

class _EventFake extends LlmClient {
  _EventFake(this.events);
  final List<AgentEvent> events;
  List<ChatMessage>? lastHistory;
  @override
  Future<AgentReply> ask(String systemPrompt, List<ChatMessage> history,
          {List<ToolDef> tools = const []}) async =>
      TextReply('unused');
  @override
  Stream<AgentEvent> askStream(String systemPrompt, List<ChatMessage> history,
      {List<ToolDef> tools = const []}) async* {
    lastHistory = history;
    for (final e in events) {
      yield e;
    }
  }
}

void main() {
  group('LlmClient.askStream default adapter', () {
    test('adapts a TextReply into a single TextDelta', () async {
      final llm = _TextOnlyFake(TextReply('hello world'));
      final events =
          await llm.askStream('sys', [(role: 'user', content: 'hi')]).toList();
      expect(events.length, 1);
      expect(events.single, isA<TextDelta>());
      expect((events.single as TextDelta).text, 'hello world');
    });

    test('adapts a ToolCallReply into a single ToolCallEvent', () async {
      final llm = _TextOnlyFake(ToolCallReply('play_music', {'query': 'jazz'}));
      final events = await llm.askStream('sys', const []).toList();
      expect(events.single, isA<ToolCallEvent>());
      final e = events.single as ToolCallEvent;
      expect(e.name, 'play_music');
      expect(e.args, {'query': 'jazz'});
    });
  });

  group('ClaudeClient.askStream', () {
    test('emits text deltas for a text reply', () async {
      final sse = [
        'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}',
        '',
        'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}',
        '',
        'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":" there."}}',
        '',
        'data: {"type":"content_block_stop","index":0}',
        '',
      ].join('\n');
      final client = ClaudeClient(
        apiKey: 'k',
        httpClient: MockClient.streaming((req, body) async =>
            http.StreamedResponse(Stream.value(utf8.encode(sse)), 200)),
      );
      final events = await client
          .askStream('sys', [(role: 'user', content: 'hi')]).toList();
      expect(events.whereType<TextDelta>().map((e) => e.text).toList(),
          ['Hello', ' there.']);
    });

    test('sends the configured maxTokens, not a hardcoded default', () async {
      Map<String, dynamic>? sentBody;
      final client = ClaudeClient(
        apiKey: 'k',
        maxTokens: 300,
        httpClient: MockClient.streaming((req, body) async {
          sentBody =
              jsonDecode(await body.bytesToString()) as Map<String, dynamic>;
          return http.StreamedResponse(const Stream.empty(), 200);
        }),
      );
      await client.askStream('sys', const []).toList();
      expect(sentBody!['max_tokens'], 300);
    });

    test('emits a tool call event assembled from input_json deltas', () async {
      final sse = [
        'data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"play_music","input":{}}}',
        '',
        'data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\\"query\\":"}}',
        '',
        'data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"\\"jazz\\"}"}}',
        '',
        'data: {"type":"content_block_stop","index":0}',
        '',
      ].join('\n');
      final client = ClaudeClient(
        apiKey: 'k',
        httpClient: MockClient.streaming((req, body) async =>
            http.StreamedResponse(Stream.value(utf8.encode(sse)), 200)),
      );
      final events = await client.askStream('sys', const []).toList();
      final tool = events.whereType<ToolCallEvent>().single;
      expect(tool.name, 'play_music');
      expect(tool.args, {'query': 'jazz'});
    });
  });

  group('GeminiClient.askStream', () {
    test('emits text deltas for a text reply', () async {
      final sse = [
        'data: {"candidates":[{"content":{"parts":[{"text":"Hi"}]}}]}',
        '',
        'data: {"candidates":[{"content":{"parts":[{"text":" friend."}]}}]}',
        '',
      ].join('\n');
      final client = GeminiClient(
        apiKey: 'k',
        httpClient: MockClient.streaming((req, body) async =>
            http.StreamedResponse(Stream.value(utf8.encode(sse)), 200)),
      );
      final events = await client
          .askStream('sys', [(role: 'user', content: 'hi')]).toList();
      expect(events.whereType<TextDelta>().map((e) => e.text).toList(),
          ['Hi', ' friend.']);
    });

    test('emits a tool call event for a functionCall part', () async {
      final sse = [
        'data: {"candidates":[{"content":{"parts":[{"functionCall":{"name":"play_music","args":{"query":"jazz"}}}]}}]}',
        '',
      ].join('\n');
      final client = GeminiClient(
        apiKey: 'k',
        httpClient: MockClient.streaming((req, body) async =>
            http.StreamedResponse(Stream.value(utf8.encode(sse)), 200)),
      );
      final events = await client.askStream('sys', const []).toList();
      final tool = events.whereType<ToolCallEvent>().single;
      expect(tool.name, 'play_music');
      expect(tool.args, {'query': 'jazz'});
    });
  });

  group('Agent67.requestReplyStream', () {
    test('forwards events and sends the new user message as history', () async {
      final llm = _EventFake([TextDelta('Hi'), TextDelta(' there.')]);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);
      final events = await agent.requestReplyStream('hello').toList();
      expect(events.whereType<TextDelta>().map((e) => e.text).toList(),
          ['Hi', ' there.']);
      expect(llm.lastHistory, [(role: 'user', content: 'hello')]);
    });

    test('does not record history on its own', () async {
      final llm = _EventFake([TextDelta('Hi')]);
      final agent = Agent67(systemPrompt: 'sys', llm: llm);
      await agent.requestReplyStream('hello').toList();
      expect(agent.history, isEmpty);
    });
  });
}
