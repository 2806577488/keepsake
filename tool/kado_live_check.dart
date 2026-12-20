// Kado 真实接口冒烟测试（不写入仓库密钥；只读环境变量 KADO_API_KEY）。
//
// 用法（在仓库根目录）：
//   PowerShell: $env:KADO_API_KEY = '<your kado_live key>'
//   dart run tool/kado_live_check.dart
//
// 覆盖：
// - 模型列表；
// - App 实际使用的 OpenAiClient：普通流式、思考流、内置联网、内联 PNG 图片；
// - Chat Completions：函数工具（SSE 分片重组）、json_schema / json_object；
// - Responses API：非流式、SSE、函数工具；
// - Decisions API：noul / choice / score 与内联图片。
//
// 未覆盖：需要真实 offer_id 的转化上报 / claim 验证（不能伪造转化），以及需要
// OAuth Client App 的 PKCE 流程。平台文档不支持或本 App 未使用的音频/图片生成等不计。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:keepsake/core/api/chat_backend.dart';
import 'package:keepsake/core/api/openai_client.dart';
import 'package:keepsake/core/api/provider_models.dart';
import 'package:keepsake/core/chat/attachments.dart';

const String kApiBase = 'https://api.kado.so/v1';
const String kProviderId = 'smoke_7f3a9c1e5b2d4f60';
const String kUserSafetyId = 'keepsake_$kProviderId';
const String kRedPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAAAXNSR0IArs4c6QAAAARnQU1BAACxjwv8YQUAAAAJcEhZcwAADsMAAA7DAcdvqGQAAACMSURBVHhe7dAhAQAADITA7196K0ADEGeQ7LYzawBFkwZQNGkARZMGUDRpAEWTBlA0aQBFkwZQNGkARZMGUDRpAEWTBlA0aQBFkwZQNGkARZMGUDRpAEWTBlA0aQBFkwZQNGkARZMGUDRpAEWTBlA0aQBFkwZQNGkARZMGUDRpAEWTBlA0aQBFE/mA3QNDiOHS/086WQAAAABJRU5ErkJggg==';

late final String apiKey;
late final String runNonce;
late final http.Client httpClient;
final Duration timeout = const Duration(seconds: 120);

int passed = 0;
int failed = 0;
int skipped = 0;

Future<void> main(List<String> args) async {
  apiKey = (Platform.environment['KADO_API_KEY'] ?? '').trim();
  if (apiKey.isEmpty) {
    stderr.writeln('缺少环境变量 KADO_API_KEY（不要把 Key 写进仓库）。');
    exitCode = 2;
    return;
  }
  runNonce = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
  httpClient = http.Client();
  stdout.writeln(
    'Kado live check · ${DateTime.now().toUtc().toIso8601String()} · run=$runNonce',
  );
  try {
    await _check('GET /v1/models', _checkModels);
    await _check('App OpenAiClient · 普通 SSE 流 + usage', _checkAppTextStream);
    await _check('App OpenAiClient · reasoning_effort 思考流', _checkAppThinking);
    await _check('App OpenAiClient · 内置 web_search', _checkAppBuiltInSearch);
    await _check('App OpenAiClient · 内联 PNG 图片', _checkAppInlineImage);
    await _check('Chat Completions · 函数工具（SSE 分片）', _checkStreamingToolCalls);
    await _check(
      'Chat Completions · response_format json_schema',
      _checkJsonSchemaOutput,
    );
    await _check(
      'Chat Completions · response_format json_object',
      _checkJsonObjectOutput,
    );
    await _check('Responses API · 非流式', _checkResponsesNonStream);
    await _check('Responses API · SSE', _checkResponsesStream);
    await _check('Responses API · 函数工具', _checkResponsesTools);
    await _check('Decisions API · noul / choice / score', _checkDecisions);
    await _check('Decisions API · 内联图片 noul', _checkDecisionsImage);
    await _check('Conversions API · 仅错误封套/可达性', _checkEventsValidationOnly);
    _skip('Conversions API · 成功上报与 claim 查询', '需要真实 offer_id 与真实符合条件的转化，不能伪造');
    _skip(
      'OAuth PKCE / External JWKS',
      '需要已注册 Client App / IdP，不在本次 Workspace Key 测试范围',
    );
  } finally {
    httpClient.close();
  }
  stdout.writeln('');
  stdout.writeln('SUMMARY: PASS=$passed FAIL=$failed SKIP=$skipped');
  if (failed > 0) exitCode = 1;
}

