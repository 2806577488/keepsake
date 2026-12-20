import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:keepsake/core/api/chat_backend.dart';
import 'package:keepsake/core/api/model_list.dart';
import 'package:keepsake/core/api/openai_client.dart';
import 'package:keepsake/core/api/provider_models.dart';
import 'package:keepsake/core/chat/attachments.dart';

AiProvider _kado({String id = 'p-kado', String baseUrl = kKadoBaseUrl}) =>
    AiProvider(
      id: id,
      presetId: presetKadoId,
      name: 'Kado',
      baseUrl: baseUrl,
      apiKey: 'kado_live_test_key',
      model: kKadoDefaultModel,
      supportsThinking: true,
      supportsSearch: true,
      supportsImages: true,
    );

AiProvider _deepSeek() => const AiProvider(
  id: 'p-deepseek',
  presetId: presetDeepSeekId,
  name: 'DeepSeek（官方）',
  baseUrl: 'https://api.deepseek.com',
  apiKey: 'sk-test',
  model: 'deepseek-flash',
  supportsThinking: true,
  supportsSearch: true,
  supportsFiles: true,
);

String _sse(List<Map<String, Object?>> chunks) =>
    '${chunks.map((chunk) => 'data: ${jsonEncode(chunk)}\n\n').join()}'
    'data: [DONE]\n\n';

String _textSse({
  String text = 'KADO_STREAM_OK',
  String? reasoning,
  int promptTokens = 10,
  int completionTokens = 2,
}) {
  final chunks = <Map<String, Object?>>[
    <String, Object?>{
      'choices': <Object?>[
        <String, Object?>{
          'index': 0,
          'delta': <String, Object?>{'role': 'assistant', 'content': ''},
          'finish_reason': null,
        },
      ],
    },
  ];
  if (reasoning != null) {
    chunks.add(<String, Object?>{
      'choices': <Object?>[
        <String, Object?>{
          'index': 0,
          'delta': <String, Object?>{'reasoning_content': reasoning},
          'finish_reason': null,
        },
      ],
    });
  }
  final middle = text.length ~/ 2;
  for (final piece in <String>[
    text.substring(0, middle),
    text.substring(middle),
  ]) {
    chunks.add(<String, Object?>{
      'choices': <Object?>[
        <String, Object?>{
          'index': 0,
          'delta': <String, Object?>{'content': piece},
          'finish_reason': null,
        },
      ],
    });
  }
  chunks.add(<String, Object?>{
    'choices': <Object?>[
      <String, Object?>{
        'index': 0,
        'delta': <String, Object?>{},
        'finish_reason': 'stop',
      },
    ],
  });
  chunks.add(<String, Object?>{
    'choices': <Object?>[],
    'usage': <String, Object?>{
      'prompt_tokens': promptTokens,
      'completion_tokens': completionTokens,
      'total_tokens': promptTokens + completionTokens,
    },
  });
  return _sse(chunks);
}

http.StreamedResponse _sseResponse(String body) => http.StreamedResponse(
  Stream<List<int>>.value(utf8.encode(body)),
  200,
  headers: <String, String>{'content-type': 'text/event-stream'},
);

Future<List<ChatEvent>> _collect(
  OpenAiClient client,
  ChatRequest request,
) async {
  final events = <ChatEvent>[];
  await for (final event in client.streamChat(request)) {
    events.add(event);
  }
  return events;
}

