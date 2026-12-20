// 独立安全 / 体验回归测试（GitHub 读取特性）：
//  1. Settings.githubToken：默认值、JSON 往返、持久化、reset、toString 不含令牌；
//  2. DiagnosticsLog / 诊断包：常见 GitHub 令牌形态在多种上下文里都不泄露；
//  3. ChatController 自动开启 github_read 的门控：只对 OpenAI 兼容协议、只在
//     「发给模型的用户历史」里出现 GitHub 链接时开启；令牌不进入聊天请求；
//     后台任务（摘要 / 角色 bootstrap 等）的请求不带 GitHub 读取配置；
//  4. （可选）设置页「GitHub 访问令牌」弹层行为。
//
// 说明：本文件是独立测试，不改动任何业务源码；令牌全部是合成字符串。
//
// 标了 [疑似 bug] 的低优先级复现已全部修复并常驻执行。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:keepsake/core/api/chat_backend.dart';
import 'package:keepsake/core/api/openai_client.dart';
import 'package:keepsake/core/brain/brain_character.dart';
import 'package:keepsake/core/chat/blocks.dart' as blk;
import 'package:keepsake/core/chat/summarizer.dart';
import 'package:keepsake/core/diagnostics.dart';
import 'package:keepsake/core/diagnostics_log.dart';
import 'package:keepsake/core/github/github_reader.dart';
import 'package:keepsake/core/providers.dart';
import 'package:keepsake/features/chat/chat_controller.dart';
import 'package:keepsake/features/settings/settings_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

const bool _runSuspectedBugs = true;

// ---------------------------------------------------------------------------
// 合成令牌（非真实凭据）：覆盖 GitHub 文档里常见的 6 种前缀形态。
// ---------------------------------------------------------------------------

const String _alnum36 = 'aB3dE5gH7jK9mN1pQ3sT5vX7zA9cD1eF3gH5';
const String _alnum76 =
    'aB3dE5gH7jK9mN1pQ3sT5vX7zA9cD1eF3gH5'
    'aB3dE5gH7jK9mN1pQ3sT5vX7zA9cD1eF3gH5'
    'aB3dE5gH7jK9mN1pQ3';
final String _fineGrained =
    'github_pat_${'11ABCDEFG0123456789abc'}_${'x' * 59}';

final Map<String, String> _shapes = <String, String>{
  'classic ghp_': 'ghp_$_alnum36',
  'oauth gho_': 'gho_$_alnum36',
  'user-to-server ghu_': 'ghu_$_alnum36',
  'server-to-server ghs_': 'ghs_$_alnum36',
  'refresh ghr_': 'ghr_$_alnum76',
  'fine-grained github_pat_': _fineGrained,
};

const String _token = 'ghp_0123456789abcdefghijklmnopqrstuvwxyz';

Future<SettingsStore> _freshStore({
  Map<String, Object> initial = const <String, Object>{},
}) async {
  SharedPreferences.setMockInitialValues(initial);
  final SharedPreferences prefs = await SharedPreferences.getInstance();
  return SettingsStore.load(prefs);
}

ProviderContainer _containerFor(SettingsStore store) {
  final ProviderContainer container = ProviderContainer(
    overrides: [settingsStoreProvider.overrideWithValue(store)],
  );
  addTearDown(container.dispose);
  return container;
}

// ---------------------------------------------------------------------------
// ChatController 端到端夹具：用内存数据库 + MockClient 捕获真正发给聊天平台的请求。
// ---------------------------------------------------------------------------

const String _sessionId = 's-github-gate';
const String _platformKey = 'sk-chat-provider-only-key';

AiProvider _provider({ProviderKind kind = ProviderKind.openai}) => AiProvider(
  id: 'p-test',
  presetId: presetDeepSeekId,
  name: '测试平台',
  baseUrl: 'https://api.deepseek.com',
  apiKey: _platformKey,
  model: 'test-model',
  kind: kind,
);

/// 不含用量字段的纯文本回复（避免触发用量统计等无关依赖）。
String _openAiTextSse(String text) =>
    'data: ${jsonEncode(<String, Object?>{
      'choices': <Object?>[
        <String, Object?>{
          'index': 0,
          'delta': <String, Object?>{'role': 'assistant', 'content': text},
          'finish_reason': null,
        },
      ],
    })}\n\n'
    'data: ${jsonEncode(<String, Object?>{
      'choices': <Object?>[
        <String, Object?>{'index': 0, 'delta': <String, Object?>{}, 'finish_reason': 'stop'},
      ],
    })}\n\n'
    'data: [DONE]\n\n';

String _anthropicEvent(String name, Map<String, Object?> data) =>
    'event: $name\n'
    'data: ${jsonEncode(<String, Object?>{'type': name, ...data})}\n\n';