Future<void> _check(String name, Future<String> Function() body) async {
  final watch = Stopwatch()..start();
  try {
    final detail = await body();
    passed++;
    stdout.writeln('PASS  $name  (${watch.elapsedMilliseconds}ms)');
    if (detail.trim().isNotEmpty) {
      stdout.writeln('      ${_oneLine(_safe(detail), 360)}');
    }
  } catch (error) {
    failed++;
    stdout.writeln('FAIL  $name  (${watch.elapsedMilliseconds}ms)');
    stdout.writeln(
      '      ${_safe(error.toString()).replaceAll(RegExp(r'\s+'), ' ').trim()}',
    );
  }
}

void _skip(String name, String reason) {
  skipped++;
  stdout.writeln('SKIP  $name');
  stdout.writeln('      $reason');
}

String _safe(String text) => text.replaceAll(apiKey, '***');

String _oneLine(String text, int maxLength) {
  final clean = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  return clean.length <= maxLength
      ? clean
      : '${clean.substring(0, maxLength)}…';
}

String _bodySnippet(Object? body) {
  final text = body is String ? body : jsonEncode(body);
  return _safe(text.length <= 700 ? text : '${text.substring(0, 700)}…');
}

void _require(bool condition, String message) {
  if (!condition) throw StateError(message);
}

Future<_JsonReply> _postJson(
  String path,
  Map<String, Object?> body, {
  Map<String, String> headers = const <String, String>{},
}) async {
  final response = await httpClient
      .post(
        Uri.parse('$kApiBase$path'),
        headers: <String, String>{
          'authorization': 'Bearer $apiKey',
          'content-type': 'application/json',
          'accept': 'application/json',
          ...headers,
        },
        body: jsonEncode(body),
      )
      .timeout(timeout);
  Map<String, Object?>? decoded;
  try {
    final value = jsonDecode(response.body);
    if (value is Map) decoded = Map<String, Object?>.from(value);
  } catch (_) {}
  return _JsonReply(response.statusCode, decoded, response.body);
}

Future<_SseReply> _postSse(
  String path,
  Map<String, Object?> body, {
  Map<String, String> headers = const <String, String>{},
}) async {
  final request = http.Request('POST', Uri.parse('$kApiBase$path'))
    ..headers.addAll(<String, String>{
      'authorization': 'Bearer $apiKey',
      'content-type': 'application/json',
      'accept': 'text/event-stream',
      ...headers,
    })
    ..body = jsonEncode(body);
  final response = await httpClient.send(request).timeout(timeout);
  final raw = await response.stream
      .transform(utf8.decoder)
      .join()
      .timeout(timeout);
  return _SseReply(
    response.statusCode,
    response.headers['content-type'] ?? '',
    raw,
  );
}

List<Map<String, Object?>> _sseJsonEvents(String raw) {
  final events = <Map<String, Object?>>[];
  for (final line in const LineSplitter().convert(raw)) {
    final trimmed = line.trim();
    if (!trimmed.startsWith('data:')) continue;
    final data = trimmed.substring(5).trim();
    if (data.isEmpty || data == '[DONE]') continue;
    try {
      final decoded = jsonDecode(data);
      if (decoded is Map) events.add(Map<String, Object?>.from(decoded));
    } catch (_) {
      // 忽略非 JSON 的注释/心跳。
    }
  }
  return events;
}

AiProvider _kadoProvider() => AiProvider(
  id: kProviderId,
  presetId: presetKadoId,
  name: 'Kado',
  baseUrl: kKadoBaseUrl,
  apiKey: apiKey,
  model: kKadoDefaultModel,
  supportsThinking: true,
  supportsSearch: true,
  supportsImages: true,
);

