import 'package:flutter_test/flutter_test.dart';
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
}