String _anthropicTextSse(String text) =>
    _anthropicEvent('message_start', <String, Object?>{
      'message': <String, Object?>{
        'id': 'msg_1',
        'type': 'message',
        'role': 'assistant',
        'content': <Object?>[],
      },
    }) +
    _anthropicEvent('content_block_start', <String, Object?>{
      'index': 0,
      'content_block': <String, Object?>{'type': 'text', 'text': ''},
    }) +
    _anthropicEvent('content_block_delta', <String, Object?>{
      'index': 0,
      'delta': <String, Object?>{'type': 'text_delta', 'text': text},
    }) +
    _anthropicEvent('content_block_stop', <String, Object?>{'index': 0}) +
    _anthropicEvent('message_delta', <String, Object?>{
      'delta': <String, Object?>{
        'stop_reason': 'end_turn',
        'stop_sequence': null,
      },
    }) +
    _anthropicEvent('message_stop', <String, Object?>{});

/// 走一遍真实的 ChatController.send，返回发给聊天平台的 HTTP 请求。
///
/// [history] 是预置历史（`[role, text]`，role 用 `ChatRole.user` /
/// `ChatRole.assistant`）。只断言「发给聊天平台」的请求，不触网。
Future<List<http.Request>> _driveChatTurn({
  required AiProvider provider,
  required Settings settings,
  required String currentUserText,
  List<List<String>> history = const <List<String>>[],
}) async {
  final AppDatabase db = AppDatabase.memory();
  addTearDown(db.close);

  SharedPreferences.setMockInitialValues(<String, Object>{
    SettingsStore.prefsKey: jsonEncode(settings.toJson()),
  });
  final SharedPreferences prefs = await SharedPreferences.getInstance();
  final SettingsStore settingsStore = await SettingsStore.load(prefs);
  final ProviderStore providerStore = await ProviderStore.load(prefs);
  await providerStore.upsert(provider);

  final List<http.Request> captured = <http.Request>[];
  Future<http.StreamedResponse> handler(
    http.BaseRequest request,
    http.ByteStream bodyStream,
  ) async {
    // 必须先读请求体：MockClient 的 bodyStream 只能消费一次。
    final List<int> bytes = await bodyStream.toBytes();
    captured.add(
      http.Request(request.method, request.url)
        ..headers.addAll(request.headers)
        ..bodyBytes = bytes,
    );
    final bool anthropic = provider.kind == ProviderKind.anthropic;
    return http.StreamedResponse(
      Stream<List<int>>.value(
        utf8.encode(anthropic ? _anthropicTextSse('好的') : _openAiTextSse('好的')),
      ),
      200,
      headers: const <String, String>{'content-type': 'text/event-stream'},
    );
  }

  final ProviderContainer container = ProviderContainer(
    overrides: [
      settingsStoreProvider.overrideWithValue(settingsStore),
      providerStoreProvider.overrideWithValue(providerStore),
      databaseProvider.overrideWithValue(db),
      httpClientFactoryProvider.overrideWithValue(
        () => MockClient.streaming(handler),
      ),
    ],
  );
  addTearDown(container.dispose);

  await db.createSession(id: _sessionId, title: '测试会话');
  var index = 0;
  String? parent;
  String? leaf;
  for (final List<String> turn in history) {
    final String id = 'h-${index++}';
    await db.addMessage(
      id: id,
      sessionId: _sessionId,
      role: turn[0],
      content: blk.encodeBlocks(<blk.ContentBlock>[
        blk.ContentBlock.text(turn[1]),
      ]),
      rootMessageId: parent,
      index: index - 1,
    );
    if (parent != null) await db.updateMessage(parent, currentMessageId: id);
    parent = id;
    leaf = id;
  }
  if (leaf != null) await db.setSessionCurrentMessage(_sessionId, leaf);

  final ProviderSubscription<ChatUiState> sub = container.listen(
    chatControllerProvider(_sessionId),
    (_, _) {},
  );
  addTearDown(sub.close);
  final ChatController controller = container.read(
    chatControllerProvider(_sessionId).notifier,
  );
  // 给 build() 里排的微任务 _refreshChain 一点时间跑完。
  await Future<void>.delayed(const Duration(milliseconds: 30));
  await controller.send(currentUserText);

  final Stopwatch sw = Stopwatch()..start();
  while (captured.isEmpty) {
    if (sw.elapsed > const Duration(seconds: 10)) {
      throw TimeoutException('聊天请求未发出；state.error=${controller.state.error}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  // 只取首轮（工具循环的后续轮次不属于本文件的断言范围）。
  return captured;
}

Map<String, Object?> _decodeBody(http.Request request) =>
    Map<String, Object?>.from(
      jsonDecode(utf8.decode(request.bodyBytes)) as Map,
    );

/// 请求体是否声明了某个工具（OpenAI `{type: function, function: {name}}`
/// 与 Anthropic `{name}` 两种形状都查）。
bool _declaresTool(Map<String, Object?> body, String name) {
  final Object? tools = body['tools'];
  if (tools is! List) return false;
  for (final Object? tool in tools) {
    if (tool is! Map) continue;
    if (tool['name'] == name) return true;
    final Object? fn = tool['function'];
    if (fn is Map && fn['name'] == name) return true;
  }
  return false;
}

void _expectNoTokenInChatRequest(
  http.Request request,
  String token, {
  required String reason,
}) {
  final String rawBody = utf8.decode(request.bodyBytes);
  expect(rawBody, isNot(contains(token)), reason: '$reason: body');
  expect(rawBody, isNot(contains('ghp_')), reason: '$reason: body prefix');
  expect(
    rawBody,
    isNot(contains('github_pat_')),
    reason: '$reason: body prefix',
  );
  for (final MapEntry<String, String> header in request.headers.entries) {
    expect(
      header.value,
      isNot(contains(token)),
      reason: '$reason: ${header.key}',
    );
    expect(
      header.value,
      isNot(contains('ghp_')),
      reason: '$reason: ${header.key}',
    );
  }
  expect(
    request.headers['authorization'],
    'Bearer $_platformKey',
    reason: '$reason: 聊天平台只能收到自己的 Key',
  );
}

/// 常见 GitHub 令牌形态的合成表。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // -------------------------------------------------------------------------
  // 1. Settings.githubToken
  // -------------------------------------------------------------------------
  group('Settings.githubToken 默认值 / 往返 / 持久化 / reset', () {
    test('默认值为空串，toJson / fromJson 缺省都回落到空串', () {
      expect(const Settings().githubToken, isEmpty);
      expect(const Settings.defaults().githubToken, isEmpty);
      expect(const Settings().toJson()['github_token'], '');
      expect(Settings.fromJson(<String, Object?>{}).githubToken, isEmpty);
      expect(Settings.fromJson(const <String, Object?>{}).githubToken, isEmpty);
    });

    test('每种常见令牌形态都能 JSON 往返（snake_case 与 camelCase 都接受，带 trim）', () {
      for (final MapEntry<String, String> entry in _shapes.entries) {
        final Settings withToken = Settings(githubToken: entry.value);
        final Settings decoded = Settings.fromJson(
          jsonDecode(jsonEncode(withToken.toJson())) as Map<String, Object?>,
        );
        expect(decoded.githubToken, entry.value, reason: entry.key);
        expect(decoded, withToken, reason: entry.key);
        expect(decoded.hashCode, withToken.hashCode, reason: entry.key);

        final Settings camel = Settings.fromJson(<String, Object?>{
          'githubToken': '  ${entry.value}  ',
        });
        expect(camel.githubToken, entry.value, reason: '${entry.key} camel');
      }
    });

    test('修改其它字段不影响 githubToken；copyWith 空串可清除', () {
      final Settings withToken = const Settings().copyWith(githubToken: _token);
      final Settings changed = withToken.copyWith(
        defaultModel: 'other-model',
        thinkingLevel: ThinkingLevel.high,
      );
      expect(changed.githubToken, _token);
      expect(withToken.copyWith(githubToken: '').githubToken, isEmpty);
      expect(withToken.copyWith().githubToken, _token);
    });

    test('toString 不包含任何形态的令牌，也不包含令牌片段', () {
      for (final MapEntry<String, String> entry in _shapes.entries) {
        final String text = Settings(githubToken: entry.value).toString();
        expect(text, isNot(contains(entry.value)), reason: entry.key);
        expect(
          text,
          isNot(contains(entry.value.substring(entry.value.length - 16))),
          reason: '${entry.key} tail',
        );
        expect(text, isNot(contains('github_token')), reason: entry.key);
      }
    });

    test('setGithubToken trim 后落盘；重新 load 后保留；reset 清空内存与磁盘', () async {
      final SettingsStore store = await _freshStore();
      final ProviderContainer container = _containerFor(store);
      final SharedPreferences prefs = await SharedPreferences.getInstance();

      expect(container.read(settingsProvider).githubToken, isEmpty);

      await container
          .read(settingsProvider.notifier)
          .setGithubToken('  $_fineGrained  ');
      expect(store.value.githubToken, _fineGrained);
      expect(container.read(settingsProvider).githubToken, _fineGrained);
      final String persisted = prefs.getString(SettingsStore.prefsKey) ?? '';
      expect(persisted, contains(_fineGrained));

      final SettingsStore reloaded = await SettingsStore.load(prefs);
      expect(reloaded.value.githubToken, _fineGrained);
      // 往返后其余设置不出错，对象相等。
      expect(
        Settings.fromJson(jsonDecode(persisted) as Map<String, Object?>),
        store.value,
      );

      await container.read(settingsProvider.notifier).reset();
      expect(store.value.githubToken, isEmpty);
      expect(container.read(settingsProvider).githubToken, isEmpty);
      final String afterReset = prefs.getString(SettingsStore.prefsKey) ?? '';
      expect(afterReset, isNot(contains(_fineGrained)));
      expect(afterReset, isNot(contains('ghp_')), reason: 'reset 后不能残留旧令牌');
      final SettingsStore afterReload = await SettingsStore.load(prefs);
      expect(afterReload.value.githubToken, isEmpty);
      expect(afterReload.value, const Settings());
    });

    test('SettingsStore.reset 也清空令牌', () async {
      final SettingsStore store = await _freshStore();
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await store.patch(githubToken: _token);
      expect(store.value.githubToken, _token);
      await store.reset();
      expect(store.value.githubToken, isEmpty);
      expect((await SettingsStore.load(prefs)).value.githubToken, isEmpty);
    });

    test(
      'SharedPreferences 里 settings JSON 损坏：回退默认设置，githubToken 为空且不崩',
      () async {
        SharedPreferences.setMockInitialValues(<String, Object>{
          SettingsStore.prefsKey: '{"github_token":"$_token", broken',
        });
        final SharedPreferences prefs = await SharedPreferences.getInstance();
        final SettingsStore loaded = await SettingsStore.load(prefs);
        expect(loaded.value.githubToken, isEmpty);
        expect(loaded.value, const Settings());
      },
    );

    test('损坏的 github_token 类型不会导致崩溃（数字被当作字符串，null 回落空串）', () {
      expect(
        Settings.fromJson(<String, Object?>{'github_token': null}).githubToken,
        isEmpty,
      );
      final Settings odd = Settings.fromJson(<String, Object?>{
        'github_token': 12345,
      });
      expect(odd.githubToken, '12345');
    });
  });

  // -------------------------------------------------------------------------
  // 2. 诊断脱敏
  // -------------------------------------------------------------------------
  group('DiagnosticsLog 对 GitHub 令牌各形态 / 各上下文脱敏', () {
    setUp(DiagnosticsLog.clear);
    tearDown(DiagnosticsLog.clear);

    List<String> contextsFor(String token) => <String>[
      'bare token in text: $token',
      'Authorization: Bearer $token',
      'authorization: bearer $token',
      'Authorization: token $token',
      '{"token": "$token", "x": 1}',
      '{"access_token":"$token"}',
      'access_token=$token&per_page=1',
      'github_token: $token',
      'https://x-access-token:$token@github.com/octo/demo.git',
      'https://api.github.com/repos/octo/demo?ref=main#$token',
      'clone failed headers={authorization: Bearer $token}',
      '令牌「$token」无效',
      "'$token'",
      '失败：$token。',
      'line1\\nword $token\\tmore\\nline3',
      'query: ?token=$token&x=1',
      'Authorization: Bearer $token, next',
    ];

    test('redact：每个形态 x 每个上下文都不残留令牌或尾段', () {
      for (final MapEntry<String, String> shape in _shapes.entries) {
        final String token = shape.value;
        final String tail = token.substring(token.length - 16);
        for (final String input in contextsFor(token)) {
          final String out = DiagnosticsLog.redact(input);
          expect(out, isNot(contains(token)), reason: '${shape.key} :: $input');
          expect(out, isNot(contains(tail)), reason: '${shape.key} :: $input');
          expect(
            out,
            isNot(contains('ghp_')),
            reason: '${shape.key} :: $input',
          );
          expect(
            out,
            isNot(contains('github_pat_')),
            reason: '${shape.key} :: $input',
          );
        }
      }
    });

    test('一行里同时出现 classic 与 fine-grained，以及堆栈里带令牌：都被遮盖', () {
      final String classic = _shapes['classic ghp_']!;
      final String mixed = DiagnosticsLog.redact(
        'first=$classic second=$_fineGrained Authorization: Bearer $_fineGrained',
      );
      expect(mixed, isNot(contains(classic)));
      expect(mixed, isNot(contains(_fineGrained)));
      expect(mixed, isNot(contains('ghp_')));
      expect(mixed, isNot(contains('github_pat_')));

      DiagnosticsLog.clear();
      DiagnosticsLog.record(
        '流式失败',
        error: Exception('connection closed'),
        stack: StackTrace.fromString(
          '#0 handler (package:x.dart:1:1) headers={authorization: Bearer $classic}',
        ),
      );
      final DiagnosticsEntry entry = DiagnosticsLog.snapshot().single;
      expect(entry.detail, isNot(contains(classic)));
      expect(entry.line, isNot(contains(classic)));
      expect(entry.detail, contains('Bearer ***'));
    });

    test('record：令牌不会出现在 event / detail / snapshot.line', () {
      for (final MapEntry<String, String> shape in _shapes.entries) {
        DiagnosticsLog.clear();
        final String token = shape.value;
        DiagnosticsLog.record(
          'GitHub 失败 $token',
          error: Exception('Authorization: Bearer $token'),
          stack: StackTrace.current,
        );
        // 额外用 Error 的 toString 再覆盖一次 error 路径。
        DiagnosticsLog.record(
          'GitHub 失败2',
          error: StateError('x-access-token:$token@github.com'),
        );
        final List<DiagnosticsEntry> entries = DiagnosticsLog.snapshot();
        expect(entries, hasLength(2), reason: shape.key);
        for (final DiagnosticsEntry entry in entries) {
          expect(entry.event, isNot(contains(token)), reason: shape.key);
          expect(entry.detail, isNot(contains(token)), reason: shape.key);
          expect(entry.line, isNot(contains(token)), reason: shape.key);
          expect(
            entry.line,
            isNot(contains(token.substring(token.length - 16))),
            reason: shape.key,
          );
        }
      }
    });

    test('诊断包文本不含任何形态的 GitHub 令牌', () async {
      final AppDatabase db = AppDatabase.memory();
      addTearDown(db.close);
      DiagnosticsLog.clear();
      addTearDown(DiagnosticsLog.clear);

      for (final MapEntry<String, String> shape in _shapes.entries) {
        DiagnosticsLog.record(
          '聊天请求失败',
          error: Exception('Authorization: Bearer ${shape.value}'),
        );
      }
      final Settings settings = Settings(
        providerId: 'p-openai',
        githubToken: _fineGrained,
        memoryEnabled: false,
        moodEnabled: false,
        personaEnabled: false,
      );
      final String text = await buildDiagnosticsText(
        db: db,
        settings: settings,
      );
      expect(text, contains('设置（脱敏，不含 Key）'));
      expect(text, contains('最近错误'));
      expect(text, isNot(contains(_fineGrained)));
      expect(text, isNot(contains('github_pat_')));
      for (final String token in _shapes.values) {
        expect(text, isNot(contains(token)));
        expect(text, isNot(contains(token.substring(token.length - 16))));
      }
    });

    test('脱敏不误伤正常文本与 GitHub 链接', () {
      const String normal =
          '请帮我读 https://github.com/octo/demo/blob/main/README.md';
      expect(DiagnosticsLog.redact(normal), normal);
      expect(DiagnosticsLog.redact('token 已过期（401）'), 'token 已过期（401）');
      final String masked = DiagnosticsLog.redact(
        'Authorization: Bearer $_token',
      );
      expect(masked, 'Authorization: Bearer ***');
    });
  });

  // -------------------------------------------------------------------------
  // 3. ChatController 自动开启 GitHub 读取的门控 + 令牌不进聊天请求
  // -------------------------------------------------------------------------
  group('ChatController：github_read 自动开启门控与令牌隔离', () {
    Settings settingsWithToken() => const Settings(
      githubToken: _token,
      memoryEnabled: false,
      moodEnabled: false,
      personaEnabled: false,
    );

    test('ChatRequest 默认不启用 GitHub 读取、不带令牌；toString 不含令牌', () {
      final ChatRequest request = ChatRequest(
        provider: _provider(),
        messages: <ChatTurn>[
          ChatTurn.user('读 https://github.com/octo/demo/blob/main/README.md'),
        ],
      );
      expect(request.readGitHub, isFalse);
      expect(request.githubToken, isEmpty);

      final ChatRequest withToken = ChatRequest(
        provider: _provider(),
        messages: <ChatTurn>[ChatTurn.user('hi')],
        readGitHub: true,
        githubToken: _token,
      );
      expect(withToken.toString(), isNot(contains(_token)));
      expect(withToken.toString(), isNot(contains('ghp_')));
      // copyWith 保留 / 覆盖令牌，不会把令牌混进消息列表。
      expect(withToken.copyWith().githubToken, _token);
      expect(withToken.copyWith(githubToken: '').githubToken, isEmpty);
      expect(
        withToken.messages.any((ChatTurn t) => t.content.contains(_token)),
        isFalse,
      );
    });

    test('链接只写在 system prompt 里：不算用户历史，不开启 github_read', () async {
      final List<http.Request> requests = await _driveChatTurn(
        provider: _provider(),
        settings: settingsWithToken().copyWith(
          systemPrompt: '回答时可以参考 https://github.com/octo/demo 的风格',
        ),
        currentUserText: '今天天气怎么样？',
      );
      final http.Request request = requests.single;
      final Map<String, Object?> body = _decodeBody(request);
      expect(_declaresTool(body, 'github_read'), isFalse);
      expect(body.containsKey('tools'), isFalse);
      _expectNoTokenInChatRequest(request, _token, reason: 'system prompt 带链接');
      // 前提：system 里的链接确实进了请求体。
      expect(utf8.decode(request.bodyBytes), contains('github.com/octo/demo'));
    });

    test(
      'Kado 预设（ProviderKind.openai）：用户贴 GitHub 链接同样自动开启 github_read',
      () async {
        const AiProvider kado = AiProvider(
          id: 'p-kado',
          presetId: presetKadoId,
          name: 'Kado',
          baseUrl: kKadoBaseUrl,
          apiKey: _platformKey,
          model: kKadoDefaultModel,
        );
        final List<http.Request> requests = await _driveChatTurn(
          provider: kado,
          settings: settingsWithToken(),
          currentUserText:
              '帮我读 https://github.com/octo/demo/blob/main/README.md 并总结',
        );
        final http.Request request = requests.single;
        final Map<String, Object?> body = _decodeBody(request);
        expect(_declaresTool(body, 'github_read'), isTrue);
        _expectNoTokenInChatRequest(request, _token, reason: 'Kado 带链接');
        expect(request.headers['x-kado-web-search'], 'off');
      },
    );

    test(
      '大小写混写的 GitHub 链接（GitHub.com/… / HTTPS://GITHUB.COM/…）也自动开启 github_read',
      () async {
        expect(containsGitHubLink('看 GitHub.com/Octo/Demo'), isTrue);
        expect(containsGitHubLink('HTTPS://GITHUB.COM/octo/demo'), isTrue);
        expect(
          containsGitHubLink(
            'https://RAW.GITHUBUSERCONTENT.COM/octo/demo/main/a',
          ),
          isTrue,
        );
        final List<http.Request> requests = await _driveChatTurn(
          provider: _provider(),
          settings: settingsWithToken(),
          currentUserText: '帮我读 GitHub.com/Octo/Demo/blob/main/README.md 并总结',
        );
        final Map<String, Object?> body = _decodeBody(requests.single);
        expect(_declaresTool(body, 'github_read'), isTrue);
      },
    );

    test('普通消息（无 GitHub 链接）：不声明 github_read，令牌不进聊天请求', () async {
      final List<http.Request> requests = await _driveChatTurn(
        provider: _provider(),
        settings: settingsWithToken(),
        currentUserText: '你好，帮我写一首关于秋天的短诗',
      );
      final http.Request request = requests.single;
      final Map<String, Object?> body = _decodeBody(request);
      expect(_declaresTool(body, 'github_read'), isFalse);
      expect(body.containsKey('tools'), isFalse, reason: '普通消息不应带 tools');
      _expectNoTokenInChatRequest(request, _token, reason: '普通消息');

      // 请求确实带上了用户消息（说明我们捕获到的是真实聊天请求）。
      final String raw = utf8.decode(request.bodyBytes);
      expect(raw, contains('秋天的短诗'));
    });

    test('当前用户消息含 GitHub 链接（OpenAI 兼容）：自动声明 github_read，令牌仍不进聊天请求', () async {
      final List<http.Request> requests = await _driveChatTurn(
        provider: _provider(),
        settings: settingsWithToken(),
        currentUserText:
            '帮我读 https://github.com/octo/demo/blob/main/README.md 并总结',
      );
      final http.Request request = requests.single;
      final Map<String, Object?> body = _decodeBody(request);
      expect(_declaresTool(body, 'github_read'), isTrue);
      _expectNoTokenInChatRequest(request, _token, reason: '带链接的聊天请求');
      expect(request.headers['authorization'], 'Bearer $_platformKey');
      expect(utf8.decode(request.bodyBytes), isNot(contains('Bearer $_token')));
    });

    test('链接只在 assistant 历史里：不算用户贴的链接，不开启 github_read', () async {
      final List<http.Request> requests = await _driveChatTurn(
        provider: _provider(),
        settings: settingsWithToken(),
        history: <List<String>>[
          <String>[ChatRole.user, '你好'],
          <String>[
            ChatRole.assistant,
            '可以参考 https://github.com/octo/demo/blob/main/README.md',
          ],
        ],
        currentUserText: '好的，继续讲讲',
      );
      final http.Request request = requests.single;
      final Map<String, Object?> body = _decodeBody(request);
      expect(_declaresTool(body, 'github_read'), isFalse);
      expect(body.containsKey('tools'), isFalse);
      _expectNoTokenInChatRequest(request, _token, reason: 'assistant 历史带链接');
      // 前提：那个链接确实在发给模型的上下文里（在 assistant 轮里）。
      expect(utf8.decode(request.bodyBytes), contains('github.com/octo/demo'));
    });

    test('更早的用户历史里贴过 GitHub 链接：本轮普通消息仍可开启 github_read（用户历史含链接）', () async {
      final List<http.Request> requests = await _driveChatTurn(
        provider: _provider(),
        settings: settingsWithToken(),
        history: <List<String>>[
          <String>[ChatRole.user, '帮我看看 https://github.com/octo/demo 这个仓库'],
          <String>[ChatRole.assistant, '好的，已经看过了。'],
        ],
        currentUserText: '谢谢，继续讲讲它的测试怎么跑',
      );
      final http.Request request = requests.single;
      final Map<String, Object?> body = _decodeBody(request);
      expect(_declaresTool(body, 'github_read'), isTrue);
      _expectNoTokenInChatRequest(request, _token, reason: '历史带链接');
    });

    test('Anthropic 兼容平台：用户消息带 GitHub 链接也不开启 GitHub 读取、不发令牌', () async {
      final List<http.Request> requests = await _driveChatTurn(
        provider: _provider(kind: ProviderKind.anthropic),
        settings: settingsWithToken(),
        currentUserText:
            '帮我读 https://github.com/octo/demo/blob/main/README.md 并总结',
      );
      final http.Request request = requests.single;
      final String raw = utf8.decode(request.bodyBytes);
      final Map<String, Object?> body = _decodeBody(request);
      expect(_declaresTool(body, 'github_read'), isFalse);
      expect(raw, isNot(contains('github_read')));
      expect(raw, isNot(contains(_token)));
      expect(raw, isNot(contains('ghp_')));
      for (final MapEntry<String, String> header in request.headers.entries) {
        expect(header.value, isNot(contains(_token)));
        expect(header.value, isNot(contains('ghp_')));
      }
      // 用户消息里的链接文本仍在（只是没有被当成启用工具的信号）。
      expect(raw, contains('github.com/octo/demo'));
    });

    test(
      '后台调用（摘要 / completeOnceText）：文本含 GitHub 链接也不带 readGitHub / githubToken',
      () async {
        final _CapturingBackend backend = _CapturingBackend(
          provider: _provider(),
        );
        const String link = 'https://github.com/octo/demo/blob/main/README.md';
        final String summary = await summarize(
          backend: backend,
          newTurns: <ChatTurn>[
            ChatTurn.user('帮我读 $link'),
            ChatTurn.assistant('好的'),
          ],
        );
        expect(summary, isNotEmpty);
        final String once = await completeOnceText(
          backend: backend,
          system: '系统提示',
          user: '再看一眼 $link',
        );
        expect(once, '好的');
        expect(backend.captured, hasLength(2));
        for (final ChatRequest request in backend.captured) {
          expect(request.readGitHub, isFalse);
          expect(request.githubToken, isEmpty);
          expect(
            request.messages.any(
              (ChatTurn turn) =>
                  turn.isUser && containsGitHubLink(turn.content),
            ),
            isTrue,
            reason: '前提：后台请求的文本里确实有 GitHub 链接',
          );
        }
      },
    );

    test(
      '[回归][低] 非 GitHub 站点 URL 的路径里恰好含 github.com/…：不应自动开启 github_read',
      () async {
        // 消息里没有任何 GitHub 链接，只是另一个站点的路径里出现了 github.com/。
        const String text = '看看 https://example.com/github.com/octo/demo 这个页面';
        expect(containsGitHubLink(text), isFalse);
        final List<http.Request> requests = await _driveChatTurn(
          provider: _provider(),
          settings: settingsWithToken(),
          currentUserText: text,
        );
        expect(
          _declaresTool(_decodeBody(requests.single), 'github_read'),
          isFalse,
        );
      },
      skip: _runSuspectedBugs
          ? false
          : '疑似 bug（低）：containsGitHubLink 正则只要求 github.com/ 前面是非字母数字（含 /），'
                'https://example.com/github.com/octo/demo 会误判为 GitHub 链接并自动声明 github_read'
                '（lib/core/github/github_reader.dart:158-169）。用 '
                '--dart-define=GITHUB_RUN_SUSPECTED_BUGS=true 运行可复现失败。',
    );
  });

  // -------------------------------------------------------------------------
  // 4. 设置页「GitHub 访问令牌」弹层
  // -------------------------------------------------------------------------
  group('SettingsScreen · GitHub 访问令牌弹层', () {
    Future<SettingsStore> pumpSettings(
      WidgetTester tester, {
      String savedToken = '',
    }) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        if (savedToken.isNotEmpty)
          SettingsStore.prefsKey: jsonEncode(
            Settings(
              githubToken: savedToken,
              memoryEnabled: false,
              moodEnabled: false,
              personaEnabled: false,
            ).toJson(),
          ),
      });
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final SettingsStore settingsStore = await SettingsStore.load(prefs);
      final ProviderStore providerStore = await ProviderStore.load(prefs);
      final AppDatabase db = AppDatabase.memory();
      addTearDown(db.close);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            settingsStoreProvider.overrideWithValue(settingsStore),
            providerStoreProvider.overrideWithValue(providerStore),
            databaseProvider.overrideWithValue(db),
          ],
          child: const MaterialApp(home: SettingsScreen()),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      return settingsStore;
    }

    Future<void> openGithubDialog(WidgetTester tester) async {
      final Finder tile = find.widgetWithText(ListTile, 'GitHub 访问令牌');
      await tester.scrollUntilVisible(
        tile,
        240,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();
      expect(tile, findsOneWidget);
      await tester.tap(tile);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('GitHub 访问令牌'), findsWidgets);
    }

    testWidgets('入口行：未配置 / 已配置文案，且已配置时也不显示令牌本身', (WidgetTester tester) async {
      final SettingsStore store = await pumpSettings(tester);
      expect(find.text('未配置 · 公开仓库可直接读；私有库需填写 Token'), findsNothing);
      final Finder tile = find.widgetWithText(ListTile, 'GitHub 访问令牌');
      await tester.scrollUntilVisible(
        tile,
        240,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();
      expect(
        find.descendant(
          of: tile,
          matching: find.text('未配置 · 公开仓库可直接读；私有库需填写 Token'),
        ),
        findsOneWidget,
      );
      await store.patch(githubToken: _token);
      await tester.pump();
      expect(
        find.descendant(
          of: tile,
          matching: find.text('已配置 · 只存本机，只发给 api.github.com'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining(_token), findsNothing);
      expect(find.textContaining('ghp_'), findsNothing);
    });

    testWidgets('弹层：预填已保存令牌且默认遮挡；眼睛按钮切换显示；保存写回新令牌并 trim', (
      WidgetTester tester,
    ) async {
      final SettingsStore store = await pumpSettings(
        tester,
        savedToken: _token,
      );
      await openGithubDialog(tester);

      final Finder dialog = find.byType(AlertDialog);
      expect(dialog, findsOneWidget);
      final Finder field = find.descendant(
        of: dialog,
        matching: find.byType(TextField),
      );
      expect(field, findsOneWidget);
      final TextField widget = tester.widget<TextField>(field);
      expect(widget.obscureText, isTrue, reason: '令牌默认必须以密文显示');
      expect(widget.controller?.text, _token, reason: '已保存的令牌应预填，便于替换');
      // 遮挡状态：底层 EditableText 也必须处于 obscureText（渲染成圆点，而不是明文）。
      final EditableText editable = tester.widget<EditableText>(
        find.descendant(of: dialog, matching: find.byType(EditableText)),
      );
      expect(editable.obscureText, isTrue);
      expect(find.text('留空保存 = 清除已保存的令牌'), findsOneWidget);
      expect(find.textContaining('不会发给聊天模型'), findsOneWidget);

      // 眼睛按钮：显示 → 明文（obscureText=false）→ 隐藏。
      await tester.tap(find.byTooltip('显示'));
      await tester.pump();
      expect(tester.widget<TextField>(field).obscureText, isFalse);
      expect(find.byTooltip('隐藏'), findsOneWidget);
      await tester.tap(find.byTooltip('隐藏'));
      await tester.pump();
      expect(tester.widget<TextField>(field).obscureText, isTrue);

      // 输入新令牌（前后带空格）并保存。
      const String replacement = 'github_pat_new_token_for_dialog_test_only';
      await tester.enterText(field, '  $replacement  ');
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(store.value.githubToken, replacement);
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(SettingsStore.prefsKey), contains(replacement));
      // 弹层关闭，入口行显示「已配置」，但不显示令牌本身。
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('已配置 · 只存本机，只发给 api.github.com'), findsOneWidget);
      expect(find.textContaining(replacement), findsNothing);
      // 等「GitHub 访问令牌已保存」的 toast 定时器自然结束，避免 pending timer。
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('弹层：留空保存 = 清除令牌；取消不改动已保存令牌', (WidgetTester tester) async {
      final SettingsStore store = await pumpSettings(
        tester,
        savedToken: _token,
      );
      await openGithubDialog(tester);

      // 先取消：令牌保持。
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(AlertDialog), findsNothing);
      expect(store.value.githubToken, _token);

      // 再打开，清空并保存。
      await openGithubDialog(tester);
      final Finder field = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(field, '   ');
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(store.value.githubToken, isEmpty);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('未配置 · 公开仓库可直接读；私有库需填写 Token'), findsOneWidget);
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final String persisted = prefs.getString(SettingsStore.prefsKey) ?? '';
      expect(persisted, isNot(contains(_token)));
      expect(persisted, contains('"github_token":""'));

      // 清除后再次打开：输入框应为空，提示文案切回「可选」。
      await openGithubDialog(tester);
      final Finder reopened = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      expect(tester.widget<TextField>(reopened).controller?.text, isEmpty);
      expect(find.text('可选；公开仓库可以不填'), findsOneWidget);
      expect(find.text('留空保存 = 清除已保存的令牌'), findsNothing);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('弹层：键盘完成键（onSubmitted）提交 trim 后的令牌', (
      WidgetTester tester,
    ) async {
      final SettingsStore store = await pumpSettings(tester);
      await openGithubDialog(tester);
      final Finder field = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(field, '  $_token  ');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(store.value.githubToken, _token);
      expect(find.byType(AlertDialog), findsNothing);
      await tester.pump(const Duration(seconds: 3));
    });

    // 疑似 bug（低 / 文案）：没有已保存令牌时留空保存，仍提示「已清除 GitHub 访问令牌」
    // （lib/features/settings/settings_screen.dart:363 只看结果是否为空串）。
    // 默认 skip；加 --dart-define=GITHUB_RUN_SUSPECTED_BUGS=true 可复现失败。
    testWidgets('[回归][低] 从未保存过令牌时在空弹层点保存：不应提示「已清除 GitHub 访问令牌」', (
      WidgetTester tester,
    ) async {
      final SettingsStore store = await pumpSettings(tester);
      expect(store.value.githubToken, isEmpty);
      await openGithubDialog(tester);
      await tester.tap(find.widgetWithText(FilledButton, '保存'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('已清除 GitHub 访问令牌'), findsNothing);
      await tester.pump(const Duration(seconds: 3));
    }, skip: !_runSuspectedBugs);
  });
}

/// 只捕获 ChatRequest、返回固定文本的假后端（不动网络）。
class _CapturingBackend extends OpenAiClient {
  _CapturingBackend({required super.provider});

  final List<ChatRequest> captured = <ChatRequest>[];

  @override
  Stream<ChatEvent> streamChat(ChatRequest request) async* {
    captured.add(request);
    yield const TextDelta('好的');
    yield const Done(finishReason: 'stop');
  }
}