Future<List<ChatEvent>> _collectAppEvents(ChatRequest request) async {
  final backend = OpenAiClient(provider: request.provider);
  try {
    final events = <ChatEvent>[];
    await for (final event in backend.streamChat(request).timeout(timeout)) {
      events.add(event);
    }
    return events;
  } finally {
    backend.dispose();
  }
}

String _textOf(List<ChatEvent> events) =>
    events.whereType<TextDelta>().map((event) => event.text).join();

String _thinkingOf(List<ChatEvent> events) =>
    events.whereType<ThinkingDelta>().map((event) => event.text).join();

UsageDelta _usageOf(List<ChatEvent> events) {
  var total = UsageDelta.zero;
  for (final event in events.whereType<Usage>()) {
    total = total + event.usage;
  }
  return total;
}

Future<String> _checkModels() async {
  final response = await httpClient
      .get(
        Uri.parse('$kApiBase/models'),
        headers: <String, String>{
          'authorization': 'Bearer $apiKey',
          'accept': 'application/json',
        },
      )
      .timeout(timeout);
  _require(
    response.statusCode == 200,
    'HTTP ${response.statusCode}: ${_bodySnippet(response.body)}',
  );
  final decoded = jsonDecode(response.body);
  _require(decoded is Map, '响应不是 JSON 对象：${_bodySnippet(response.body)}');
  final data = decoded['data'];
  _require(data is List, '缺少 data[]：${_bodySnippet(response.body)}');
  final ids = <String>[
    for (final item in data)
      if (item is Map && item['id'] != null) item['id'].toString(),
  ];
  _require(ids.contains(kKadoDefaultModel), '模型列表缺少 kado：$ids');
  return 'models=$ids';
}

Future<String> _checkAppTextStream() async {
  final provider = _kadoProvider();
  final events = await _collectAppEvents(
    ChatRequest(
      provider: provider,
      messages: <ChatTurn>[
        ChatTurn.user('Reply with exactly KADO_APP_OK. Request tag: $runNonce'),
      ],
      maxTokens: 128,
    ),
  );
  final text = _textOf(events);
  final usage = _usageOf(events);
  final done = events.whereType<Done>().toList();
  _require(text.contains('KADO_APP_OK'), '正文未包含 KADO_APP_OK：$text');
  _require(usage.inputTokens > 0 && usage.outputTokens > 0, 'usage 为空：$usage');
  _require(done.isNotEmpty && done.last.finishReason == 'stop', '结束原因异常：$done');
  _require(_thinkingOf(events).isEmpty, '未请求思考却收到 ThinkingDelta');
  return 'text="$text" usage=in:${usage.inputTokens}/out:${usage.outputTokens}';
}

Future<String> _checkAppThinking() async {
  final provider = _kadoProvider();
  final events = await _collectAppEvents(
    ChatRequest(
      provider: provider,
      thinking: true,
      thinkingLevel: '中',
      maxTokens: 2048,
      messages: <ChatTurn>[
        ChatTurn.user(
          'Think step by step, then answer: how many prime numbers are strictly between 20 and 40? '
          'End with "Answer: <number>". Request tag: $runNonce',
        ),
      ],
    ),
  );
  final thinking = _thinkingOf(events);
  final text = _textOf(events);
  _require(thinking.trim().isNotEmpty, '没有收到 reasoning_content（ThinkingDelta）');
  _require(text.contains('4'), '最终正文未给出 4：$text');
  _require(events.whereType<Done>().isNotEmpty, '没有 Done 事件');
  return 'reasoning=${thinking.length} chars; text="$text"';
}

Future<String> _checkAppBuiltInSearch() async {
  final provider = _kadoProvider();
  final events = await _collectAppEvents(
    ChatRequest(
      provider: provider,
      search: true,
      messages: <ChatTurn>[
        ChatTurn.user(
          'Use web search to find one current technology headline. '
          'Include at least one full source URL (https://...). Request tag: $runNonce',
        ),
      ],
    ),
  );
  final text = _textOf(events);
  _require(text.trim().isNotEmpty, '正文为空');
  _require(RegExp(r'https?://').hasMatch(text), '回答没有来源 URL：$text');
  return 'text="$text"';
}

