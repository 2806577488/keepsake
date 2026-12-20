import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:keepsake/core/api/anthropic_client.dart';
import 'package:keepsake/core/api/chat_backend.dart';
import 'package:keepsake/core/api/model_list.dart';
import 'package:keepsake/core/api/provider_models.dart';
import 'package:keepsake/core/settings.dart';

AiProvider _deepSeek({
  String baseUrl = 'https://api.deepseek.com',
  ProviderKind kind = ProviderKind.anthropic,
}) => AiProvider(
  id: 'p-1214',
  presetId: presetDeepSeekId,
  name: 'DeepSeek（官方）',
  baseUrl: baseUrl,
  apiKey: 'sk-test',
  model: 'deepseek-flash',
  kind: kind,
  supportsThinking: true,
);

/// DeepSeek 官方 `GET /models` 的 1214 示例（节选元数据字段）。
const Map<String, Object?> _flashJson = <String, Object?>{
  'id': 'deepseek-flash',
  'object': 'model',
  'owned_by': 'deepseek',
  'name': 'DeepSeek-V4.1-Flash',
  'context_window': 1048576,
  'max_output_tokens': 393216,
  'input_modalities': <String>['text', 'image'],
  'output_modalities': <String>['text'],
  'effort': <String, Object?>{
    'supported_levels': <String>['low', 'high', 'max'],
    'default_level': 'high',
  },
  'api_capabilities': <String, Object?>{
    'anthropic_messages': <String, Object?>{
      'system_prompt_update': 'in-history',
      'tool_update': 'addition-only',
    },
  },
};

void main() {
  group('1214：Anthropic 协议的 max_tokens', () {
    test('DeepSeek 官方缺省时不发 max_tokens，交给服务端默认', () {
      final provider = _deepSeek();
      final body = AnthropicClient(provider: provider).buildRequestBody(
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[ChatTurn.user('你好')],
        ),
      );
      expect(body.containsKey('max_tokens'), isFalse);
      // 思考开关字段不受影响。
      expect(body['thinking'], <String, Object?>{'type': 'disabled'});
    });

    test('显式指定 maxTokens 时仍然原样下发', () {
      final provider = _deepSeek();
      final body = AnthropicClient(provider: provider).buildRequestBody(
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[ChatTurn.user('你好')],
          maxTokens: 65536,
        ),
      );
      expect(body['max_tokens'], 65536);
    });

    test('非 DeepSeek 的 Anthropic 兼容平台仍用 4096 默认', () {
      final provider = _deepSeek(baseUrl: 'https://api.anthropic.com/v1');
      final body = AnthropicClient(provider: provider).buildRequestBody(
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[ChatTurn.user('你好')],
        ),
      );
      expect(body['max_tokens'], kDefaultAnthropicMaxTokens);
      expect(4096, kDefaultAnthropicMaxTokens);
    });
  });

  group('1214：上下文窗口默认值', () {
    test('默认 1M（DeepSeek-V4.1-Flash-1214 的实际窗口）', () {
      expect(kDefaultContextWindowTokens, 1000000);
      expect(kMinContextWindowTokens, 1000);
      expect(kMaxContextWindowTokens, 1000000);
    });
  });

  group('1214：/models 元数据', () {
    test('ProviderModel.fromJson 解析 name / context_window / effort 等', () {
      final model = ProviderModel.fromJson(_flashJson);
      expect(model.id, 'deepseek-flash');
      expect(model.ownedBy, 'deepseek');
      expect(model.name, 'DeepSeek-V4.1-Flash');
      expect(model.contextWindow, 1048576);
      expect(model.maxOutputTokens, 393216);
      expect(model.inputModalities, <String>['text', 'image']);
      expect(model.outputModalities, <String>['text']);
      expect(model.effortLevels, <String>['low', 'high', 'max']);
      expect(model.defaultEffort, 'high');
      expect(model.supportsImage, isTrue);
    });

    test('toJson 往返后仍然相等', () {
      final model = ProviderModel.fromJson(_flashJson);
      final roundTrip = ProviderModel.fromJson(model.toJson());
      expect(roundTrip, model);
      expect(roundTrip.hashCode, model.hashCode);
    });

    test('fetchProviderModels 保留 data[] 里的元数据', () async {
      final client = MockClient((http.Request request) async {
        expect(request.url.toString(), 'https://api.deepseek.com/models');
        expect(request.headers['authorization'], 'Bearer sk-test');
        return http.Response(
          jsonEncode(<String, Object?>{
            'object': 'list',
            'data': <Object?>[
              _flashJson,
              <String, Object?>{
                'id': 'deepseek-v4-pro',
                'object': 'model',
                'owned_by': 'deepseek',
                'name': 'DeepSeek-V4-Pro',
                'context_window': 1048576,
                'max_output_tokens': 393216,
                'input_modalities': <String>['text'],
                'output_modalities': <String>['text'],
                'effort': <String, Object?>{
                  'supported_levels': <String>['low', 'high', 'max'],
                  'default_level': 'high',
                },
              },
            ],
          }),
          200,
          headers: <String, String>{'content-type': 'application/json'},
        );
      });

      final models = await fetchProviderModels(
        baseUrl: 'https://api.deepseek.com',
        apiKey: 'sk-test',
        client: client,
      );

      expect(models, hasLength(2));
      final flash = models.first;
      expect(flash.id, 'deepseek-flash');
      expect(flash.name, 'DeepSeek-V4.1-Flash');
      expect(flash.contextWindow, 1048576);
      expect(flash.maxOutputTokens, 393216);
      expect(flash.effortLevels, <String>['low', 'high', 'max']);
      expect(flash.defaultEffort, 'high');
      expect(flash.supportsImage, isTrue);
      expect(models[1].supportsImage, isFalse);
      expect(contextWindowForModel(models, 'deepseek-flash'), 1048576);
      expect(contextWindowForModel(models, 'not-exist'), isNull);
    });

    test('只返回 id 的旧形状仍能解析，元数据为缺省', () async {
      final client = MockClient(
        (http.Request request) async => http.Response(
          jsonEncode(<String, Object?>{
            'data': <Object?>[
              <String, Object?>{'id': 'gpt-x', 'owned_by': 'openai'},
            ],
          }),
          200,
        ),
      );

      final models = await fetchProviderModels(
        baseUrl: 'https://example.com/v1',
        apiKey: 'sk-test',
        client: client,
      );
      expect(models, hasLength(1));
      expect(models.single.id, 'gpt-x');
      expect(models.single.ownedBy, 'openai');
      expect(models.single.name, isNull);
      expect(models.single.contextWindow, isNull);
      expect(models.single.effortLevels, isEmpty);
      expect(models.single.supportsImage, isFalse);
      expect(contextWindowForModel(models, 'gpt-x'), isNull);
    });
  });
}
