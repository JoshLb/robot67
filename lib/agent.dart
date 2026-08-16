import 'dart:convert';
import 'package:http/http.dart' as http;

// ── Message shape shared by every LlmClient ──────────────────────────────────

typedef ChatMessage = ({String role, String content});

// ── Tool-calling types ────────────────────────────────────────────────────────

/// A provider-agnostic tool definition. `parameters` is a JSON Schema object
/// (lowercase `type` values, e.g. `'object'`/`'string'`) — each LlmClient
/// translates it into its own wire format.
class ToolDef {
  const ToolDef({
    required this.name,
    required this.description,
    required this.parameters,
  });

  final String name;
  final String description;
  final Map<String, dynamic> parameters;
}

/// What an LlmClient hands back for one turn: either plain text to speak, or
/// a request to invoke one of the tools passed to `ask`.
sealed class AgentReply {}

class TextReply extends AgentReply {
  TextReply(this.text);
  final String text;
}

class ToolCallReply extends AgentReply {
  ToolCallReply(this.name, this.args);
  final String name;
  final Map<String, dynamic> args;
}

// ── Streaming events — what askStream yields over one turn ────────────────────

/// One event in a streamed turn: a chunk of spoken text, or a tool call.
sealed class AgentEvent {}

class TextDelta extends AgentEvent {
  TextDelta(this.text);
  final String text;
}

class ToolCallEvent extends AgentEvent {
  ToolCallEvent(this.name, this.args);
  final String name;
  final Map<String, dynamic> args;
}

// ── LlmClient — the model-call seam ───────────────────────────────────────────

abstract class LlmClient {
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  });

  /// Streams a turn as [AgentEvent]s. The default runs the non-streaming [ask]
  /// and emits its result as one event, so any client (and test fake) works
  /// without change. [ClaudeClient] and [GeminiClient] override this with true
  /// token streaming so speech can begin before the whole reply is generated.
  Stream<AgentEvent> askStream(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async* {
    final reply = await ask(systemPrompt, history, tools: tools);
    switch (reply) {
      case TextReply(:final text):
        yield TextDelta(text);
      case ToolCallReply(:final name, :final args):
        yield ToolCallEvent(name, args);
    }
  }
}

// ── ClaudeClient — today's Anthropic Messages API call ───────────────────────