Future<String> _checkAppInlineImage() async {
  final directory = Directory.systemTemp.createTempSync('keepsake_kado_live_');
  try {
    final file = File('${directory.path}/red.png')
      ..writeAsBytesSync(base64Decode(kRedPngBase64));
    final provider = _kadoProvider();
    final attachment = Attachment(
      id: 'live-red-png',
      fileName: 'red.png',
      mime: 'image/png',
      path: file.path,
    );
    final events = await _collectAppEvents(
      ChatRequest(
        provider: provider,
        maxTokens: 64,
        messages: <ChatTurn>[
          ChatTurn.user(
            'What is the dominant colour of this image? Reply with one word. '
            'Request tag: $runNonce',
            attachments: <Attachment>[attachment],
          ),
        ],
      ),
    );
    final text = _textOf(events);
    _require(text.toLowerCase().contains('red'), '模型没有识别出红色：$text');
    return 'text="$text"';
  } finally {
    if (directory.existsSync()) directory.deleteSync(recursive: true);
  }
}

Map<String, Object?> _toolDefinition() => <String, Object?>{
  'type': 'function',
  'function': <String, Object?>{
    'name': 'get_weather_for_city',
    'description': 'Get the weather for a city. Always call this tool when asked about weather.',
    'parameters': <String, Object?>{
      'type': 'object',
      'properties': <String, Object?>{
        'city': <String, Object?>{'type': 'string'},
      },
      'required': <String>['city'],
    },
  },
};