void main() {
  group('Kado 预设与能力位', () {
    test('内置预设：Kado 排在 DeepSeek 之后，DeepSeek 仍是默认平台', () {
      expect(providerPresets.length, 14);
      expect(providerPresets.map((p) => p.id).toSet().length, 14);
      expect(providerPresets.first.id, presetDeepSeekId);
      expect(providerPresets[1].id, presetKadoId);

      final kado = presetById(presetKadoId)!;
      expect(kado.name, 'Kado');
      expect(kado.baseUrl, 'https://api.kado.so/v1');
      expect(kado.kind, ProviderKind.openai);
      expect(kado.models, <String>['kado']);
      expect(kado.defaultModel, 'kado');
      expect(kado.supportsThinking, isTrue);
      expect(kado.supportsSearch, isTrue);
      expect(kado.supportsImages, isTrue);
      expect(kado.supportsFiles, isFalse);
      expect(kado.supportsAsr, isFalse);
      expect(kado.supportsTts, isFalse);
      expect(kado.isCustom, isFalse);
      expect(kado.hasAnthropicProtocol, isFalse);

      final preview = providerRequestUrlPreview(kado.baseUrl, kado.kind);
      expect(preview, 'https://api.kado.so/v1/chat/completions');
    });

    test('providerFromPreset / JSON 往返保留 supports_images 等能力位', () {
      final kado = presetById(presetKadoId)!;
      final provider = providerFromPreset(kado, apiKey: 'kado_live_test_key');
      expect(provider.presetId, presetKadoId);
      expect(provider.baseUrl, kKadoBaseUrl);
      expect(provider.model, 'kado');
      expect(provider.supportsImages, isTrue);
      expect(provider.supportsFiles, isFalse);
      expect(provider.supportsThinking, isTrue);
      expect(provider.supportsSearch, isTrue);
      expect(provider.isReady, isTrue);
      expect(isKadoProvider(provider), isTrue);
      expect(providerSupportsAttachments(provider), isTrue);

      final restored = AiProvider.fromJson(provider.toJson());
      expect(restored.supportsImages, isTrue);
      expect(restored.supportsFiles, isFalse);
      expect(restored.presetId, presetKadoId);
      expect(restored.baseUrl, kKadoBaseUrl);

      // 旧的本机配置没有 supports_images 字段时，用内置预设补齐。
      final legacy = AiProvider.fromJson(<String, Object?>{
        'id': 'legacy-kado',
        'preset_id': presetKadoId,
        'name': 'Kado',
        'base_url': kKadoBaseUrl,
        'api_key': 'kado_live_test_key',
        'model': 'kado',
        'kind': 'openai',
      });
      expect(legacy.supportsImages, isTrue);
      expect(legacy.supportsThinking, isTrue);
      expect(legacy.supportsSearch, isTrue);
    });

    test('Kado 识别：内置预设（含改地址代理）或官方域名的自定义平台', () {
      expect(isKadoBaseUrl('https://api.kado.so/v1'), isTrue);
      expect(isKadoBaseUrl('https://api.kado.so/v1/'), isTrue);
      expect(isKadoBaseUrl('https://api.deepseek.com'), isFalse);
      expect(isKadoBaseUrl(''), isFalse);
      expect(
        isKadoProvider(_kado(baseUrl: 'https://proxy.example.com/v1')),
        isTrue,
      );
      expect(
        isKadoProvider(
          AiProvider(
            id: 'custom',
            presetId: presetCustomOpenAiId,
            name: '自定义',
            baseUrl: 'https://api.kado.so/v1',
            model: 'kado',
          ),
        ),
        isTrue,
      );
      expect(isKadoProvider(_deepSeek()), isFalse);
    });
  });

  group('Kado Chat Completions 请求体', () {
    test('普通请求：带稳定 safety_identifier、无 DeepSeek thinking / 服务端工具', () {
      final provider = _kado();
      final backend = OpenAiClient(provider: provider);
      final body = backend.buildRequestBody(
        ChatRequest(
          provider: provider,
          systemPrompt: 'sys',
          messages: <ChatTurn>[ChatTurn.user('你好')],
        ),
      );

      expect(body['model'], 'kado');
      expect(body['stream'], isTrue);
      expect(body['stream_options'], <String, Object?>{'include_usage': true});
      expect(body['safety_identifier'], 'keepsake_p-kado');
      expect(body.containsKey('thinking'), isFalse);
      expect(body.containsKey('reasoning_effort'), isFalse);
      expect(body.containsKey('tools'), isFalse);
      final messages = (body['messages'] as List).cast<Map<String, Object?>>();
      expect(messages.first['role'], 'system');
      expect(messages.last, <String, Object?>{'role': 'user', 'content': '你好'});

      // 同一平台实例跨请求稳定，不同实例不同。
      final again = backend.buildRequestBody(
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[ChatTurn.user('再来一次')],
        ),
      );
      expect(again['safety_identifier'], body['safety_identifier']);
      final other = _kado(id: 'p-kado-2');
      final otherBody = OpenAiClient(provider: other).buildRequestBody(
        ChatRequest(provider: other, messages: <ChatTurn>[ChatTurn.user('hi')]),
      );
      expect(otherBody['safety_identifier'], 'keepsake_p-kado-2');
      expect(otherBody['safety_identifier'], isNot(body['safety_identifier']));
    });

    test('思考：只发 reasoning_effort（低→low / 中→high / 高→max），绝不发 thinking', () {
      final provider = _kado();
      final backend = OpenAiClient(provider: provider);
      const expected = <String, String>{'低': 'low', '中': 'high', '高': 'max'};
      for (final entry in expected.entries) {
        final body = backend.buildRequestBody(
          ChatRequest(
            provider: provider,
            messages: <ChatTurn>[ChatTurn.user('想一想')],
            thinking: true,
            thinkingLevel: entry.key,
          ),
        );
        expect(body['reasoning_effort'], entry.value, reason: entry.key);
        expect(body.containsKey('thinking'), isFalse);
        expect(body.containsKey('reasoning'), isFalse);
      }
    });

    test('内置搜索：开启时不声明任何 tools，关闭时也不声明', () {
      final provider = _kado();
      final backend = OpenAiClient(provider: provider);
      for (final enabled in <bool>[true, false]) {
        final body = backend.buildRequestBody(
          ChatRequest(
            provider: provider,
            messages: <ChatTurn>[ChatTurn.user('今天有什么新闻？')],
            search: enabled,
          ),
        );
        expect(body.containsKey('tools'), isFalse, reason: 'search=$enabled');
        expect(body.toString(), isNot(contains('deepseek_web_search')));
        expect(body.toString(), isNot(contains('deepseek_read_url')));
      }
    });

    test('metadata / max_tokens / stop 原样透传', () {
      final provider = _kado();
      final body = OpenAiClient(provider: provider).buildRequestBody(
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[ChatTurn.user('hi')],
          maxTokens: 256,
          stop: <String>['END'],
          metadata: <String, Object?>{
            'city': 'Shanghai',
            'timezone': 'Asia/Shanghai',
          },
        ),
      );
      expect(body['max_tokens'], 256);
      expect(body['stop'], <String>['END']);
      expect(body['metadata'], <String, Object?>{
        'city': 'Shanghai',
        'timezone': 'Asia/Shanghai',
      });
    });

    test('不破坏 DeepSeek：仍发 thinking（显式 disabled）与 DeepSeek 服务端工具', () {
      final provider = _deepSeek();
      final backend = OpenAiClient(provider: provider);
      final off = backend.buildRequestBody(
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[ChatTurn.user('hi')],
        ),
      );
      expect(off['thinking'], <String, Object?>{'type': 'disabled'});
      expect(off.containsKey('safety_identifier'), isFalse);
      final on = backend.buildRequestBody(
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[ChatTurn.user('hi')],
          thinking: true,
          thinkingLevel: '高',
        ),
      );
      expect(on['thinking'], <String, Object?>{'type': 'enabled'});
      expect(on['reasoning_effort'], 'max');
      final search = backend.buildRequestBody(
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[ChatTurn.user('hi')],
          search: true,
        ),
      );
      expect(jsonEncode(search['tools']), contains('deepseek_web_search'));
    });
  });

  group('Kado 请求头 / SSE / 用量', () {
    test('关闭搜索发 x-kado-web-search: off；开启搜索不发该头；流式正文/用量正常', () async {
      final provider = _kado();
      final headers = <Map<String, String>>[];
      final bodies = <Map<String, Object?>>[];
      final client = MockClient.streaming((request, bodyStream) async {
        headers.add(Map<String, String>.from(request.headers));
        bodies.add(
          Map<String, Object?>.from(
            jsonDecode(utf8.decode(await bodyStream.toBytes())) as Map,
          ),
        );
        return _sseResponse(_textSse());
      });
      final backend = OpenAiClient(
        provider: provider,
        clientFactory: () => client,
      );

      for (final search in <bool>[false, true]) {
        final events = await _collect(
          backend,
          ChatRequest(
            provider: provider,
            messages: <ChatTurn>[ChatTurn.user('search=$search')],
            search: search,
          ),
        );
        expect(
          events.whereType<TextDelta>().map((e) => e.text).join(),
          'KADO_STREAM_OK',
        );
        expect(events.whereType<Done>().single.finishReason, 'stop');
        final usage = events.whereType<Usage>().single.usage;
        expect(usage.inputTokens, 10);
        expect(usage.outputTokens, 2);
      }

      expect(headers[0]['authorization'], 'Bearer kado_live_test_key');
      expect(headers[0]['x-kado-web-search'], 'off');
      expect(headers[1].containsKey('x-kado-web-search'), isFalse);
      for (final body in bodies) {
        expect(body['model'], 'kado');
        expect(body['safety_identifier'], 'keepsake_p-kado');
        expect(body.containsKey('thinking'), isFalse);
        expect(body.containsKey('tools'), isFalse);
      }
    });

    test(
      '思考流：reasoning_content → ThinkingDelta，正文照常，请求带 reasoning_effort',
      () async {
        final provider = _kado();
        late Map<String, Object?> captured;
        final client = MockClient.streaming((request, bodyStream) async {
          captured = Map<String, Object?>.from(
            jsonDecode(utf8.decode(await bodyStream.toBytes())) as Map,
          );
          return _sseResponse(_textSse(text: '答案', reasoning: '想一想'));
        });
        final backend = OpenAiClient(
          provider: provider,
          clientFactory: () => client,
        );
        final events = await _collect(
          backend,
          ChatRequest(
            provider: provider,
            messages: <ChatTurn>[ChatTurn.user('思考一下')],
            thinking: true,
            thinkingLevel: '高',
          ),
        );
        expect(captured['reasoning_effort'], 'max');
        expect(captured.containsKey('thinking'), isFalse);
        expect(
          events.whereType<ThinkingDelta>().map((e) => e.text).join(),
          '想一想',
        );
        expect(events.whereType<TextDelta>().map((e) => e.text).join(), '答案');
        expect(events.whereType<Done>().single.finishReason, 'stop');
      },
    );

    test('服务端忽略 stream:true 返回 JSON（非流式）也能解析正文与 usage', () async {
      final provider = _kado();
      final client = MockClient(
        (request) async => http.Response(
          jsonEncode(<String, Object?>{
            'choices': <Object?>[
              <String, Object?>{
                'message': <String, Object?>{
                  'role': 'assistant',
                  'content': 'NON_STREAM_OK',
                },
                'finish_reason': 'stop',
              },
            ],
            'usage': <String, Object?>{
              'prompt_tokens': 7,
              'completion_tokens': 3,
            },
          }),
          200,
          headers: <String, String>{'content-type': 'application/json'},
        ),
      );
      final backend = OpenAiClient(
        provider: provider,
        clientFactory: () => client,
      );
      final events = await _collect(
        backend,
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[ChatTurn.user('hi')],
        ),
      );
      expect(events.whereType<TextDelta>().single.text, 'NON_STREAM_OK');
      expect(events.whereType<Usage>().single.usage.inputTokens, 7);
      expect(events.whereType<Done>().single.finishReason, 'stop');
    });

    test('400 错误响应映射成 ApiError（不会静默成功）', () async {
      final provider = _kado();
      final client = MockClient(
        (request) async => http.Response(
          jsonEncode(<String, Object?>{
            'error': <String, Object?>{
              'message': 'Unrecognized request argument supplied: thinking',
              'type': 'invalid_request_error',
            },
          }),
          400,
          headers: <String, String>{'content-type': 'application/json'},
        ),
      );
      final backend = OpenAiClient(
        provider: provider,
        clientFactory: () => client,
      );
      await expectLater(
        backend.streamChat(
          ChatRequest(
            provider: provider,
            messages: <ChatTurn>[ChatTurn.user('hi')],
          ),
        ),
        emitsError(
          isA<ApiError>()
              .having((e) => e.statusCode, 'statusCode', 400)
              .having((e) => e.message, 'message', contains('thinking')),
        ),
      );
    });
  });

  group('Kado 内联图片', () {
    late Directory tempDir;
    late File pngFile;
    late List<int> pngBytes;
    late Attachment pngAttachment;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('keepsake_kado_test_');
      pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Y9ZlH0AAAAASUVORK5CYII=',
      );
      pngFile = File('${tempDir.path}/red.png')..writeAsBytesSync(pngBytes);
      pngAttachment = Attachment(
        id: 'img-png',
        fileName: 'red.png',
        mime: 'image/png',
        path: pngFile.path,
      );
    });

    tearDown(() {
      if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
    });

    test('image_url 使用 data:image/png;base64，历史 user 轮各自保留且本轮不重复', () {
      final provider = _kado();
      final second = Attachment(
        id: 'img-png-2',
        fileName: 'second.png',
        mime: 'image/png',
        path: pngFile.path,
      );
      final body = OpenAiClient(provider: provider).buildRequestBody(
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[
            ChatTurn.user('第一张', attachments: <Attachment>[pngAttachment]),
            const ChatTurn.assistant('看到了'),
            ChatTurn.user('第二张', attachments: <Attachment>[second]),
          ],
        ),
      );
      final messages = (body['messages'] as List).cast<Map<String, Object?>>();
      expect(messages, hasLength(3));
      final first = (messages.first['content'] as List)
          .cast<Map<String, Object?>>();
      final last = (messages.last['content'] as List)
          .cast<Map<String, Object?>>();
      expect(first.first['type'], 'text');
      expect(last.first['type'], 'text');
      final firstImage = first.last['image_url'] as Map<String, Object?>;
      final lastImage = last.last['image_url'] as Map<String, Object?>;
      expect(firstImage['url'], startsWith('data:image/png;base64,'));
      expect(lastImage['url'], startsWith('data:image/png;base64,'));
      final encoded = (firstImage['url'] as String).split(',').last;
      expect(base64Decode(encoded), pngBytes);
      expect(body.toString(), isNot(contains('"type":"file"')));
      expect(body.toString(), isNot(contains('file_id')));
    });

    test('request.attachments 与最后一条 user 的历史附件相同：按附件 id 去重', () {
      final provider = _kado();
      final body = OpenAiClient(provider: provider).buildRequestBody(
        ChatRequest(
          provider: provider,
          attachments: <Attachment>[pngAttachment],
          messages: <ChatTurn>[
            ChatTurn.user('看图', attachments: <Attachment>[pngAttachment]),
          ],
        ),
      );
      final messages = (body['messages'] as List).cast<Map<String, Object?>>();
      final content = (messages.single['content'] as List)
          .cast<Map<String, Object?>>();
      expect(content.where((part) => part['type'] == 'image_url').length, 1);
    });

    test('纯图片消息（正文为空）：content 仍然是指向 image_url 的内容列表', () {
      final provider = _kado();
      final body = OpenAiClient(provider: provider).buildRequestBody(
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[
            ChatTurn.user('', attachments: <Attachment>[pngAttachment]),
          ],
        ),
      );
      final messages = (body['messages'] as List).cast<Map<String, Object?>>();
      final content = (messages.single['content'] as List)
          .cast<Map<String, Object?>>();
      expect(content, hasLength(1));
      expect(content.single['type'], 'image_url');
    });

    test('只有文字时 content 仍是字符串；不支持的图片格式不会变成 image_url', () {
      final provider = _kado();
      final backend = OpenAiClient(provider: provider);
      final plain = backend.buildRequestBody(
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[ChatTurn.user('只有文字')],
        ),
      );
      expect(((plain['messages'] as List).single as Map)['content'], '只有文字');
      final webp = Attachment(
        id: 'img-webp',
        fileName: 'animated.webp',
        mime: 'image/webp',
        path: pngFile.path,
      );
      expect(kadoInlineImageMimeOf(webp), isNull);
      final withWebp = backend.buildRequestBody(
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[
            ChatTurn.user('看这个', attachments: <Attachment>[webp]),
          ],
        ),
      );
      expect(withWebp.toString(), isNot(contains('image_url')));
      expect(withWebp.toString(), isNot(contains('image/webp')));
    });

    test('JPG 扩展名 / image/jpg 归一化成 image/jpeg data URL', () {
      final jpg = Attachment(
        id: 'img-jpg',
        fileName: 'shot.jpg',
        mime: 'image/jpg',
        path: pngFile.path,
      );
      expect(kadoInlineImageMimeOf(jpg), 'image/jpeg');
      final noMime = Attachment(
        id: 'img-jpeg-ext',
        fileName: 'shot.jpeg',
        path: pngFile.path,
      );
      expect(kadoInlineImageMimeOf(noMime), 'image/jpeg');
      final pdf = Attachment(
        id: 'doc',
        fileName: 'a.pdf',
        mime: 'application/pdf',
      );
      expect(kadoInlineImageMimeOf(pdf), isNull);
    });

    test('内联图片请求体超过 2 MiB：本地报错，不发 HTTP 请求', () async {
      final provider = _kado();
      final large = File('${tempDir.path}/large.png');
      large.writeAsBytesSync(List<int>.filled(1600000, 0));
      final attachment = Attachment(
        id: 'img-large',
        fileName: 'large.png',
        mime: 'image/png',
        path: large.path,
      );
      var called = false;
      final client = MockClient.streaming((request, bodyStream) async {
        called = true;
        return _sseResponse(_textSse());
      });
      final backend = OpenAiClient(
        provider: provider,
        clientFactory: () => client,
      );
      await expectLater(
        backend.streamChat(
          ChatRequest(
            provider: provider,
            messages: <ChatTurn>[
              ChatTurn.user('大图', attachments: <Attachment>[attachment]),
            ],
          ),
        ),
        emitsError(
          isA<ApiError>().having(
            (e) => e.message,
            'message',
            contains('2 MiB'),
          ),
        ),
      );
      expect(called, isFalse);
    });
  });

  group('Kado 模型列表', () {
    test('/v1/models 拉取 kado；按文档补齐 128K 上下文与图片模态', () async {
      late http.Request captured;
      final client = MockClient((request) async {
        captured = request;
        return http.Response(
          jsonEncode(<String, Object?>{
            'object': 'list',
            'data': <Object?>[
              <String, Object?>{
                'id': 'kado',
                'object': 'model',
                'created': 1764000000,
                'owned_by': 'kado',
              },
            ],
          }),
          200,
          headers: <String, String>{'content-type': 'application/json'},
        );
      });
      final models = await fetchProviderModels(
        baseUrl: kKadoBaseUrl,
        apiKey: 'kado_live_test_key',
        client: client,
      );
      expect(captured.url.toString(), 'https://api.kado.so/v1/models');
      expect(captured.headers['authorization'], 'Bearer kado_live_test_key');
      expect(models, hasLength(1));
      final kado = models.single;
      expect(kado.id, 'kado');
      expect(kado.ownedBy, 'kado');
      expect(kado.name, 'Kado Standard');
      expect(kado.contextWindow, kKadoContextWindowTokens);
      expect(kado.contextWindow, 128000);
      expect(kado.supportsImage, isTrue);
      expect(contextWindowForModel(models, 'kado'), 128000);
    });

    test('非 Kado 域名不补元数据', () async {
      final client = MockClient(
        (request) async => http.Response(
          jsonEncode(<String, Object?>{
            'data': <Object?>[
              <String, Object?>{'id': 'kado', 'owned_by': 'other'},
            ],
          }),
          200,
        ),
      );
      final models = await fetchProviderModels(
        baseUrl: 'https://api.example.com/v1',
        apiKey: 'sk-test',
        client: client,
      );
      expect(models.single.contextWindow, isNull);
    });
  });
}
