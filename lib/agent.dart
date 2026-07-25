import 'dart:convert';
import 'package:http/http.dart' as http;

// ── Message shape shared by every LlmClient ──────────────────────────────────

typedef ChatMessage = ({String role, String content});

// ── LlmClient — the model-call seam ───────────────────────────────────────────

abstract class LlmClient {
  Future<String> ask(String systemPrompt, List<ChatMessage> history);
}

// ── ClaudeClient — today's Anthropic Messages API call ───────────────────────

class ClaudeClient implements LlmClient {
  ClaudeClient({
    required this.apiKey,
    this.model = 'claude-haiku-4-5-20251001',
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final String apiKey;
  final String model;
  final http.Client _http;

  @override
  Future<String> ask(String systemPrompt, List<ChatMessage> history) async {
    final res = await _http.post(
      Uri.parse('https://api.anthropic.com/v1/messages'),
      headers: {
        'Content-Type': 'application/json',
        'x-api-key': apiKey,
        'anthropic-version': '2023-06-01',
      },
      body: jsonEncode({
        'model': model,
        'max_tokens': 120,
        'system': systemPrompt,
        'messages': history
            .map((m) => {'role': m.role, 'content': m.content})
            .toList(),
      }),
    );

    if (res.statusCode != 200) {
      throw Exception('Claude API ${res.statusCode}: ${res.body}');
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    return (body['content'] as List).first['text'] as String;
  }
}

// ── GeminiClient — Google AI (Gemini) generateContent call ───────────────────

class GeminiClient implements LlmClient {
  GeminiClient({
    required this.apiKey,
    this.model = 'gemini-3.5-flash-lite',
    http.Client? httpClient,
  }) : _http = httpClient ?? http.Client();

  final String apiKey;
  final String model;
  final http.Client _http;

  @override
  Future<String> ask(String systemPrompt, List<ChatMessage> history) async {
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
      }),
    );

    if (res.statusCode != 200) {
      throw Exception('Gemini API ${res.statusCode}: ${res.body}');
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    return (body['candidates'] as List).first['content']['parts'].first['text']
        as String;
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
  Agent67({required this.systemPrompt, required this.llm});

  final String systemPrompt;
  LlmClient llm;

  static const _maxHistoryMessages = 40; // ~20 turns

  final List<ChatMessage> _history = [];

  List<ChatMessage> get history => List.unmodifiable(_history);

  void setLlm(LlmClient newLlm) => llm = newLlm;

  /// Runs one conversational turn. On failure, the user turn is not recorded
  /// — a dropped request must not leave a dangling unanswered message in
  /// history to confuse the next turn's context.
  Future<String> ask(String userText) async {
    final turnHistory = [..._history, (role: 'user', content: userText)];
    final reply = await llm.ask(systemPrompt, turnHistory);

    _history
      ..add((role: 'user', content: userText))
      ..add((role: 'assistant', content: reply));
    if (_history.length > _maxHistoryMessages) {
      _history.removeRange(0, _history.length - _maxHistoryMessages);
    }
    return reply;
  }
}