Future<String> _checkStreamingToolCalls() async {
  final reply = await _postSse(
    '/chat/completions',
    <String, Object?>{
      'model': kKadoDefaultModel,
      'safety_identifier': kUserSafetyId,
      'stream': true,
      'messages': <Map<String, Object?>>[
        <String, Object?>{
          'role': 'user',
          'content':
              'What is the weather in Paris? You must call get_weather_for_city. '
              'Request tag: $runNonce',
        },
      ],
      'tools': <Object?>[_toolDefinition()],
      'tool_choice': 'auto',
    },
    headers: <String, String>{'x-kado-web-search': 'off'},
  );
  _require(
    reply.statusCode == 200,
    'HTTP ${reply.statusCode}: ${_bodySnippet(reply.raw)}',
  );
  _require(
    reply.contentType.contains('text/event-stream'),
    '不是 SSE：${reply.contentType}',
  );
  final names = <int, String>{};
  final arguments = <int, String>{};
  String? finishReason;
  for (final event in _sseJsonEvents(reply.raw)) {
    final choices = event['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) continue;
    final choice = Map<String, Object?>.from(choices.first as Map);
    finishReason = choice['finish_reason']?.toString() ?? finishReason;
    final delta = choice['delta'];
    if (delta is! Map) continue;
    final toolCalls = delta['tool_calls'];
    if (toolCalls is! List) continue;
    for (final rawCall in toolCalls) {
      if (rawCall is! Map) continue;
      final index = (rawCall['index'] as num?)?.toInt() ?? 0;
      final function = rawCall['function'];
      if (function is! Map) continue;
      final name = function['name'];
      if (name is String && name.isNotEmpty) {
        names[index] = '${names[index] ?? ''}$name';
      }
      final args = function['arguments'];
      if (args is String && args.isNotEmpty) {
        arguments[index] = '${arguments[index] ?? ''}$args';
      }
    }
  }
  _require(finishReason == 'tool_calls', 'finish_reason=$finishReason；未触发工具调用');
  _require(names.isNotEmpty, 'SSE 里没有工具调用分片');
  final firstIndex = names.keys.toList()..sort();
  final index = firstIndex.first;
  final args = arguments[index] ?? '';
  Object? parsed;
  try {
    parsed = jsonDecode(args);
  } catch (_) {}
  _require(
    parsed is Map && parsed['city'] == 'Paris',
    '工具参数不完整：name=${names[index]} args=$args',
  );
  return 'name=${names[index]} arguments=$args';
}

Future<String> _checkJsonSchemaOutput() async {
  final reply = await _postJson(
    '/chat/completions',
    <String, Object?>{
      'model': kKadoDefaultModel,
      'safety_identifier': kUserSafetyId,
      'messages': <Map<String, Object?>>[
        <String, Object?>{
          'role': 'user',
          'content':
              'Return the colour blue and the number 2 in the required JSON shape. '
              'Request tag: $runNonce',
        },
      ],
      'response_format': <String, Object?>{
        'type': 'json_schema',
        'json_schema': <String, Object?>{
          'name': 'color_answer',
          'strict': true,
          'schema': <String, Object?>{
            'type': 'object',
            'properties': <String, Object?>{
              'color': <String, Object?>{'type': 'string'},
              'count': <String, Object?>{'type': 'integer'},
            },
            'required': <String>['color', 'count'],
            'additionalProperties': false,
          },
        },
      },
    },
    headers: <String, String>{'x-kado-web-search': 'off'},
  );
  _require(
    reply.statusCode == 200,
    'HTTP ${reply.statusCode}: ${_bodySnippet(reply.raw)}',
  );
  final content = _messageContent(reply.body);
  Object? parsed;
  try {
    parsed = jsonDecode(content);
  } catch (_) {}
  final decoded = parsed is Map ? Map<String, Object?>.from(parsed) : null;
  _require(decoded != null, '返回不是 JSON：$content');
  _require(
    decoded!['color'] == 'blue' && decoded['count'] == 2,
    'JSON 不符合预期：$content',
  );
  return 'content=$content';
}

Future<String> _checkJsonObjectOutput() async {
  final reply = await _postJson(
    '/chat/completions',
    <String, Object?>{
      'model': kKadoDefaultModel,
      'safety_identifier': kUserSafetyId,
      'messages': <Map<String, Object?>>[
        <String, Object?>{
          'role': 'user',
          'content':
              'Return a JSON object with a single key "answer" whose value is "ok". '
              'Request tag: $runNonce',
        },
      ],
      'response_format': <String, Object?>{'type': 'json_object'},
    },
    headers: <String, String>{'x-kado-web-search': 'off'},
  );
  _require(
    reply.statusCode == 200,
    'HTTP ${reply.statusCode}: ${_bodySnippet(reply.raw)}',
  );
  final content = _messageContent(reply.body);
  Object? parsed;
  try {
    parsed = jsonDecode(content);
  } catch (_) {}
  _require(parsed is Map && parsed['answer'] == 'ok', 'JSON 不符合预期：$content');
  return 'content=$content';
}

String _messageContent(Map<String, Object?>? body) {
  final choices = body?['choices'];
  if (choices is List && choices.isNotEmpty && choices.first is Map) {
    final message = (choices.first as Map)['message'];
    if (message is Map) return '${message['content'] ?? ''}';
  }
  throw StateError('聊天响应缺少 choices[0].message.content：${_bodySnippet(body)}');
}

Future<String> _checkResponsesNonStream() async {
  final reply = await _postJson('/responses', <String, Object?>{
    'model': kKadoDefaultModel,
    'safety_identifier': kUserSafetyId,
    'store': false,
    'max_output_tokens': 128,
    'input': 'Reply with exactly RESP_OK. Request tag: $runNonce',
  });
  _require(
    reply.statusCode == 200,
    'HTTP ${reply.statusCode}: ${_bodySnippet(reply.raw)}',
  );
  _require(
    reply.body?['object'] == 'response',
    'object=${reply.body?['object']}',
  );
  final text = _responsesText(reply.body);
  _require(text.contains('RESP_OK'), 'output_text 不符合预期：$text');
  return 'status=${reply.body?['status']} text="$text"';
}

Future<String> _checkResponsesStream() async {
  final reply = await _postSse('/responses', <String, Object?>{
    'model': kKadoDefaultModel,
    'safety_identifier': kUserSafetyId,
    'store': false,
    'max_output_tokens': 128,
    'stream': true,
    'input': 'Reply with exactly RESP_STREAM_OK. Request tag: $runNonce',
  });
  _require(
    reply.statusCode == 200,
    'HTTP ${reply.statusCode}: ${_bodySnippet(reply.raw)}',
  );
  _require(
    reply.contentType.contains('text/event-stream'),
    '不是 SSE：${reply.contentType}',
  );
  final events = _sseJsonEvents(reply.raw);
  final types = <String>{
    for (final event in events)
      if (event['type'] != null) event['type'].toString(),
  };
  _require(
    types.contains('response.output_text.delta'),
    '缺少 response.output_text.delta：$types',
  );
  _require(
    types.contains('response.completed'),
    '缺少 response.completed：$types',
  );
  final deltas = StringBuffer();
  for (final event in events) {
    if (event['type'] == 'response.output_text.delta' &&
        event['delta'] is String) {
      deltas.write(event['delta']);
    }
  }
  var text = deltas.toString();
  if (text.isEmpty) {
    for (final event in events.where(
      (e) => e['type'] == 'response.completed',
    )) {
      final response = event['response'];
      if (response is Map) {
        text = _responsesText(Map<String, Object?>.from(response));
      }
    }
  }
  _require(text.contains('RESP_STREAM_OK'), '流式 output_text 不符合预期：$text');
  return 'events=${events.length}; text="$text"';
}

String _responsesText(Map<String, Object?>? body) {
  final output = body?['output'];
  final buffer = StringBuffer();
  if (output is List) {
    for (final item in output) {
      if (item is! Map) continue;
      final content = item['content'];
      if (content is! List) continue;
      for (final part in content) {
        if (part is Map &&
            part['type'] == 'output_text' &&
            part['text'] is String) {
          buffer.write(part['text']);
        }
      }
    }
  }
  final outputText = body?['output_text'];
  if (buffer.isEmpty && outputText is String) return outputText;
  return buffer.toString();
}

Future<String> _checkResponsesTools() async {
  final reply = await _postJson('/responses', <String, Object?>{
    'model': kKadoDefaultModel,
    'safety_identifier': kUserSafetyId,
    'store': false,
    'input':
        'What is the weather in Paris? You must call get_weather_for_city. '
        'Request tag: $runNonce',
    'tools': <Map<String, Object?>>[
      <String, Object?>{
        'type': 'function',
        'name': 'get_weather_for_city',
        'description': 'Get the weather for a city. Always call this tool when asked about weather.',
        'parameters': <String, Object?>{
          'type': 'object',
          'properties': <String, Object?>{
            'city': <String, Object?>{'type': 'string'},
          },
          'required': <String>['city'],
        },
      },
    ],
  });
  _require(
    reply.statusCode == 200,
    'HTTP ${reply.statusCode}: ${_bodySnippet(reply.raw)}',
  );
  final output = reply.body?['output'];
  Map<String, Object?>? call;
  if (output is List) {
    for (final item in output) {
      if (item is Map && item['type'] == 'function_call') {
        call = Map<String, Object?>.from(item);
        break;
      }
    }
  }
  _require(call != null, 'output 中没有 function_call：${_bodySnippet(reply.raw)}');
  final toolCall = call!;
  _require(
    toolCall['name'] == 'get_weather_for_city',
    '函数名不符：${toolCall['name']}',
  );
  Object? args;
  try {
    args = jsonDecode('${toolCall['arguments'] ?? ''}');
  } catch (_) {}
  _require(
    args is Map && args['city'] == 'Paris',
    'arguments 不符合预期：${toolCall['arguments']}',
  );
  return 'function_call ${toolCall['name']} arguments=${toolCall['arguments']}';
}

Future<String> _checkDecisions() async {
  final reply = await _postJson('/decisions', <String, Object?>{
    'model': 'kado-decisions',
    'safety_identifier': kUserSafetyId,
    'state': <String, Object?>{
      'message':
          'I was charged twice on invoice #INV-8492. Request tag: $runNonce',
      'plan': 'pro',
    },
    'questions': <String, Object?>{
      'is_urgent': <String, Object?>{
        'type': 'noul',
        'instructions': 'Does this message describe a billing dispute requiring immediate escalation?',
      },
      'department': <String, Object?>{
        'type': 'choice',
        'instructions': 'Which team should handle this request?',
        'criteria': <String, Object?>{
          'billing': 'Double charges, refunds, and invoice issues',
          'support': 'Product bugs and account troubleshooting',
          'general': 'General questions or feedback',
        },
      },
      'severity': <String, Object?>{
        'type': 'score',
        'instructions': 'Rate the urgency of this issue from low to high.',
        'criteria': <String>[
          'Low priority or cosmetic',
          'Moderate inconvenience',
          'Critical billing or service impact',
        ],
      },
    },
  });
  _require(
    reply.statusCode == 200,
    'HTTP ${reply.statusCode}: ${_bodySnippet(reply.raw)}',
  );
  final answers = reply.body?['answers'];
  _require(answers is Map, '缺少 answers：${_bodySnippet(reply.raw)}');
  final answerMap = Map<String, Object?>.from(answers as Map);
  final urgent = answerMap['is_urgent'];
  final department = answerMap['department'];
  final severity = answerMap['severity'];
  _require(urgent is Map && urgent['noul'] is num, 'noul 响应异常：$urgent');
  final urgentMap = Map<String, Object?>.from(urgent as Map);
  final noul = (urgentMap['noul'] as num).toDouble();
  _require(noul >= 0 && noul <= 1, 'noul 超出 0..1：$noul');
  _require(
    department is Map && department['choice'] is String,
    'choice 响应异常：$department',
  );
  final departmentMap = Map<String, Object?>.from(department as Map);
  final choice = departmentMap['choice'] as String;
  _require(
    <String>{'billing', 'support', 'general'}.contains(choice),
    'choice 不在候选内：$choice',
  );
  _require(severity is Map && severity['score'] is num, 'score 响应异常：$severity');
  final severityMap = Map<String, Object?>.from(severity as Map);
  return 'noul=$noul choice=$choice score=${severityMap['score']}';
}

Future<String> _checkDecisionsImage() async {
  final reply = await _postJson('/decisions', <String, Object?>{
    'model': 'kado-decisions',
    'safety_identifier': kUserSafetyId,
    'state': 'Customer photo: image:red.png. Request tag: $runNonce',
    'assets': <String, Object?>{
      'red.png': <String, Object?>{
        'type': 'image',
        'format': 'png',
        'data_base64': kRedPngBase64,
      },
    },
    'questions': <String, Object?>{
      'is_red': <String, Object?>{
        'type': 'noul',
        'instructions': 'Is the main colour of this image red?',
      },
    },
  });
  _require(
    reply.statusCode == 200,
    'HTTP ${reply.statusCode}: ${_bodySnippet(reply.raw)}',
  );
  final answers = reply.body?['answers'];
  _require(
    answers is Map && answers['is_red'] is Map,
    '缺少 answers.is_red：${_bodySnippet(reply.raw)}',
  );
  final answerMap = Map<String, Object?>.from(answers as Map);
  final value = (answerMap['is_red'] as Map)['noul'];
  _require(value is num && value > 0.5, '图片决策概率异常：$value');
  return 'is_red.noul=$value';
}

Future<String> _checkEventsValidationOnly() async {
  final reply = await _postJson(
    '/events',
    <String, Object?>{},
    headers: <String, String>{'Idempotency-Key': 'keepsake-smoke-$runNonce'},
  );
  _require(
    reply.statusCode == 400,
    '期望 400 校验错误，实际 ${reply.statusCode}: ${_bodySnippet(reply.raw)}',
  );
  final error = reply.body?['error'];
  _require(
    error is Map && error['message'] != null,
    '错误封套异常：${_bodySnippet(reply.raw)}',
  );
  final errorMap = Map<String, Object?>.from(error as Map);
  return 'invalid body -> 400 ${errorMap['message']}';
}

final class _JsonReply {
  const _JsonReply(this.statusCode, this.body, this.raw);

  final int statusCode;
  final Map<String, Object?>? body;
  final String raw;
}

final class _SseReply {
  const _SseReply(this.statusCode, this.contentType, this.raw);

  final int statusCode;
  final String contentType;
  final String raw;
}