class ClaudeClient extends LlmClient {
  ClaudeClient({
    required this.apiKey,
    this.model = 'claude-haiku-4-5-20251001',
    this.maxTokens = 120,
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final String apiKey;
  final String model;

  /// Output cap. The conversational default is short on purpose; the WS17
  /// rollup client raises it, because a truncated digest line is worse than
  /// a slightly more expensive one.
  final int maxTokens;

  final http.Client _http;

  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    final res = await _http.post(
      Uri.parse('https://api.anthropic.com/v1/messages'),
      headers: {
        'Content-Type': 'application/json',
        'x-api-key': apiKey,
        'anthropic-version': '2023-06-01',
      },
      body: jsonEncode({
        'model': model,
        'max_tokens': maxTokens,
        'system': systemPrompt,
        'messages': history
            .map((m) => {'role': m.role, 'content': m.content})
            .toList(),
        if (tools.isNotEmpty) 'tools': _toolsJson(tools),
      }),
    );

    if (res.statusCode != 200) {
      throw Exception('Claude API ${res.statusCode}: ${res.body}');
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final content = (body['content'] as List).cast<Map<String, dynamic>>();
    for (final block in content) {
      if (block['type'] == 'tool_use') {
        return ToolCallReply(
          block['name'] as String,
          (block['input'] as Map).cast<String, dynamic>(),
        );
      }
    }
    final textBlock = content.firstWhere((b) => b['type'] == 'text');
    return TextReply(textBlock['text'] as String);
  }

  List<Map<String, dynamic>> _toolsJson(List<ToolDef> tools) => tools
      .map((t) => {
            'name': t.name,
            'description': t.description,
            'input_schema': t.parameters,
          })
      .toList();

  @override
  Stream<AgentEvent> askStream(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async* {
    final request =
        http.Request('POST', Uri.parse('https://api.anthropic.com/v1/messages'))
          ..headers.addAll({
            'Content-Type': 'application/json',
            'x-api-key': apiKey,
            'anthropic-version': '2023-06-01',
          })
          ..body = jsonEncode({
            'model': model,
            'max_tokens': maxTokens,
            'stream': true,
            'system': systemPrompt,
            'messages': history
                .map((m) => {'role': m.role, 'content': m.content})
                .toList(),
            if (tools.isNotEmpty) 'tools': _toolsJson(tools),
          });

    final res = await _http.send(request);
    if (res.statusCode != 200) {
      final body = await res.stream.bytesToString();
      throw Exception('Claude API ${res.statusCode}: $body');
    }

    String? toolName;
    final toolJson = StringBuffer();
    var inToolBlock = false;

    await for (final line
        in res.stream.transform(utf8.decoder).transform(const LineSplitter())) {
      if (!line.startsWith('data:')) continue;
      final data = line.substring(5).trim();
      if (data.isEmpty) continue;
      final evt = jsonDecode(data) as Map<String, dynamic>;
      switch (evt['type']) {
        case 'content_block_start':
          final block = evt['content_block'] as Map<String, dynamic>;
          if (block['type'] == 'tool_use') {
            inToolBlock = true;
            toolName = block['name'] as String;
            toolJson.clear();
          }
          break;
        case 'content_block_delta':
          final delta = evt['delta'] as Map<String, dynamic>;
          if (delta['type'] == 'text_delta') {
            yield TextDelta(delta['text'] as String);
          } else if (delta['type'] == 'input_json_delta') {
            toolJson.write(delta['partial_json'] as String);
          }
          break;
        case 'content_block_stop':
          if (inToolBlock && toolName != null) {
            final argsStr = toolJson.toString();
            final args = argsStr.isEmpty
                ? <String, dynamic>{}
                : (jsonDecode(argsStr) as Map).cast<String, dynamic>();
            yield ToolCallEvent(toolName, args);
            inToolBlock = false;
          }
          break;
      }
    }
  }
}

// ── GeminiClient — Google AI (Gemini) generateContent call ───────────────────

class GeminiClient extends LlmClient {
  GeminiClient({
    required this.apiKey,
    this.model = 'gemini-3.5-flash-lite',
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final String apiKey;
  final String model;
  final http.Client _http;

  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async {
    final res = await _http.post(
      Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent',
      ),
      headers: {
        'Content-Type': 'application/json',
        'x-goog-api-key': apiKey,
      },
      body: jsonEncode({
        'systemInstruction': {
          'parts': [
            {'text': systemPrompt},
          ],
        },
        'contents': history
            .map((m) => {
                  'role': m.role == 'assistant' ? 'model' : 'user',
                  'parts': [
                    {'text': m.content},
                  ],
                })
            .toList(),
        'generationConfig': {'maxOutputTokens': 120},
        if (tools.isNotEmpty)
          'tools': [
            {'functionDeclarations': _functionDeclarations(tools)},
          ],
      }),
    );

    if (res.statusCode != 200) {
      throw Exception('Gemini API ${res.statusCode}: ${res.body}');
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final parts = ((body['candidates'] as List).first['content']['parts'] as List)
        .cast<Map<String, dynamic>>();
    for (final part in parts) {
      if (part['functionCall'] != null) {
        final fc = part['functionCall'] as Map<String, dynamic>;
        return ToolCallReply(
          fc['name'] as String,
          (fc['args'] as Map).cast<String, dynamic>(),
        );
      }
    }
    final textPart = parts.firstWhere((p) => p['text'] != null);
    return TextReply(textPart['text'] as String);
  }

  List<Map<String, dynamic>> _functionDeclarations(List<ToolDef> tools) => tools
      .map((t) => {
            'name': t.name,
            'description': t.description,
            'parameters': t.parameters,
          })
      .toList();

  @override
  Stream<AgentEvent> askStream(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
  }) async* {
    final request = http.Request(
      'POST',
      Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/$model:streamGenerateContent?alt=sse',
      ),
    )
      ..headers.addAll({
        'Content-Type': 'application/json',
        'x-goog-api-key': apiKey,
      })
      ..body = jsonEncode({
        'systemInstruction': {
          'parts': [
            {'text': systemPrompt},
          ],
        },
        'contents': history
            .map((m) => {
                  'role': m.role == 'assistant' ? 'model' : 'user',
                  'parts': [
                    {'text': m.content},
                  ],
                })
            .toList(),
        'generationConfig': {'maxOutputTokens': 120},
        if (tools.isNotEmpty)
          'tools': [
            {'functionDeclarations': _functionDeclarations(tools)},
          ],
      });

    final res = await _http.send(request);
    if (res.statusCode != 200) {
      final body = await res.stream.bytesToString();
      throw Exception('Gemini API ${res.statusCode}: $body');
    }

    await for (final line
        in res.stream.transform(utf8.decoder).transform(const LineSplitter())) {
      if (!line.startsWith('data:')) continue;
      final data = line.substring(5).trim();
      if (data.isEmpty) continue;
      final chunk = jsonDecode(data) as Map<String, dynamic>;
      final candidates = chunk['candidates'] as List?;
      if (candidates == null || candidates.isEmpty) continue;
      final content = candidates.first['content'] as Map<String, dynamic>?;
      if (content == null) continue;
      final parts =
          (content['parts'] as List?)?.cast<Map<String, dynamic>>() ?? const [];
      for (final part in parts) {
        if (part['functionCall'] != null) {
          final fc = part['functionCall'] as Map<String, dynamic>;
          yield ToolCallEvent(
            fc['name'] as String,
            ((fc['args'] as Map?) ?? const {}).cast<String, dynamic>(),
          );
        } else if (part['text'] != null) {
          yield TextDelta(part['text'] as String);
        }
      }
    }
  }
}

// ── LlmProvider — which backend Agent67 is currently using ───────────────────

enum LlmProvider { claude, gemini }

LlmClient buildLlmClient(
  LlmProvider provider, {
  required String claudeKey,
  required String geminiKey,
}) {
  switch (provider) {
    case LlmProvider.claude:
      return ClaudeClient(apiKey: claudeKey);
    case LlmProvider.gemini:
      return GeminiClient(apiKey: geminiKey);
  }
}

// ── Agent67 — session-scoped conversation history over any LlmClient ─────────

class Agent67 {
  Agent67({
    required this.systemPrompt,
    required this.llm,
    this.tools = const [],
  });

  final String systemPrompt;
  LlmClient llm;
  final List<ToolDef> tools;

  static const _maxHistoryMessages = 40; // ~20 turns

  final List<ChatMessage> _history = [];

  List<ChatMessage> get history => List.unmodifiable(_history);

  void setLlm(LlmClient newLlm) => llm = newLlm;

  /// Sends one user turn to the model and returns its reply — text or a tool
  /// call. Does not touch history; call [completeTurn] once the actual spoken
  /// text for this turn is known (the reply's own text, or a templated
  /// confirmation built after executing a tool call).
  Future<AgentReply> requestReply(String userText) {
    final turnHistory = [..._history, (role: 'user', content: userText)];
    return llm.ask(systemPrompt, turnHistory, tools: tools);
  }

  /// Streaming counterpart to [requestReply]: forwards the model's [AgentEvent]
  /// stream for the tentative turn history, so the caller can speak sentences
  /// as they arrive. Does not touch stored history — call [completeTurn] once
  /// the actual spoken text is known.
  Stream<AgentEvent> requestReplyStream(String userText) {
    final turnHistory = [..._history, (role: 'user', content: userText)];
    return llm.askStream(systemPrompt, turnHistory, tools: tools);
  }

  /// Records one turn in history: the user's message and whatever text was
  /// actually spoken back. A turn that never completes (requestReply threw,
  /// or the caller's tool execution threw) must not leave a dangling
  /// unanswered message in history to confuse the next turn's context.
  void completeTurn(String userText, String spokenText) {
    _history
      ..add((role: 'user', content: userText))
      ..add((role: 'assistant', content: spokenText));
    if (_history.length > _maxHistoryMessages) {
      _history.removeRange(0, _history.length - _maxHistoryMessages);
    }
  }
}
