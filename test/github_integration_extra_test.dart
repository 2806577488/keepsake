// Adversarial integration tests for the OpenAI-compatible client tool loop
// (GitHub reader + external search + server search).
//
// No network: every model request is answered by MockClient.streaming and
// every external service is an in-memory fake.
//
// Tests whose name starts with `[疑似 bug]` document suspected defects found
// by reading lib/core/api/openai_client.dart. They are deliberately NOT
// skipped, so a failing test is the reproduction of the defect.

import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:keepsake/core/api/chat_backend.dart';
import 'package:keepsake/core/api/openai_client.dart';
import 'package:keepsake/core/api/provider_models.dart';
import 'package:keepsake/core/api/sse.dart' show sseInterruptedMessage;
import 'package:keepsake/core/brain/brain_character.dart' show completeOnceText;
import 'package:keepsake/core/chat/summarizer.dart' show summarize;
import 'package:keepsake/core/github/github_reader.dart';
import 'package:keepsake/core/search/web_search.dart';

// ---------------------------------------------------------------------------
// Providers
// ---------------------------------------------------------------------------

AiProvider _kado() => AiProvider(
  id: 'p-kado',
  presetId: presetKadoId,
  name: 'Kado',
  baseUrl: kKadoBaseUrl,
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

AiProvider _customOpenAi() => const AiProvider(
  id: 'p-custom',
  presetId: presetCustomOpenAiId,
  name: '自定义（OpenAI 兼容）',
  baseUrl: 'https://api.example.com/v1',
  apiKey: 'sk-custom',
  model: 'custom-model',
  supportsThinking: true,
  supportsSearch: true,
);

// ---------------------------------------------------------------------------
// SSE / wire helpers
// ---------------------------------------------------------------------------

Map<String, Object?> _delta(
  Map<String, Object?> delta, {
  Object? finishReason,
}) => <String, Object?>{
  'choices': <Object?>[
    <String, Object?>{
      'index': 0,
      'delta': delta,
      'finish_reason': finishReason,
    },
  ],
};

Map<String, Object?> _finishChunk(String reason) =>
    _delta(const <String, Object?>{}, finishReason: reason);

Map<String, Object?> _usageChunk() => <String, Object?>{
  'choices': <Object?>[],
  'usage': <String, Object?>{'prompt_tokens': 11, 'completion_tokens': 3},
};

String _sseBody(List<Map<String, Object?>> chunks) =>
    '${chunks.map((chunk) => 'data: ${jsonEncode(chunk)}\n\n').join()}'
    'data: [DONE]\n\n';

String _textSse(
  String text, {
  String? reasoning,
  String finishReason = 'stop',
  bool includeUsage = true,
}) {
  final chunks = <Map<String, Object?>>[];
  if (reasoning != null && reasoning.isNotEmpty) {
    chunks.add(_delta(<String, Object?>{'reasoning_content': reasoning}));
  }
  if (text.isNotEmpty) {
    chunks.add(_delta(<String, Object?>{'content': text}));
  } else {
    chunks.add(
      _delta(const <String, Object?>{'role': 'assistant', 'content': ''}),
    );
  }
  chunks.add(_finishChunk(finishReason));
  if (includeUsage) chunks.add(_usageChunk());
  return _sseBody(chunks);
}

/// One `delta.tool_calls[]` fragment. Omitted fields are simply not sent,
/// which lets a test split id / name / arguments across arbitrary chunks.
Map<String, Object?> _toolDeltaChunk({
  required int index,
  String? id,
  String? name,
  String? arguments,
}) => _delta(<String, Object?>{
  'tool_calls': <Object?>[
    <String, Object?>{
      'index': index,
      'id': ?id,
      if (name != null || arguments != null) 'type': 'function',
      'function': <String, Object?>{'name': ?name, 'arguments': ?arguments},
    },
  ],
});

class _Spec {
  const _Spec(this.name, this.arguments, {this.id});

  final String? id;
  final String name;

  /// JSON string, or any JSON-encodable object.
  final Object arguments;
}

/// A complete tool call delivered in a single SSE chunk (one per index).
String _toolSse(List<_Spec> calls) {
  final chunks = <Map<String, Object?>>[];
  for (var i = 0; i < calls.length; i++) {
    final call = calls[i];
    chunks.add(
      _toolDeltaChunk(
        index: i,
        id: call.id ?? 'call_$i',
        name: call.name,
        arguments: call.arguments is String
            ? call.arguments as String
            : jsonEncode(call.arguments),
      ),
    );
  }
  chunks.add(_finishChunk('tool_calls'));
  return _sseBody(chunks);
}

http.StreamedResponse _sseResponse(String body) => http.StreamedResponse(
  Stream<List<int>>.value(utf8.encode(body)),
  200,
  headers: const <String, String>{
    'content-type': 'text/event-stream; charset=utf-8',
  },
);

http.StreamedResponse _jsonResponse(Object body, {int status = 200}) =>
    http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode(jsonEncode(body))),
      status,
      headers: const <String, String>{'content-type': 'application/json'},
    );

// ---------------------------------------------------------------------------
// Capturing mock transport + session harness
// ---------------------------------------------------------------------------

class _Captured {
  _Captured({
    required this.url,
    required this.headers,
    required this.raw,
    required this.body,
  });

  final Uri url;
  final Map<String, String> headers;
  final String raw;
  final Map<String, Object?> body;
}

List<Map<String, Object?>> _messagesOf(_Captured request) =>
    (request.body['messages'] as List).cast<Map<String, Object?>>();

List<Map<String, Object?>> _toolMessagesOf(_Captured request) =>
    _messagesOf(request).where((message) => message['role'] == 'tool').toList();

List<Map<String, Object?>> _assistantToolMessagesOf(_Captured request) =>
    _messagesOf(request)
        .where(
          (message) =>
              message['role'] == 'assistant' && message['tool_calls'] != null,
        )
        .toList();

/// `tools[]` as short labels: `fn:<name>` for client function tools and
/// `type:<type>` for server tools; empty when the body has no `tools` key.
List<String> _toolLabels(_Captured request) {
  final tools = request.body['tools'];
  if (tools == null) return const <String>[];
  return <String>[
    for (final raw in tools as List)
      if (raw is Map && raw['type'] == 'function')
        'fn:${(raw['function'] as Map)['name']}'
      else
        'type:${(raw as Map)['type']}',
  ];
}

class _TrackingClient extends http.BaseClient {
  _TrackingClient(this._inner);

  final http.Client _inner;
  int closeCount = 0;

  bool get closed => closeCount > 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _inner.send(request);

  @override
  void close() {
    closeCount++;
    _inner.close();
  }
}

class _FakeModel {
  _FakeModel(this.handler);

  final FutureOr<http.StreamedResponse> Function(_Captured request) handler;
  final List<_Captured> requests = <_Captured>[];
  final List<_TrackingClient> clients = <_TrackingClient>[];
}

MockClient _mockFor(_FakeModel model) =>
    MockClient.streaming((request, bodyStream) async {
      final raw = utf8.decode(await bodyStream.toBytes());
      final captured = _Captured(
        url: request.url,
        headers: Map<String, String>.from(request.headers),
        raw: raw,
        body: Map<String, Object?>.from(jsonDecode(raw) as Map),
      );
      model.requests.add(captured);
      return await model.handler(captured);
    });

class _Session {
  _Session(
    this.provider, {
    required FutureOr<http.StreamedResponse> Function(_Captured request)
    handler,
    WebSearchService? webSearchService,
    GitHubFileService? githubService,
  }) : model = _FakeModel(handler) {
    backend = OpenAiClient(
      provider: provider,
      clientFactory: () {
        final client = _TrackingClient(_mockFor(model));
        model.clients.add(client);
        return client;
      },
      webSearchService: webSearchService,
      githubService: githubService,
    );
  }

  final AiProvider provider;
  final _FakeModel model;
  late final OpenAiClient backend;

  List<_Captured> get requests => model.requests;

  Future<_Outcome> send({
    List<ChatTurn>? messages,
    bool search = false,
    WebSearchConfig? webSearch,
    bool readGitHub = false,
    String githubToken = '',
    bool thinking = false,
    Object? thinkingLevel,
    String? systemPrompt,
    int? maxTokens,
    List<String>? stop,
    Map<String, Object?>? metadata,
  }) {
    return _run(
      backend,
      ChatRequest(
        provider: provider,
        messages: messages ?? <ChatTurn>[const ChatTurn.user('hi')],
        search: search,
        webSearch: webSearch,
        readGitHub: readGitHub,
        githubToken: githubToken,
        thinking: thinking,
        thinkingLevel: thinkingLevel,
        systemPrompt: systemPrompt,
        maxTokens: maxTokens,
        stop: stop,
        metadata: metadata,
      ),
    );
  }
}

class _Outcome {
  final List<ChatEvent> events = <ChatEvent>[];
  final List<Object> errors = <Object>[];

  String get text =>
      events.whereType<TextDelta>().map((event) => event.text).join();

  String get thinking =>
      events.whereType<ThinkingDelta>().map((event) => event.text).join();

  List<Done> get dones => events.whereType<Done>().toList();

  List<ToolResult> get toolResults => events.whereType<ToolResult>().toList();

  List<Failure> get failures => events.whereType<Failure>().toList();
}

Future<_Outcome> _run(OpenAiClient backend, ChatRequest request) async {
  final outcome = _Outcome();
  final finished = Completer<void>();
  backend
      .streamChat(request)
      .listen(
        outcome.events.add,
        onError: (Object error, StackTrace stackTrace) =>
            outcome.errors.add(error),
        onDone: () {
          if (!finished.isCompleted) finished.complete();
        },
        cancelOnError: false,
      );
  await finished.future.timeout(const Duration(seconds: 5));
  await pumpEventQueue();
  return outcome;
}

// ---------------------------------------------------------------------------
// In-memory services
// ---------------------------------------------------------------------------

class _FakeGitHub implements GitHubFileService {
  _FakeGitHub({this.error, Map<String, Object?>? data, this.gate})
    : data =
          data ??
          <String, Object?>{
            'ok': true,
            'kind': 'file',
            'repository': 'octo/demo',
            'ref': 'main',
            'path': 'README.md',
            'total_lines': 3,
            'has_more': false,
            'content': '   1| github-body line',
          };

  final Object? error;
  final Map<String, Object?> data;
  final Completer<void>? gate;
  final List<Map<String, Object?>> calls = <Map<String, Object?>>[];
  int readStarted = 0;
  int disposeCount = 0;

  @override
  Future<GitHubReadResult> read({
    required String url,
    String? path,
    String? ref,
    int startLine = 1,
    int startColumn = 1,
    int lineCount = kGitHubToolDefaultLines,
  }) async {
    readStarted++;
    calls.add(<String, Object?>{
      'url': url,
      'path': path,
      'ref': ref,
      'startLine': startLine,
      'startColumn': startColumn,
      'lineCount': lineCount,
    });
    final hold = gate;
    if (hold != null) await hold.future;
    final failure = error;
    if (failure != null) throw failure;
    return GitHubReadResult(data);
  }

  @override
  void dispose() {
    disposeCount++;
  }
}

class _FakeSearch implements WebSearchService {
  _FakeSearch({
    this.fetchSupported = true,
    this.error,
    this.pageContent = '页面正文',
    List<WebSearchItem>? items,
  }) : items =
           items ??
           const <WebSearchItem>[
             WebSearchItem(
               url: 'https://example.com/a',
               title: '结果 A',
               snippet: '摘要 A',
               summary: '摘要内容 A',
             ),
           ];

  final bool fetchSupported;
  final Object? error;
  final String pageContent;
  final List<WebSearchItem> items;
  final List<String> queries = <String>[];
  final List<int> counts = <int>[];
  final List<String> fetchedUrls = <String>[];
  int disposeCount = 0;

  @override
  bool get isConfigured => true;

  @override
  bool get supportsFetch => fetchSupported;

  @override
  Future<List<WebSearchItem>> search(String query, {int count = 8}) async {
    queries.add(query);
    counts.add(count);
    final failure = error;
    if (failure != null) throw failure;
    return items;
  }

  @override
  Future<WebFetchPage> fetchPage(String url) async {
    fetchedUrls.add(url);
    if (!fetchSupported) {
      throw const ApiError('不支持抓取', kind: ApiErrorKind.parse);
    }
    return WebFetchPage(url: url, title: '页面标题', content: pageContent);
  }

  @override
  void dispose() {
    disposeCount++;
  }
}

/// Session whose first round calls [name] with [arguments] and whose second
/// round answers with plain text.
({_Session session, _FakeGitHub github}) _githubToolSession(
  String arguments, {
  String name = 'github_read',
  String? id = 'call_1',
  _FakeGitHub? github,
}) {
  final fake = github ?? _FakeGitHub();
  late final _Session session;
  session = _Session(
    _kado(),
    githubService: fake,
    handler: (_) {
      if (session.requests.length == 1) {
        return _sseResponse(
          name == 'github_read'
              // Raw chunks so the generated `id` can be omitted on purpose.
              ? _sseBody(<Map<String, Object?>>[
                  _toolDeltaChunk(
                    index: 0,
                    id: id,
                    name: name,
                    arguments: arguments,
                  ),
                  _finishChunk('tool_calls'),
                ])
              : _toolSse(<_Spec>[_Spec(name, arguments, id: id)]),
        );
      }
      return _sseResponse(_textSse('after-tool'));
    },
  );
  return (session: session, github: fake);
}

const WebSearchConfig _externalSearch = WebSearchConfig(
  mode: WebSearchMode.external,
  apiKey: 'search-key',
);

void main() {
  // -------------------------------------------------------------------------
  // 1. Request gating + background requests
  // -------------------------------------------------------------------------

  group('请求门控与后台请求', () {
    test(
      'readGitHub=false：带 GitHub 链接也走旧路径，不声明工具、不调用 GitHub、请求里不带 Token',
      () async {
        final github = _FakeGitHub();
        final session = _Session(
          _kado(),
          githubService: github,
          handler: (_) => _sseResponse(_textSse('plain')),
        );
        const token = 'ghp_should_never_leave_keepsake';
        final outcome = await session.send(
          messages: <ChatTurn>[
            const ChatTurn.user(
              '看看 https://github.com/octo/demo/blob/main/README.md',
            ),
          ],
          githubToken: token,
        );
        expect(outcome.errors, isEmpty);
        expect(outcome.text, 'plain');
        expect(outcome.dones.single.finishReason, 'stop');
        expect(session.requests, hasLength(1));
        final request = session.requests.single;
        expect(request.body.containsKey('tools'), isFalse);
        expect(request.raw, isNot(contains('github_read')));
        expect(request.raw, isNot(contains(token)));
        expect(github.calls, isEmpty);
        expect(request.headers['x-kado-web-search'], 'off');
        expect(request.headers['authorization'], 'Bearer kado_live_test_key');
        expect(session.model.clients.single.closeCount, 1);
      },
    );

    test('readGitHub=false + 服务端联网（DeepSeek）：仍声明 DeepSeek 服务端工具并回传历史 reasoning_content', () async {
      final github = _FakeGitHub();
      final session = _Session(
        _deepSeek(),
        githubService: github,
        handler: (_) => _sseResponse(_textSse('server-answer')),
      );
      final outcome = await session.send(
        search: true,
        messages: <ChatTurn>[
          const ChatTurn.user('第一问'),
          const ChatTurn.assistant('第一答', reasoningContent: '  之前想过  '),
          const ChatTurn.user('看看 https://github.com/octo/demo'),
        ],
      );
      expect(outcome.errors, isEmpty);
      expect(outcome.text, 'server-answer');
      expect(session.requests, hasLength(1));
      final request = session.requests.single;
      expect(request.body['tools'], <Object?>[
        <String, Object?>{'type': 'deepseek_web_search'},
        <String, Object?>{'type': 'deepseek_read_url'},
      ]);
      expect(request.raw, isNot(contains('github_read')));
      expect(github.calls, isEmpty);
      final messages = _messagesOf(request);
      final assistant = messages.firstWhere(
        (message) => message['role'] == 'assistant',
      );
      expect(assistant['reasoning_content'], '之前想过');
      expect(request.body['thinking'], <String, Object?>{'type': 'disabled'});
      expect(request.headers.containsKey('x-kado-web-search'), isFalse);
      expect(request.headers['authorization'], 'Bearer sk-test');
    });

    test('readGitHub=true + search=false（Kado）：客户端工具路径；每轮都带 github_read、关闭内置搜索、不发 thinking', () async {
      final github = _FakeGitHub();
      late final _Session session;
      session = _Session(
        _kado(),
        githubService: github,
        handler: (_) {
          if (session.requests.length == 1) {
            return _sseResponse(
              _toolSse(<_Spec>[
                _Spec('github_read', <String, Object?>{
                  'url': 'https://github.com/octo/demo',
                }, id: 'call_a'),
              ]),
            );
          }
          return _sseResponse(_textSse('read-ok'));
        },
      );
      final outcome = await session.send(
        readGitHub: true,
        messages: <ChatTurn>[
          const ChatTurn.user('读 https://github.com/octo/demo'),
        ],
      );
      expect(outcome.errors, isEmpty);
      expect(outcome.text, 'read-ok');
      expect(outcome.dones.single.finishReason, 'stop');
      expect(session.requests, hasLength(2));
      for (final request in session.requests) {
        expect(_toolLabels(request), <String>['fn:github_read']);
        expect(request.headers['x-kado-web-search'], 'off');
        expect(request.headers['authorization'], 'Bearer kado_live_test_key');
        expect(request.body['safety_identifier'], 'keepsake_p-kado');
        expect(request.body.containsKey('thinking'), isFalse);
        expect(request.body.containsKey('reasoning_effort'), isFalse);
        expect(request.raw, isNot(contains('deepseek_web_search')));
      }
      expect(github.calls, hasLength(1));
      expect(github.calls.single['url'], 'https://github.com/octo/demo');
      final second = session.requests[1];
      final assistant = _assistantToolMessagesOf(second).single;
      final call = (assistant['tool_calls'] as List).single as Map;
      expect(call['type'], 'function');
      expect((call['function'] as Map)['name'], 'github_read');
      expect(
        (call['function'] as Map)['arguments'],
        jsonEncode(<String, Object?>{'url': 'https://github.com/octo/demo'}),
      );
      final toolMessage = _toolMessagesOf(second).single;
      expect(toolMessage['tool_call_id'], 'call_a');
      expect(toolMessage['content'], jsonEncode(github.data));
      expect(session.model.clients.single.closeCount, 1);
    });

    test(
      '后台一次性请求（completeOnceText / summarize）：即使文本含 GitHub 链接也不给模型加工具',
      () async {
        for (final provider in <AiProvider>[_kado(), _deepSeek()]) {
          final github = _FakeGitHub();
          final session = _Session(
            provider,
            githubService: github,
            handler: (_) => _sseResponse(_textSse('后台结果')),
          );
          final once = await completeOnceText(
            backend: session.backend,
            system: 'sys',
            user: '请总结 https://github.com/octo/demo/blob/main/README.md',
          );
          expect(once, '后台结果', reason: provider.name);
          final first = session.requests.single;
          expect(
            first.body.containsKey('tools'),
            isFalse,
            reason: '${provider.name}: completeOnceText',
          );
          expect(first.raw, isNot(contains('github_read')));
          expect(github.calls, isEmpty);

          final summary = await summarize(
            backend: session.backend,
            newTurns: <ChatTurn>[
              const ChatTurn.user('读 https://github.com/octo/demo'),
            ],
          );
          expect(summary, '后台结果', reason: provider.name);
          expect(session.requests, hasLength(2));
          final second = session.requests.last;
          expect(
            second.body.containsKey('tools'),
            isFalse,
            reason: '${provider.name}: summarize',
          );
          expect(second.raw, isNot(contains('github_read')));
          expect(github.calls, isEmpty);
          expect(second.body['max_tokens'], isNotNull);
          // Both helpers default to search=false: Kado closes built-in search,
          // DeepSeek sends explicit thinking=disabled.
          if (isKadoProvider(provider)) {
            expect(second.headers['x-kado-web-search'], 'off');
            expect(second.body.containsKey('thinking'), isFalse);
          } else {
            expect(second.body['thinking'], <String, Object?>{
              'type': 'disabled',
            });
          }
        }
      },
    );
  });

  // -------------------------------------------------------------------------
  // 2. Kado vs DeepSeek: tool declarations, headers, thinking
  // -------------------------------------------------------------------------

  group('Kado / DeepSeek 工具声明与请求头矩阵', () {
    test('readGitHub × search × 外部搜索配置：tools 列表 / Kado 搜索头 / safety_identifier / thinking 字段', () async {
      final cases = <_MatrixCase>[
        _MatrixCase(
          'Kado: search=false, github=false',
          _kado(),
          search: false,
          readGitHub: false,
          tools: const <String>[],
          kadoSearchHeader: 'off',
        ),
        _MatrixCase(
          'Kado: search=true(内置), github=false',
          _kado(),
          search: true,
          readGitHub: false,
          tools: const <String>[],
          kadoSearchHeader: null,
        ),
        _MatrixCase(
          'Kado: search=false, github=true',
          _kado(),
          search: false,
          readGitHub: true,
          tools: const <String>['fn:github_read'],
          kadoSearchHeader: 'off',
        ),
        _MatrixCase(
          'Kado: search=true(内置), github=true',
          _kado(),
          search: true,
          readGitHub: true,
          tools: const <String>['fn:github_read'],
          kadoSearchHeader: null,
        ),
        _MatrixCase(
          'Kado: search=true, external, github=true',
          _kado(),
          search: true,
          readGitHub: true,
          external: true,
          tools: const <String>[
            'fn:web_search',
            'fn:read_url',
            'fn:github_read',
          ],
          kadoSearchHeader: 'off',
        ),
        _MatrixCase(
          'Kado: search=true, external, github=false',
          _kado(),
          search: true,
          readGitHub: false,
          external: true,
          tools: const <String>['fn:web_search', 'fn:read_url'],
          kadoSearchHeader: 'off',
        ),
        _MatrixCase(
          'Kado: search=false, external, github=true (搜索关时外部配置不生效)',
          _kado(),
          search: false,
          readGitHub: true,
          external: true,
          tools: const <String>['fn:github_read'],
          kadoSearchHeader: 'off',
        ),
        _MatrixCase(
          'DeepSeek: search=false, github=false',
          _deepSeek(),
          search: false,
          readGitHub: false,
          tools: const <String>[],
        ),
        _MatrixCase(
          'DeepSeek: search=true(服务端), github=false',
          _deepSeek(),
          search: true,
          readGitHub: false,
          tools: const <String>[
            'type:deepseek_web_search',
            'type:deepseek_read_url',
          ],
        ),
        _MatrixCase(
          'DeepSeek: search=false, github=true',
          _deepSeek(),
          search: false,
          readGitHub: true,
          tools: const <String>['fn:github_read'],
        ),
        _MatrixCase(
          'DeepSeek: search=true, external, github=true',
          _deepSeek(),
          search: true,
          readGitHub: true,
          external: true,
          tools: const <String>[
            'fn:web_search',
            'fn:read_url',
            'fn:github_read',
          ],
        ),
        _MatrixCase(
          'DeepSeek: search=true, external, github=false',
          _deepSeek(),
          search: true,
          readGitHub: false,
          external: true,
          tools: const <String>['fn:web_search', 'fn:read_url'],
        ),
        _MatrixCase(
          'Custom(OpenAI): search=true(旧服务端路径), github=false',
          _customOpenAi(),
          search: true,
          readGitHub: false,
          tools: const <String>[
            'type:deepseek_web_search',
            'type:deepseek_read_url',
          ],
        ),
        _MatrixCase(
          'Custom(OpenAI): search=true, external, github=true',
          _customOpenAi(),
          search: true,
          readGitHub: true,
          external: true,
          tools: const <String>[
            'fn:web_search',
            'fn:read_url',
            'fn:github_read',
          ],
        ),
      ];

      for (final entry in cases) {
        final github = _FakeGitHub();
        final session = _Session(
          entry.provider,
          githubService: github,
          webSearchService: entry.external ? _FakeSearch() : null,
          handler: (_) => _sseResponse(_textSse('ok')),
        );
        final outcome = await session.send(
          search: entry.search,
          readGitHub: entry.readGitHub,
          webSearch: entry.external ? _externalSearch : null,
          messages: <ChatTurn>[
            const ChatTurn.user('看看 https://github.com/octo/demo'),
          ],
        );
        final reason = entry.name;
        expect(outcome.errors, isEmpty, reason: reason);
        expect(outcome.dones.single.finishReason, 'stop', reason: reason);
        expect(session.requests, hasLength(1), reason: reason);
        final request = session.requests.single;
        expect(_toolLabels(request), entry.tools, reason: reason);
        if (entry.kadoSearchHeader == null) {
          expect(
            request.headers.containsKey('x-kado-web-search'),
            isFalse,
            reason: reason,
          );
        } else {
          expect(
            request.headers['x-kado-web-search'],
            entry.kadoSearchHeader,
            reason: reason,
          );
        }
        expect(
          request.headers['authorization'],
          'Bearer ${entry.provider.apiKey}',
          reason: reason,
        );
        final kado = isKadoProvider(entry.provider);
        if (kado) {
          expect(
            request.body['safety_identifier'],
            'keepsake_${entry.provider.id}',
            reason: reason,
          );
          expect(request.body.containsKey('thinking'), isFalse, reason: reason);
        } else {
          expect(
            request.body.containsKey('safety_identifier'),
            isFalse,
            reason: reason,
          );
          expect(request.body['thinking'], <String, Object?>{
            'type': 'disabled',
          }, reason: reason);
        }
        // Merely declaring tools must never execute one.
        expect(github.calls, isEmpty, reason: reason);
        expect(request.raw, isNot(contains('githubToken')), reason: reason);
      }
    });

    test('思考字段：Kado 只发 reasoning_effort，DeepSeek 发 thinking + reasoning_effort；工具轮 reasoning_content 在下一轮回传', () async {
      for (final provider in <AiProvider>[_kado(), _deepSeek()]) {
        final github = _FakeGitHub();
        late final _Session session;
        session = _Session(
          provider,
          githubService: github,
          handler: (_) {
            final round = session.requests.length;
            if (round == 1) {
              return _sseResponse(
                _sseBody(<Map<String, Object?>>[
                  _delta(<String, Object?>{'reasoning_content': '先读 README'}),
                  _toolDeltaChunk(
                    index: 0,
                    id: 'call_1',
                    name: 'github_read',
                    arguments: '{"url":"octo/demo"}',
                  ),
                  _finishChunk('tool_calls'),
                ]),
              );
            }
            return _sseResponse(_textSse('想完了', reasoning: '根据 README'));
          },
        );
        final outcome = await session.send(
          readGitHub: true,
          thinking: true,
          thinkingLevel: '高',
        );
        final reason = provider.name;
        expect(outcome.errors, isEmpty, reason: reason);
        expect(outcome.text, '想完了', reason: reason);
        expect(outcome.thinking, '先读 README根据 README', reason: reason);
        expect(outcome.dones.single.finishReason, 'stop', reason: reason);
        expect(session.requests, hasLength(2), reason: reason);
        for (final request in session.requests) {
          expect(request.body['reasoning_effort'], 'max', reason: reason);
          if (isKadoProvider(provider)) {
            expect(
              request.body.containsKey('thinking'),
              isFalse,
              reason: reason,
            );
          } else {
            expect(request.body['thinking'], <String, Object?>{
              'type': 'enabled',
            }, reason: reason);
          }
        }
        final assistant = _assistantToolMessagesOf(session.requests[1]);
        expect(assistant, hasLength(1), reason: reason);
        expect(assistant.single['reasoning_content'], '先读 README');
        expect(assistant.single['content'], isNull);
        final toolMessage = _toolMessagesOf(session.requests[1]).single;
        expect(toolMessage['tool_call_id'], 'call_1');
        expect(toolMessage['content'], jsonEncode(github.data));
      }
    });

    test('对照：search=true（外部搜索）+ GitHub + DeepSeek 思考时，历史 assistant 的 reasoning_content 会随请求回传', () async {
      final session = _Session(
        _deepSeek(),
        webSearchService: _FakeSearch(),
        githubService: _FakeGitHub(),
        handler: (_) => _sseResponse(_textSse('ok')),
      );
      final outcome = await session.send(
        search: true,
        webSearch: _externalSearch,
        readGitHub: true,
        thinking: true,
        thinkingLevel: '高',
        messages: <ChatTurn>[
          const ChatTurn.user('第一问'),
          const ChatTurn.assistant('第一答', reasoningContent: '历史思考原文'),
          const ChatTurn.user('读 https://github.com/octo/demo'),
        ],
      );
      expect(outcome.errors, isEmpty);
      final request = session.requests.single;
      expect(_toolLabels(request), <String>[
        'fn:web_search',
        'fn:read_url',
        'fn:github_read',
      ]);
      final assistant = _messagesOf(request)
          .firstWhere((message) => message['role'] == 'assistant');
      expect(assistant['reasoning_content'], '历史思考原文');
    });

    test('[疑似 bug] DeepSeek 思考 + GitHub（search=false）：请求声明了 tools，但历史 assistant 的 reasoning_content 被丢弃', () async {
      final session = _Session(
        _deepSeek(),
        githubService: _FakeGitHub(),
        handler: (_) => _sseResponse(_textSse('ok')),
      );
      final outcome = await session.send(
        readGitHub: true,
        thinking: true,
        thinkingLevel: '高',
        messages: <ChatTurn>[
          const ChatTurn.user('第一问'),
          const ChatTurn.assistant('第一答', reasoningContent: '历史思考原文'),
          const ChatTurn.user('读 https://github.com/octo/demo'),
        ],
      );
      expect(outcome.errors, isEmpty);
      final request = session.requests.single;
      expect(_toolLabels(request), <String>['fn:github_read']);
      expect(request.body['thinking'], <String, Object?>{'type': 'enabled'});
      final assistant = _messagesOf(request)
          .firstWhere((message) => message['role'] == 'assistant');
      // _buildMessages 只在 request.search 时回传 reasoning_content；
      // readGitHub=true 同样会让请求带 tools，但 search=false 时历史思考被丢弃。
      expect(
        assistant['reasoning_content'],
        '历史思考原文',
        reason: '带 tools 的请求必须回传历史 reasoning_content（本请求声明了 github_read）',
      );
    });
  });

  // -------------------------------------------------------------------------
  // 3. github_read definition + argument parsing
  // -------------------------------------------------------------------------

  group('github_read 工具定义与参数解析', () {
    test('工具定义：function/github_read、必填 url、六个属性、line_count 1..400 且说明默认 200/最多 400', () async {
      final h = _githubToolSession('{"url":"octo/demo"}');
      final outcome = await h.session.send(readGitHub: true);
      expect(outcome.errors, isEmpty);
      expect(outcome.text, 'after-tool');
      final tools = (h.session.requests.first.body['tools'] as List)
          .cast<Map<String, Object?>>();
      expect(tools, hasLength(1));
      final tool = tools.single;
      expect(tool['type'], 'function');
      final function = (tool['function'] as Map).cast<String, Object?>();
      expect(function['name'], 'github_read');
      expect('${function['description']}', contains('GitHub 访问令牌'));
      expect('${function['description']}', contains('绝对不要让用户在聊天里发送或粘贴 Token'));
      final schema = (function['parameters'] as Map).cast<String, Object?>();
      expect(schema['type'], 'object');
      expect(schema['required'], <String>['url']);
      final properties = (schema['properties'] as Map).cast<String, Object?>();
      expect(properties.keys.toSet(), <String>{
        'url',
        'path',
        'ref',
        'start_line',
        'start_column',
        'line_count',
      });
      for (final key in <String>['url', 'path', 'ref']) {
        final property = (properties[key] as Map).cast<String, Object?>();
        expect(property['type'], 'string', reason: key);
      }
      for (final key in <String>['start_line', 'start_column', 'line_count']) {
        final property = (properties[key] as Map).cast<String, Object?>();
        expect(property['type'], 'integer', reason: key);
        expect(property['minimum'], 1, reason: key);
      }
      final lineCount = (properties['line_count'] as Map)
          .cast<String, Object?>();
      expect(lineCount['maximum'], 400);
      expect('${lineCount['description']}', contains('默认 200'));
      expect('${lineCount['description']}', contains('最多 400'));
    });

    test('参数解析：字符串数字、缺省值、首尾空白裁剪、宽松类型与 line_count 上下夹紧', () async {
      Map<String, Object?> args({
        String url = 'octo/demo',
        String? path,
        String? ref,
        int startLine = 1,
        int startColumn = 1,
        int lineCount = 200,
      }) => <String, Object?>{
        'url': url,
        'path': path,
        'ref': ref,
        'startLine': startLine,
        'startColumn': startColumn,
        'lineCount': lineCount,
      };

      final cases = <(String, Map<String, Object?>)>[
        (
          '{"url":"octo/demo","path":"  lib/a.dart  ","ref":"  dev  ","start_line":"7","start_column":"9","line_count":"12"}',
          args(
            path: 'lib/a.dart',
            ref: 'dev',
            startLine: 7,
            startColumn: 9,
            lineCount: 12,
          ),
        ),
        ('{"url":"  octo/demo  "}', args(url: 'octo/demo')),
        ('{"url":"octo/demo","path":"   ","ref":""}', args()),
        ('{"url":"octo/demo","path":null,"ref":null}', args()),
        (
          '{"url":"octo/demo","start_line":5,"start_column":2,"line_count":9999}',
          args(startLine: 5, startColumn: 2, lineCount: 400),
        ),
        (
          '{"url":"octo/demo","line_count":"9999","start_line":"-3"}',
          args(lineCount: 400),
        ),
        ('{"url":"octo/demo","line_count":0}', args(lineCount: 1)),
        ('{"url":"octo/demo","line_count":-5}', args(lineCount: 1)),
        ('{"url":"octo/demo","line_count":"0"}', args(lineCount: 1)),
        ('{"url":"octo/demo","line_count":"-9"}', args(lineCount: 1)),
        ('{"url":"octo/demo","line_count":" 7 "}', args(lineCount: 7)),
        ('{"url":"octo/demo","line_count":"abc"}', args(lineCount: 200)),
        ('{"url":"octo/demo","line_count":12.0}', args(lineCount: 12)),
        (
          '{"url":"octo/demo","start_line":2.9,"start_column":3.7,"line_count":4.8}',
          args(startLine: 2, startColumn: 3, lineCount: 4),
        ),
        ('{"url":"octo/demo","start_line":0,"start_column":-2}', args()),
        ('{"url":"octo/demo","start_line":"abc","start_column":"  "}', args()),
        ('{"url":"octo/demo","line_count":400}', args(lineCount: 400)),
        ('{"url":"octo/demo","line_count":401}', args(lineCount: 400)),
        ('{"url":"octo/demo","line_count":"401"}', args(lineCount: 400)),
      ];

      for (final entry in cases) {
        final h = _githubToolSession(entry.$1);
        final outcome = await h.session.send(readGitHub: true);
        expect(outcome.errors, isEmpty, reason: entry.$1);
        expect(h.github.calls, hasLength(1), reason: entry.$1);
        expect(h.github.calls.single, entry.$2, reason: entry.$1);
      }
    });

    test('缺 url / 非法 JSON / 非对象参数：不调用服务、回填明确错误、循环继续', () async {
      for (final raw in <String>[
        '{}',
        '{"url":"   "}',
        '{"url":null}',
        '{"url":""}',
        'not json',
        '[1,2]',
        '',
      ]) {
        final h = _githubToolSession(raw, id: 'call_bad');
        final outcome = await h.session.send(readGitHub: true);
        expect(outcome.errors, isEmpty, reason: raw);
        expect(outcome.text, 'after-tool', reason: raw);
        expect(h.github.calls, isEmpty, reason: raw);
        expect(h.session.requests, hasLength(2), reason: raw);
        final toolMessage = _toolMessagesOf(h.session.requests[1]).single;
        expect(toolMessage['tool_call_id'], 'call_bad', reason: raw);
        expect(
          toolMessage['content'],
          '缺少 url 参数，请重新调用 github_read。',
          reason: raw,
        );
        expect(outcome.dones.single.finishReason, 'stop', reason: raw);
      }
    });

    test('未知工具名：回填「未知工具：…」并继续下一轮，不触碰 GitHub/搜索', () async {
      final github = _FakeGitHub();
      final search = _FakeSearch();
      late final _Session session;
      session = _Session(
        _kado(),
        webSearchService: search,
        githubService: github,
        handler: (_) {
          if (session.requests.length == 1) {
            return _sseResponse(
              _toolSse(<_Spec>[
                _Spec('delete_everything', <String, Object?>{
                  'url': 'octo/demo',
                }, id: 'call_x'),
              ]),
            );
          }
          return _sseResponse(_textSse('ok'));
        },
      );
      final outcome = await session.send(
        search: true,
        webSearch: _externalSearch,
        readGitHub: true,
      );
      expect(outcome.errors, isEmpty);
      expect(outcome.text, 'ok');
      expect(github.calls, isEmpty);
      expect(search.queries, isEmpty);
      expect(session.requests, hasLength(2));
      final toolMessage = _toolMessagesOf(session.requests[1]).single;
      expect(toolMessage['tool_call_id'], 'call_x');
      expect(toolMessage['content'], '未知工具：delete_everything');
      expect(outcome.dones.single.finishReason, 'stop');
    });
  });

  // -------------------------------------------------------------------------
  // 4. Streamed tool_call fragments / multiple calls / non-stream fallback
  // -------------------------------------------------------------------------

  group('流式 tool_calls 分片与多调用', () {
    test('参数分片跨多个 SSE 事件、且每个事件再被切成 5 字节网络块（UTF-8 多字节截断）仍能拼回', () async {
      final github = _FakeGitHub();
      const args = '{"url":"octo/demo","path":"文档/说明.md","line_count":6}';
      final raw = _sseBody(<Map<String, Object?>>[
        _toolDeltaChunk(
          index: 0,
          id: 'call_frag',
          name: 'github_read',
          arguments: '{"url":"octo/demo","path":"文',
        ),
        _toolDeltaChunk(index: 0, arguments: '档/说'),
        _toolDeltaChunk(index: 0, arguments: '明.md","line_count":6}'),
        _finishChunk('tool_calls'),
      ]);
      final bytes = utf8.encode(raw);
      final pieces = <List<int>>[
        for (var i = 0; i < bytes.length; i += 5)
          bytes.sublist(i, i + 5 > bytes.length ? bytes.length : i + 5),
      ];
      expect(pieces.length, greaterThan(8));
      late final _Session session;
      session = _Session(
        _kado(),
        githubService: github,
        handler: (_) {
          if (session.requests.length == 1) {
            return http.StreamedResponse(
              Stream<List<int>>.fromIterable(pieces),
              200,
              headers: const <String, String>{
                'content-type': 'text/event-stream',
              },
            );
          }
          return _sseResponse(_textSse('frag-done'));
        },
      );
      final outcome = await session.send(
        readGitHub: true,
        messages: <ChatTurn>[const ChatTurn.user('读文件')],
      );
      expect(outcome.errors, isEmpty);
      expect(outcome.text, 'frag-done');
      expect(outcome.dones.single.finishReason, 'stop');
      expect(github.calls, hasLength(1));
      expect(github.calls.single['url'], 'octo/demo');
      expect(github.calls.single['path'], '文档/说明.md');
      expect(github.calls.single['lineCount'], 6);
      final second = session.requests[1];
      final assistant = _assistantToolMessagesOf(second).single;
      expect(assistant['content'], isNull);
      final call = (assistant['tool_calls'] as List).single as Map;
      expect(call['id'], 'call_frag');
      expect((call['function'] as Map)['name'], 'github_read');
      expect((call['function'] as Map)['arguments'], args);
      final toolMessage = _toolMessagesOf(second).single;
      expect(toolMessage['tool_call_id'], 'call_frag');
      expect(toolMessage['content'], jsonEncode(github.data));
    });

    test('同一响应多个工具调用：分片交错到达仍按 index 组装并排序，每个调用都执行并回填', () async {
      final github = _FakeGitHub();
      final search = _FakeSearch();
      const external = WebSearchConfig(
        mode: WebSearchMode.external,
        apiKey: 'search-key',
        count: 3,
      );
      late final _Session session;
      session = _Session(
        _kado(),
        webSearchService: search,
        githubService: github,
        handler: (_) {
          if (session.requests.length == 1) {
            return _sseResponse(
              _sseBody(<Map<String, Object?>>[
                _toolDeltaChunk(
                  index: 1,
                  id: 'call_search',
                  name: 'web_search',
                  arguments: '{"query":"第二',
                ),
                _toolDeltaChunk(
                  index: 0,
                  id: 'call_gh',
                  name: 'github_read',
                  arguments: '{"url":"octo/demo",',
                ),
                _toolDeltaChunk(index: 1, arguments: '个问题"}'),
                _toolDeltaChunk(index: 0, arguments: '"line_count":3}'),
                _finishChunk('tool_calls'),
              ]),
            );
          }
          return _sseResponse(_textSse('both-done'));
        },
      );
      final outcome = await session.send(
        search: true,
        webSearch: external,
        readGitHub: true,
      );
      expect(outcome.errors, isEmpty);
      expect(session.requests, hasLength(2));
      final first = session.requests[0];
      expect(_toolLabels(first), <String>[
        'fn:web_search',
        'fn:read_url',
        'fn:github_read',
      ]);
      expect(github.calls.single['lineCount'], 3);
      expect(search.queries, <String>['第二个问题']);
      expect(search.counts, <int>[3]);
      final second = session.requests[1];
      final assistant = _assistantToolMessagesOf(second).single;
      expect(assistant['content'], isNull);
      final calls = (assistant['tool_calls'] as List).cast<Map>();
      expect(calls.map((call) => call['id'].toString()).toList(), <String>[
        'call_gh',
        'call_search',
      ]);
      expect(
        calls
            .map((call) => ((call['function'] as Map)['name']).toString())
            .toList(),
        <String>['github_read', 'web_search'],
      );
      expect((calls[1]['function'] as Map)['arguments'], '{"query":"第二个问题"}');
      final toolMessages = _toolMessagesOf(second);
      expect(
        toolMessages.map((message) => message['tool_call_id']).toList(),
        <String>['call_gh', 'call_search'],
      );
      expect('${toolMessages[0]['content']}', jsonEncode(github.data));
      expect(
        '${toolMessages[1]['content']}',
        contains('https://example.com/a'),
      );
      expect('${toolMessages[1]['content']}', contains('结果 A'));

      final results = outcome.toolResults;
      expect(results, hasLength(2));
      expect(results.first.running, isTrue);
      expect(results.first.query, '第二个问题');
      expect(results.first.tool, kToolWebSearch);
      expect(results.last.running, isFalse);
      expect(results.last.sources.single.url, 'https://example.com/a');
      expect(outcome.text, 'both-done');
      expect(outcome.dones.single.finishReason, 'stop');
      // Injected services are owned by the caller.
      expect(search.disposeCount, 0);
      expect(github.disposeCount, 0);
    });

    test(
      '分片缺少 id：生成 call_1 / call_2，assistant.tool_calls 与 tool 消息的 id 一致',
      () async {
        final github = _FakeGitHub();
        late final _Session session;
        session = _Session(
          _kado(),
          githubService: github,
          handler: (_) {
            if (session.requests.length == 1) {
              return _sseResponse(
                _sseBody(<Map<String, Object?>>[
                  _toolDeltaChunk(
                    index: 0,
                    name: 'github_read',
                    arguments: '{"url":"octo/demo"}',
                  ),
                  _toolDeltaChunk(
                    index: 1,
                    name: 'github_read',
                    arguments: '{"url":"octo/demo","path":"b.md"}',
                  ),
                  _finishChunk('tool_calls'),
                ]),
              );
            }
            return _sseResponse(_textSse('ok'));
          },
        );
        final outcome = await session.send(readGitHub: true);
        expect(outcome.errors, isEmpty);
        expect(outcome.text, 'ok');
        expect(github.calls, hasLength(2));
        expect(github.calls[0]['path'], isNull);
        expect(github.calls[1]['path'], 'b.md');
        final second = session.requests[1];
        final assistant = _assistantToolMessagesOf(second).single;
        final calls = (assistant['tool_calls'] as List).cast<Map>();
        expect(calls.map((call) => call['id'].toString()).toList(), <String>[
          'call_1',
          'call_2',
        ]);
        expect(
          _toolMessagesOf(second)
              .map((message) => message['tool_call_id'])
              .toList(),
          <String>['call_1', 'call_2'],
        );
        expect(outcome.dones.single.finishReason, 'stop');
      },
    );

    test('[疑似 bug] 流式 function.name 被拆成多片时应拼接，而不是被最后一片覆盖', () async {
      final github = _FakeGitHub();
      late final _Session session;
      session = _Session(
        _kado(),
        githubService: github,
        handler: (_) {
          if (session.requests.length == 1) {
            return _sseResponse(
              _sseBody(<Map<String, Object?>>[
                _toolDeltaChunk(
                  index: 0,
                  id: 'call_name',
                  name: 'github_',
                  arguments: '',
                ),
                _toolDeltaChunk(index: 0, name: 'read'),
                _toolDeltaChunk(index: 0, arguments: '{"url":"octo/demo"}'),
                _finishChunk('tool_calls'),
              ]),
            );
          }
          return _sseResponse(_textSse('ok'));
        },
      );
      final outcome = await session.send(readGitHub: true);
      expect(outcome.errors, isEmpty);
      // 现状：name 被最后一片 "read" 覆盖 → 变成未知工具 "read"。
      // 期望：按 arguments 的方式累加 name 分片 → "github_read" 被执行。
      expect(
        github.calls,
        hasLength(1),
        reason:
            'name 分片被覆盖；第二轮的 tool 消息：'
            '${_toolMessagesOf(session.requests.last).single['content']}',
      );
      expect(outcome.text, 'ok');
    });

    test('平台忽略 stream:true（application/json，非流式回退）时客户端工具循环仍执行工具并继续', () async {
      final github = _FakeGitHub();
      late final _Session session;
      session = _Session(
        _kado(),
        githubService: github,
        handler: (_) {
          if (session.requests.length == 1) {
            return _jsonResponse(<String, Object?>{
              'choices': <Object?>[
                <String, Object?>{
                  'index': 0,
                  'message': <String, Object?>{
                    'role': 'assistant',
                    'content': null,
                    'tool_calls': <Object?>[
                      <String, Object?>{
                        'id': 'call_json',
                        'type': 'function',
                        'function': <String, Object?>{
                          'name': 'github_read',
                          'arguments': '{"url":"octo/demo","line_count":"9"}',
                        },
                      },
                    ],
                  },
                  'finish_reason': 'tool_calls',
                },
              ],
            });
          }
          return _jsonResponse(<String, Object?>{
            'choices': <Object?>[
              <String, Object?>{
                'index': 0,
                'message': <String, Object?>{
                  'role': 'assistant',
                  'content': 'json-done',
                },
                'finish_reason': 'stop',
              },
            ],
            'usage': <String, Object?>{
              'prompt_tokens': 5,
              'completion_tokens': 2,
            },
          });
        },
      );
      final outcome = await session.send(readGitHub: true);
      expect(outcome.errors, isEmpty);
      expect(github.calls.single['lineCount'], 9);
      expect(outcome.text, 'json-done');
      expect(outcome.dones.single.finishReason, 'stop');
      expect(session.requests, hasLength(2));
      final toolMessage = _toolMessagesOf(session.requests[1]).single;
      expect(toolMessage['tool_call_id'], 'call_json');
      expect(toolMessage['content'], jsonEncode(github.data));
    });
  });

  // -------------------------------------------------------------------------
  // 5. Search + GitHub interleaving
  // -------------------------------------------------------------------------

  group('多工具交错与回填', () {
    test('搜索 + 读链接 + GitHub 同轮交错，多轮后完整回填 reasoning_content / tool_calls / 工具结果，read_url 正文被截到 12000 字', () async {
      final github = _FakeGitHub();
      final search = _FakeSearch(pageContent: '长正文' * 4500);
      const external = WebSearchConfig(
        mode: WebSearchMode.external,
        apiKey: 'search-key',
        count: 3,
      );
      late final _Session session;
      session = _Session(
        _kado(),
        webSearchService: search,
        githubService: github,
        handler: (_) {
          final round = session.requests.length;
          if (round == 1) {
            return _sseResponse(
              _sseBody(<Map<String, Object?>>[
                _delta(<String, Object?>{'reasoning_content': '让我查一下'}),
                _delta(<String, Object?>{'content': '先查资料'}),
                _toolDeltaChunk(
                  index: 0,
                  id: 'call_s',
                  name: 'web_search',
                  arguments: '{"query":"flutter"}',
                ),
                _toolDeltaChunk(
                  index: 1,
                  id: 'call_u',
                  name: 'read_url',
                  arguments: '{"url":"https://example.com/page"}',
                ),
                _toolDeltaChunk(
                  index: 2,
                  id: 'call_g',
                  name: 'github_read',
                  arguments: '{"url":"octo/demo","path":"README.md"}',
                ),
                _finishChunk('tool_calls'),
              ]),
            );
          }
          if (round == 2) {
            return _sseResponse(
              _sseBody(<Map<String, Object?>>[
                _delta(<String, Object?>{'reasoning_content': '继续读'}),
                _toolDeltaChunk(
                  index: 0,
                  id: 'call_g2',
                  name: 'github_read',
                  arguments: '{"url":"octo/demo","path":"CHANGELOG.md","start_line":3}',
                ),
                _finishChunk('tool_calls'),
              ]),
            );
          }
          return _sseResponse(
            _sseBody(<Map<String, Object?>>[
              _delta(<String, Object?>{'reasoning_content': '整理'}),
              _delta(<String, Object?>{'content': '最终答案'}),
              _finishChunk('stop'),
              _usageChunk(),
            ]),
          );
        },
      );
      final outcome = await session.send(
        search: true,
        webSearch: external,
        readGitHub: true,
        thinking: true,
        thinkingLevel: '高',
        messages: <ChatTurn>[const ChatTurn.user('查 GitHub 文档')],
      );
      expect(outcome.errors, isEmpty);
      expect(session.requests, hasLength(3));
      for (final request in session.requests) {
        expect(request.headers['x-kado-web-search'], 'off');
        expect(request.headers['authorization'], 'Bearer kado_live_test_key');
        expect(request.body['stream'], isTrue);
        expect(request.body['stream_options'], <String, Object?>{
          'include_usage': true,
        });
        expect(request.body['reasoning_effort'], 'max');
        expect(request.body.containsKey('thinking'), isFalse);
        expect(request.body['safety_identifier'], 'keepsake_p-kado');
        expect(_toolLabels(request), <String>[
          'fn:web_search',
          'fn:read_url',
          'fn:github_read',
        ]);
      }

      // 第二轮请求：assistant(content + 3 tool_calls) + 三条 tool 消息。
      final round2 = _messagesOf(session.requests[1]);
      expect(round2.map((m) => m['role']).toList(), <String>[
        'user',
        'assistant',
        'tool',
        'tool',
        'tool',
      ]);
      final a1 = round2[1];
      expect(a1['content'], '先查资料');
      expect(a1['reasoning_content'], '让我查一下');
      final a1Calls = (a1['tool_calls'] as List).cast<Map>();
      expect(a1Calls.map((call) => call['id'].toString()).toList(), <String>[
        'call_s',
        'call_u',
        'call_g',
      ]);
      expect(
        a1Calls
            .map((call) => ((call['function'] as Map)['name']).toString())
            .toList(),
        <String>['web_search', 'read_url', 'github_read'],
      );
      expect(a1Calls[0]['type'], 'function');
      expect(
        (a1Calls[0]['function'] as Map)['arguments'],
        '{"query":"flutter"}',
      );
      expect(a1Calls.map((call) => call['type']).toSet(), <String>{'function'});
      final tools1 = round2.sublist(2);
      expect(tools1.map((m) => m['tool_call_id']).toList(), <String>[
        'call_s',
        'call_u',
        'call_g',
      ]);
      expect('${tools1[0]['content']}', contains('[1] 结果 A'));
      expect('${tools1[0]['content']}', contains('https://example.com/a'));
      const prefix = '页面标题\nhttps://example.com/page\n\n';
      final readContent = '${tools1[1]['content']}';
      expect(readContent, startsWith(prefix));
      final pageBody = readContent.substring(prefix.length);
      expect(pageBody.length, 12001);
      expect(pageBody.endsWith('…'), isTrue);
      expect(tools1[2]['content'], jsonEncode(github.data));

      // 第三轮请求：第二轮 assistant（无正文）+ tool 结果。
      final round3 = _messagesOf(session.requests[2]);
      expect(round3.map((m) => m['role']).toList(), <String>[
        'user',
        'assistant',
        'tool',
        'tool',
        'tool',
        'assistant',
        'tool',
      ]);
      final a2 = round3[5];
      expect(a2['content'], isNull);
      expect(a2['reasoning_content'], '继续读');
      expect(round3[6]['tool_call_id'], 'call_g2');
      expect(github.calls, hasLength(2));
      expect(github.calls[0]['path'], 'README.md');
      expect(github.calls[1]['path'], 'CHANGELOG.md');
      expect(github.calls[1]['startLine'], 3);
      expect(search.queries, <String>['flutter']);
      expect(search.counts, <int>[3]);
      expect(search.fetchedUrls, <String>['https://example.com/page']);

      // UI 事件：两段正文、三段思考、搜索/读链接各 running → done。
      expect(outcome.text, '先查资料最终答案');
      expect(outcome.thinking, '让我查一下继续读整理');
      final results = outcome.toolResults;
      expect(results.map((r) => '${r.tool}:${r.running}').toList(), <String>[
        'deepseek_web_search:true',
        'deepseek_web_search:false',
        'deepseek_read_url:true',
        'deepseek_read_url:false',
      ]);
      expect(results[1].sources.single.url, 'https://example.com/a');
      expect(results[3].sources.single.url, 'https://example.com/page');
      expect(outcome.dones.single.finishReason, 'stop');
      expect(outcome.failures, isEmpty);
      expect(search.disposeCount, 0);
      expect(github.disposeCount, 0);
    });

    test(
      'search=false 但注入搜索服务 + 外部配置：不声明/不调用搜索工具；模型硬调 web_search 只回填「未启用」提示',
      () async {
        final search = _FakeSearch();
        final github = _FakeGitHub();
        late final _Session session;
        session = _Session(
          _kado(),
          webSearchService: search,
          githubService: github,
          handler: (_) {
            if (session.requests.length == 1) {
              return _sseResponse(
                _toolSse(<_Spec>[
                  _Spec('web_search', <String, Object?>{
                    'query': '偷偷搜',
                  }, id: 'call_w'),
                  _Spec('github_read', <String, Object?>{
                    'url': 'octo/demo',
                  }, id: 'call_g'),
                ]),
              );
            }
            return _sseResponse(_textSse('done'));
          },
        );
        final outcome = await session.send(
          search: false,
          readGitHub: true,
          webSearch: _externalSearch,
        );
        expect(outcome.errors, isEmpty);
        expect(session.requests, hasLength(2));
        expect(_toolLabels(session.requests[0]), <String>['fn:github_read']);
        expect(session.requests[0].headers['x-kado-web-search'], 'off');
        expect(search.queries, isEmpty);
        expect(search.fetchedUrls, isEmpty);
        expect(github.calls, hasLength(1));
        final toolMessages = _toolMessagesOf(session.requests[1]);
        expect(toolMessages, hasLength(2));
        expect(toolMessages[0]['tool_call_id'], 'call_w');
        expect(toolMessages[0]['content'], '当前请求没有启用外部联网搜索工具。');
        expect(toolMessages[1]['tool_call_id'], 'call_g');
        expect(toolMessages[1]['content'], jsonEncode(github.data));
        expect(outcome.text, 'done');
        expect(outcome.toolResults, isEmpty);
        expect(search.disposeCount, 0);
        expect(github.disposeCount, 0);
      },
    );

    test('外部搜索不支持抓取（supportsFetch=false）：不声明 read_url，只声明 web_search + github_read', () async {
      final search = _FakeSearch(fetchSupported: false);
      final github = _FakeGitHub();
      final session = _Session(
        _kado(),
        webSearchService: search,
        githubService: github,
        handler: (_) => _sseResponse(_textSse('ok')),
      );
      final outcome = await session.send(
        search: true,
        webSearch: _externalSearch,
        readGitHub: true,
      );
      expect(outcome.errors, isEmpty);
      expect(outcome.text, 'ok');
      expect(_toolLabels(session.requests.single), <String>[
        'fn:web_search',
        'fn:github_read',
      ]);
      expect(session.requests.single.headers['x-kado-web-search'], 'off');
      expect(github.calls, isEmpty);
    });

    test('外部搜索抛错：回填「联网搜索失败」工具文本并继续，GitHub 结果仍回填', () async {
      final search = _FakeSearch(
        error: const ApiError('搜索额度用尽', kind: ApiErrorKind.http),
      );
      final github = _FakeGitHub();
      late final _Session session;
      session = _Session(
        _kado(),
        webSearchService: search,
        githubService: github,
        handler: (_) {
          if (session.requests.length == 1) {
            return _sseResponse(
              _toolSse(<_Spec>[
                _Spec('web_search', <String, Object?>{
                  'query': 'q',
                }, id: 'call_w'),
                _Spec('github_read', <String, Object?>{
                  'url': 'octo/demo',
                }, id: 'call_g'),
              ]),
            );
          }
          return _sseResponse(_textSse('fallback-answer'));
        },
      );
      final outcome = await session.send(
        search: true,
        webSearch: _externalSearch,
        readGitHub: true,
      );
      expect(outcome.errors, isEmpty);
      expect(outcome.text, 'fallback-answer');
      expect(outcome.dones.single.finishReason, 'stop');
      final toolMessages = _toolMessagesOf(session.requests[1]);
      expect(toolMessages[0]['content'], '联网搜索失败：搜索额度用尽');
      expect(toolMessages[1]['content'], jsonEncode(github.data));
      expect(
        outcome.toolResults
            .map((r) => '${r.running}:${r.sources.length}')
            .toList(),
        <String>['true:0', 'false:0'],
      );
      expect(search.queries, <String>['q']);
      expect(github.calls, hasLength(1));
    });
  });

  // -------------------------------------------------------------------------
  // 6. Search fallbacks + max rounds / last round
  // -------------------------------------------------------------------------

  group('外部搜索回退、轮数上限与最后一轮', () {
    test('Kado 外部搜索配置缺 Key：不算已配置，退回内置搜索旧路径（不声明 tools、不发关闭头）', () async {
      const broken = WebSearchConfig(mode: WebSearchMode.external);
      final search = _FakeSearch();
      final github = _FakeGitHub();
      final session = _Session(
        _kado(),
        webSearchService: search,
        githubService: github,
        handler: (_) => _sseResponse(_textSse('built-in')),
      );
      final outcome = await session.send(search: true, webSearch: broken);
      expect(outcome.errors, isEmpty);
      expect(outcome.text, 'built-in');
      expect(session.requests, hasLength(1));
      final request = session.requests.single;
      expect(request.body.containsKey('tools'), isFalse);
      expect(request.headers.containsKey('x-kado-web-search'), isFalse);
      expect(request.raw, isNot(contains('"web_search"')));
      expect(search.queries, isEmpty);
    });

    test('Kado 外部搜索配置缺 Key + readGitHub=true：只声明 github_read，内置搜索仍开启（无 x-kado-web-search 头）', () async {
      const broken = WebSearchConfig(mode: WebSearchMode.external);
      final search = _FakeSearch();
      final github = _FakeGitHub();
      final session = _Session(
        _kado(),
        webSearchService: search,
        githubService: github,
        handler: (_) => _sseResponse(_textSse('ok')),
      );
      final outcome = await session.send(
        search: true,
        readGitHub: true,
        webSearch: broken,
      );
      expect(outcome.errors, isEmpty);
      expect(_toolLabels(session.requests.single), <String>['fn:github_read']);
      expect(
        session.requests.single.headers.containsKey('x-kado-web-search'),
        isFalse,
      );
      expect(github.calls, isEmpty);
    });

    test('DeepSeek 外部搜索配置缺 Key 但缺省复用平台 Key → 视为已配置，走客户端搜索工具并调用注入服务', () async {
      const fallback = WebSearchConfig(mode: WebSearchMode.external);
      final search = _FakeSearch();
      late final _Session session;
      session = _Session(
        _deepSeek(),
        webSearchService: search,
        handler: (_) {
          if (session.requests.length == 1) {
            return _sseResponse(
              _toolSse(<_Spec>[
                _Spec('web_search', <String, Object?>{
                  'query': 'flutter',
                }, id: 'call_1'),
              ]),
            );
          }
          return _sseResponse(_textSse('ds-search'));
        },
      );
      final outcome = await session.send(search: true, webSearch: fallback);
      expect(outcome.errors, isEmpty);
      expect(session.requests, hasLength(2));
      for (final request in session.requests) {
        expect(_toolLabels(request), <String>['fn:web_search', 'fn:read_url']);
        expect(request.raw, isNot(contains('deepseek_web_search')));
        expect(request.raw, isNot(contains('deepseek_read_url')));
        expect(request.headers.containsKey('x-kado-web-search'), isFalse);
        expect(request.headers['authorization'], 'Bearer sk-test');
        expect(request.body['thinking'], <String, Object?>{'type': 'disabled'});
      }
      expect(search.queries, <String>['flutter']);
      expect(outcome.text, 'ds-search');
      expect(outcome.dones.single.finishReason, 'stop');
    });

    test('外部搜索配置缺地址（自定义服务无默认基址）：即使有 Key 也不算已配置，DeepSeek 退回服务端工具', () async {
      const broken = WebSearchConfig(
        mode: WebSearchMode.external,
        serviceId: kSearchServiceCustom,
        apiKey: 'explicit-key',
      );
      final search = _FakeSearch();
      final session = _Session(
        _deepSeek(),
        webSearchService: search,
        handler: (_) => _sseResponse(_textSse('server')),
      );
      final outcome = await session.send(search: true, webSearch: broken);
      expect(outcome.errors, isEmpty);
      expect(_toolLabels(session.requests.single), <String>[
        'type:deepseek_web_search',
        'type:deepseek_read_url',
      ]);
      expect(search.queries, isEmpty);
      expect(outcome.text, 'server');
    });

    test('外部搜索-only：上限 4 轮；前 3 轮声明工具，第 4 轮不带 tools 并以正文收尾', () async {
      final search = _FakeSearch();
      late final _Session session;
      session = _Session(
        _deepSeek(),
        webSearchService: search,
        handler: (_) {
          final n = session.requests.length;
          if (n <= 3) {
            return _sseResponse(
              _toolSse(<_Spec>[
                _Spec('web_search', <String, Object?>{
                  'query': 'q$n',
                }, id: 'call_$n'),
              ]),
            );
          }
          return _sseResponse(_textSse('after-search'));
        },
      );
      final outcome = await session.send(
        search: true,
        webSearch: _externalSearch,
      );
      expect(outcome.errors, isEmpty);
      expect(session.requests, hasLength(4));
      for (var i = 0; i < 3; i++) {
        expect(_toolLabels(session.requests[i]), <String>[
          'fn:web_search',
          'fn:read_url',
        ], reason: 'round ${i + 1}');
      }
      expect(session.requests[3].body.containsKey('tools'), isFalse);
      expect(search.queries, <String>['q1', 'q2', 'q3']);
      expect(outcome.text, 'after-search');
      expect(outcome.dones.single.finishReason, 'stop');
      expect(
        _messagesOf(session.requests[3]).map((m) => m['role']).toList(),
        <String>[
          'user',
          'assistant',
          'tool',
          'assistant',
          'tool',
          'assistant',
          'tool',
        ],
      );
      expect(outcome.toolResults.where((r) => !r.running), hasLength(3));
    });

    test('GitHub-only：上限 10 轮；第 10 轮请求不带 tools，仍返回 tool_calls 时以 max_tool_rounds 收尾且不再请求', () async {
      final github = _FakeGitHub();
      late final _Session session;
      session = _Session(
        _kado(),
        githubService: github,
        handler: (_) {
          final n = session.requests.length;
          return _sseResponse(
            _toolSse(<_Spec>[
              _Spec('github_read', <String, Object?>{
                'url': 'octo/demo',
                'start_line': n,
              }, id: 'call_$n'),
            ]),
          );
        },
      );
      final outcome = await session.send(
        readGitHub: true,
        messages: <ChatTurn>[const ChatTurn.user('一直读')],
      );
      expect(outcome.errors, isEmpty);
      expect(session.requests, hasLength(10));
      for (var i = 0; i < 9; i++) {
        expect(_toolLabels(session.requests[i]), <String>[
          'fn:github_read',
        ], reason: 'round ${i + 1}');
      }
      expect(session.requests.last.body.containsKey('tools'), isFalse);
      expect(outcome.dones.single.finishReason, 'max_tool_rounds');
      expect(outcome.text, isEmpty);
      expect(
        _messagesOf(session.requests.last),
        hasLength(1 + 9 * 2),
        reason: '第 10 轮请求仍带前 9 轮的 assistant/tool 历史',
      );
      expect(session.model.clients.single.closed, isTrue);
      expect(session.model.clients.single.closeCount, 1);
    });

    test('[疑似 bug] 最后一轮未声明任何工具但模型仍返回 tool_calls 时，不应再执行该轮的外部工具', () async {
      final search = _FakeSearch();
      late final _Session session;
      session = _Session(
        _deepSeek(),
        webSearchService: search,
        handler: (_) {
          final n = session.requests.length;
          return _sseResponse(
            _toolSse(<_Spec>[
              _Spec('web_search', <String, Object?>{
                'query': 'q$n',
              }, id: 'call_$n'),
            ]),
          );
        },
      );
      final outcome = await session.send(
        search: true,
        webSearch: _externalSearch,
      );
      expect(outcome.errors, isEmpty);
      expect(session.requests, hasLength(4));
      expect(session.requests.last.body.containsKey('tools'), isFalse);
      expect(outcome.dones.single.finishReason, 'max_tool_rounds');
      // 第 4 轮（最后一轮）没有声明任何工具；当前实现仍执行了它返回的 web_search。
      expect(
        search.queries,
        hasLength(3),
        reason: '最后一轮未声明工具却仍执行了外部调用；实际 queries=${search.queries}',
      );
    });

    test('[疑似 bug] DeepSeek 服务端联网 + GitHub：请求仍应声明 deepseek_web_search / deepseek_read_url，而不是只剩 github_read', () async {
      final github = _FakeGitHub();
      final session = _Session(
        _deepSeek(),
        githubService: github,
        handler: (_) => _sseResponse(_textSse('ok')),
      );
      final outcome = await session.send(search: true, readGitHub: true);
      expect(outcome.errors, isEmpty);
      final labels = _toolLabels(session.requests.single);
      // 同样 search=true 但 readGitHub=false 时声明了 DeepSeek 服务端工具（见上方矩阵）；
      // 加上 GitHub 后走客户端工具路径，服务端联网工具被整体丢掉。
      expect(labels, contains('fn:github_read'));
      expect(
        labels,
        contains('type:deepseek_web_search'),
        reason: 'search=true（服务端联网）在 GitHub 轮里被吞掉：实际工具=$labels',
      );
      expect(
        labels,
        contains('type:deepseek_read_url'),
        reason: 'search=true（服务端联网）在 GitHub 轮里被吞掉：实际工具=$labels',
      );
    });
  });

  // -------------------------------------------------------------------------
  // 7. Errors, cancellation, dispose
  // -------------------------------------------------------------------------

  group('错误、取消与释放', () {
    test(
      'GitHub 服务抛错（GitHubReadException / 任意异常）：都回填「GitHub 读取失败：…」并继续',
      () async {
        final cases = <Object>[
          const GitHubReadException(
            'GitHub 返回 404：私有仓库，请到设置填写 Token。',
            statusCode: 404,
          ),
          StateError('boom-in-reader'),
        ];
        final messages = <String>[
          'GitHub 读取失败：GitHub 返回 404：私有仓库，请到设置填写 Token。',
          'GitHub 读取失败：Bad state: boom-in-reader',
        ];
        for (var i = 0; i < cases.length; i++) {
          final github = _FakeGitHub(error: cases[i]);
          final h = _githubToolSession(
            '{"url":"octo/private"}',
            github: github,
            id: 'call_e',
          );
          final outcome = await h.session.send(readGitHub: true);
          expect(outcome.errors, isEmpty, reason: messages[i]);
          expect(outcome.text, 'after-tool', reason: messages[i]);
          expect(
            outcome.dones.single.finishReason,
            'stop',
            reason: messages[i],
          );
          expect(h.session.requests, hasLength(2), reason: messages[i]);
          final toolMessage = _toolMessagesOf(h.session.requests[1]).single;
          expect(toolMessage['tool_call_id'], 'call_e');
          expect(toolMessage['content'], messages[i]);
          expect(jsonEncode(toolMessage), isNot(contains('ghp_')));
        }
      },
    );

    test('工具回合之后下一轮 HTTP 错误：以流错误 ApiError 结束（状态码/类型映射正确），不产生 Done', () async {
      final cases = <(int, ApiErrorKind, String)>[
        (401, ApiErrorKind.auth, kInvalidApiKeyMessage),
        (429, ApiErrorKind.rateLimit, kRateLimitErrorMessage),
        (500, ApiErrorKind.network, kNetworkErrorMessage),
        (
          400,
          ApiErrorKind.http,
          'Unrecognized request argument supplied: tools',
        ),
      ];
      for (final entry in cases) {
        final github = _FakeGitHub();
        late final _Session session;
        session = _Session(
          _kado(),
          githubService: github,
          handler: (_) {
            if (session.requests.length == 1) {
              return _sseResponse(
                _toolSse(<_Spec>[
                  _Spec('github_read', <String, Object?>{
                    'url': 'octo/demo',
                  }, id: 'call_1'),
                ]),
              );
            }
            return _jsonResponse(<String, Object?>{
              'error': <String, Object?>{
                'message': 'Unrecognized request argument supplied: tools',
                'type': 'invalid_request_error',
              },
            }, status: entry.$1);
          },
        );
        final outcome = await session.send(readGitHub: true);
        expect(outcome.dones, isEmpty, reason: 'HTTP ${entry.$1}');
        expect(outcome.text, isEmpty, reason: 'HTTP ${entry.$1}');
        expect(outcome.errors, hasLength(1), reason: 'HTTP ${entry.$1}');
        final error = outcome.errors.single;
        expect(error, isA<ApiError>(), reason: 'HTTP ${entry.$1}');
        final apiError = error as ApiError;
        expect(apiError.statusCode, entry.$1);
        expect(apiError.kind, entry.$2);
        expect(apiError.message, entry.$3);
        expect(github.calls, hasLength(1), reason: 'HTTP ${entry.$1}');
        expect(session.requests, hasLength(2), reason: 'HTTP ${entry.$1}');
        expect(
          session.model.clients.single.closed,
          isTrue,
          reason: 'HTTP ${entry.$1}',
        );
      }
    });

    test('SSE 中途出现 error 载荷：转成 ApiError 流错误，不执行已流出的工具调用、不产生 Done', () async {
      final github = _FakeGitHub();
      final session = _Session(
        _kado(),
        githubService: github,
        handler: (_) => _sseResponse(
          _sseBody(<Map<String, Object?>>[
            _toolDeltaChunk(
              index: 0,
              id: 'call_1',
              name: 'github_read',
              arguments: '{"url":"octo/demo"}',
            ),
            <String, Object?>{
              'error': <String, Object?>{
                'message': '上下文超出模型窗口',
                'type': 'invalid_request_error',
              },
            },
          ]),
        ),
      );
      final outcome = await session.send(readGitHub: true);
      expect(github.calls, isEmpty);
      expect(outcome.dones, isEmpty);
      expect(outcome.errors, hasLength(1));
      final error = outcome.errors.single;
      expect(error, isA<ApiError>());
      expect((error as ApiError).message, contains('上下文超出模型窗口'));
      expect(error.kind, ApiErrorKind.http);
      expect(session.model.clients.single.closed, isTrue);
    });

    test('旧路径（readGitHub=false）SSE 断流：ApiError 文案为「连接中断，没有收到结束标记」', () async {
      final session = _Session(
        _kado(),
        handler: (_) => _sseResponse(
          'data: ${jsonEncode(_delta(<String, Object?>{'content': 'partial'}))}\n\n',
        ),
      );
      final outcome = await session.send();
      expect(outcome.text, 'partial');
      expect(outcome.dones, isEmpty);
      expect(outcome.errors, hasLength(1));
      final error = outcome.errors.single;
      expect(error, isA<ApiError>());
      expect((error as ApiError).message, sseInterruptedMessage);
      expect(error.kind, ApiErrorKind.network);
    });

    test('[疑似 bug] 客户端工具路径 SSE 断流：应映射为「连接中断，没有收到结束标记」，实际变成通用网络错误文案', () async {
      final session = _Session(
        _kado(),
        githubService: _FakeGitHub(),
        handler: (_) => _sseResponse(
          'data: ${jsonEncode(_delta(<String, Object?>{'content': 'partial'}))}\n\n',
        ),
      );
      final outcome = await session.send(readGitHub: true);
      expect(outcome.text, 'partial');
      expect(outcome.dones, isEmpty);
      expect(outcome.errors, hasLength(1));
      final error = outcome.errors.single;
      expect(error, isA<ApiError>());
      // 现状：_pumpClientTools 没有 `on SseInterruptedException`，
      // 被通用 catch 转成 ApiError.network，丢失固定断流文案。
      expect((error as ApiError).message, sseInterruptedMessage);
    });

    test('取消订阅（停止按钮路径）：关闭 HTTP client、不执行迟到的工具调用、不抛错；之后新请求恢复可用', () async {
      final github = _FakeGitHub();
      final body = StreamController<List<int>>();
      var requestCount = 0;
      late final _Session session;
      session = _Session(
        _kado(),
        githubService: github,
        handler: (_) {
          requestCount++;
          if (requestCount == 1) {
            return http.StreamedResponse(
              body.stream,
              200,
              headers: const <String, String>{
                'content-type': 'text/event-stream',
              },
            );
          }
          return _sseResponse(_textSse('recovered'));
        },
      );
      final events = <ChatEvent>[];
      final errors = <Object>[];
      final firstDelta = Completer<void>();
      final subscription = session.backend
          .streamChat(
            ChatRequest(
              provider: session.provider,
              messages: <ChatTurn>[const ChatTurn.user('读 github')],
              readGitHub: true,
            ),
          )
          .listen(
            (event) {
              events.add(event);
              if (event is TextDelta && !firstDelta.isCompleted) {
                firstDelta.complete();
              }
            },
            onError: (Object error, StackTrace stackTrace) => errors.add(error),
          );
      await pumpEventQueue();
      expect(session.requests, hasLength(1));
      // 不在这里发 [DONE]：让 SSE 保持打开，模拟仍在生成的响应。
      body.add(
        utf8.encode(
          'data: ${jsonEncode(_delta(<String, Object?>{'content': 'hello'}))}\n\n',
        ),
      );
      await firstDelta.future.timeout(const Duration(seconds: 5));
      await subscription.cancel();
      expect(session.backend.isCancelled, isTrue);
      // 迟到分片：携带工具调用，但订阅已取消，不能被执行。
      body.add(
        utf8.encode(
          'data: ${jsonEncode(_toolDeltaChunk(index: 0, id: 'call_late', name: 'github_read', arguments: '{"url":"octo/demo"}'))}\n\n',
        ),
      );
      body.add(
        utf8.encode('data: ${jsonEncode(_finishChunk('tool_calls'))}\n\n'),
      );
      body.add(utf8.encode('data: [DONE]\n\n'));
      await body.close();
      await pumpEventQueue();
      expect(errors, isEmpty);
      expect(github.calls, isEmpty);
      expect(session.requests, hasLength(1));
      expect(
        events.whereType<TextDelta>().map((event) => event.text).join(),
        'hello',
      );
      expect(events.whereType<Done>(), isEmpty);
      expect(session.model.clients.first.closed, isTrue);

      // openClient() 会重置 _cancelled：取消后同一个后端应可再次使用。
      final again = await session.send(readGitHub: true);
      expect(again.errors, isEmpty);
      expect(again.text, 'recovered');
      expect(again.dones.single.finishReason, 'stop');
      expect(session.requests, hasLength(2));
    });

    test(
      'GitHub 读取进行中调用 backend.cancel()：读取完成后静默收尾、不发下一轮请求、不产生事件/错误',
      () async {
        final gate = Completer<void>();
        final github = _FakeGitHub(gate: gate);
        late final _Session session;
        session = _Session(
          _kado(),
          githubService: github,
          handler: (_) {
            if (session.requests.length == 1) {
              return _sseResponse(
                _toolSse(<_Spec>[
                  _Spec('github_read', <String, Object?>{
                    'url': 'octo/demo',
                  }, id: 'call_1'),
                ]),
              );
            }
            return _sseResponse(_textSse('should-not-happen'));
          },
        );
        final events = <ChatEvent>[];
        final errors = <Object>[];
        final finished = Completer<void>();
        session.backend
            .streamChat(
              ChatRequest(
                provider: session.provider,
                messages: <ChatTurn>[const ChatTurn.user('读')],
                readGitHub: true,
              ),
            )
            .listen(
              events.add,
              onError: (Object error, StackTrace stackTrace) =>
                  errors.add(error),
              onDone: () {
                if (!finished.isCompleted) finished.complete();
              },
            );
        for (var i = 0; i < 400 && github.readStarted == 0; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(github.readStarted, 1);
        expect(session.requests, hasLength(1));
        await session.backend.cancel();
        gate.complete();
        await finished.future.timeout(const Duration(seconds: 5));
        await pumpEventQueue();
        expect(errors, isEmpty);
        expect(github.calls, hasLength(1));
        expect(session.requests, hasLength(1));
        expect(events.whereType<Done>(), isEmpty);
        expect(events.whereType<TextDelta>(), isEmpty);
        expect(session.model.clients.single.closed, isTrue);
      },
    );

    test('dispose() 中断在飞流并永久关闭后端；之后再 streamChat 同步抛 ApiError(cancelled)', () async {
      final github = _FakeGitHub();
      final body = StreamController<List<int>>();
      final session = _Session(
        _kado(),
        githubService: github,
        handler: (_) => http.StreamedResponse(
          body.stream,
          200,
          headers: const <String, String>{'content-type': 'text/event-stream'},
        ),
      );
      final events = <ChatEvent>[];
      final errors = <Object>[];
      final finished = Completer<void>();
      session.backend
          .streamChat(
            ChatRequest(
              provider: session.provider,
              messages: <ChatTurn>[const ChatTurn.user('hi')],
              readGitHub: true,
            ),
          )
          .listen(
            events.add,
            onError: (Object error, StackTrace stackTrace) => errors.add(error),
            onDone: () {
              if (!finished.isCompleted) finished.complete();
            },
          );
      await pumpEventQueue();
      expect(session.requests, hasLength(1));
      // 只发正文分片、不发 [DONE]，让流停在“仍在生成”的状态再 dispose。
      body.add(
        utf8.encode(
          'data: ${jsonEncode(_delta(<String, Object?>{'content': 'before-dispose'}))}\n\n',
        ),
      );
      await pumpEventQueue();
      expect(
        events.whereType<TextDelta>().map((event) => event.text).join(),
        'before-dispose',
      );
      session.backend.dispose();
      expect(session.backend.isDisposed, isTrue);
      expect(session.model.clients.single.closed, isTrue);
      // 迟到分片不能再触发工具调用或 Done。
      body.add(
        utf8.encode(
          'data: ${jsonEncode(_toolDeltaChunk(index: 0, id: 'call_x', name: 'github_read', arguments: '{"url":"octo/demo"}'))}\n\n',
        ),
      );
      body.add(utf8.encode('data: [DONE]\n\n'));
      await body.close();
      await finished.future.timeout(const Duration(seconds: 5));
      await pumpEventQueue();
      expect(errors, isEmpty);
      expect(github.calls, isEmpty);
      expect(events.whereType<Done>(), isEmpty);
      expect(session.requests, hasLength(1));
      // 已销毁的后端不可复用。
      expect(
        () => session.backend.streamChat(
          ChatRequest(
            provider: session.provider,
            messages: <ChatTurn>[const ChatTurn.user('again')],
            readGitHub: true,
          ),
        ),
        throwsA(
          isA<ApiError>().having(
            (error) => error.kind,
            'kind',
            ApiErrorKind.cancelled,
          ),
        ),
      );
    });
  });

  // -------------------------------------------------------------------------
  // 8. Token hygiene
  // -------------------------------------------------------------------------

  group('Token 不外泄', () {
    test('GitHub Token 只交给 GitHub 服务：Kado / DeepSeek 多轮（搜索 + GitHub + 思考）请求体、请求头、事件里都不出现', () async {
      const token = 'github_pat_11SECRETTOKEN_secret_value_0123456789';
      for (final provider in <AiProvider>[_kado(), _deepSeek()]) {
        final github = _FakeGitHub(
          data: <String, Object?>{
            'ok': true,
            'kind': 'file',
            'content': '   1| secret-free body',
          },
        );
        final search = _FakeSearch();
        late final _Session session;
        session = _Session(
          provider,
          webSearchService: search,
          githubService: github,
          handler: (_) {
            final n = session.requests.length;
            if (n == 1) {
              return _sseResponse(
                _toolSse(<_Spec>[
                  _Spec('web_search', <String, Object?>{
                    'query': 'flutter',
                  }, id: 'call_s'),
                  _Spec('github_read', <String, Object?>{
                    'url': 'octo/private-repo',
                    'ref': 'main',
                  }, id: 'call_g'),
                ]),
              );
            }
            return _sseResponse(_textSse('final-${provider.id}'));
          },
        );
        final outcome = await session.send(
          search: true,
          webSearch: const WebSearchConfig(
            mode: WebSearchMode.external,
            apiKey: 'search-explicit-key',
          ),
          readGitHub: true,
          thinking: true,
          thinkingLevel: '中',
          githubToken: '  $token  ',
          maxTokens: 512,
          stop: const <String>['<END>'],
          metadata: const <String, Object?>{'request': 'github-test'},
          systemPrompt: 'system prompt',
        );
        final reason = provider.id;
        expect(outcome.errors, isEmpty, reason: reason);
        expect(session.requests, hasLength(2), reason: reason);
        expect(github.calls, hasLength(1), reason: reason);
        expect(github.calls.single['url'], 'octo/private-repo', reason: reason);
        for (final request in session.requests) {
          expect(request.raw, isNot(contains(token)), reason: '$reason body');
          expect(request.raw, isNot(contains('githubToken')), reason: reason);
          expect(request.raw, isNot(contains('github_token')), reason: reason);
          expect(request.raw, isNot(contains('SECRETTOKEN')), reason: reason);
          for (final header in request.headers.entries) {
            expect(
              header.value,
              isNot(contains(token)),
              reason: '$reason header ${header.key}',
            );
            expect(
              header.key.toLowerCase(),
              isNot(contains('github')),
              reason: '$reason unexpected header ${header.key}',
            );
          }
          expect(
            request.headers['authorization'],
            'Bearer ${provider.apiKey}',
            reason: reason,
          );
          // Recursively collect every string key/value in the JSON body.
          final strings = <String>[];
          void collect(Object? node) {
            if (node is String) strings.add(node);
            if (node is List) {
              for (final item in node) {
                collect(item);
              }
            }
            if (node is Map) {
              for (final entry in node.entries) {
                strings.add(entry.key.toString());
                collect(entry.value);
              }
            }
          }

          collect(request.body);
          expect(
            strings.where((value) => value.contains(token)),
            isEmpty,
            reason: reason,
          );
        }
        final first = session.requests[0];
        expect(_messagesOf(first).first['role'], 'system');
        expect(first.body['max_tokens'], 512);
        expect(first.body['stop'], <String>['<END>']);
        expect(first.body['metadata'], <String, Object?>{
          'request': 'github-test',
        });
        expect(_messagesOf(first).first['content'], 'system prompt');
        final second = session.requests[1];
        expect(_toolMessagesOf(second), hasLength(2));
        expect(outcome.text, 'final-${provider.id}');
        expect(outcome.dones.single.finishReason, 'stop');
        // Events must not carry the token either.
        for (final event in outcome.events) {
          expect(event.toString(), isNot(contains(token)));
        }
        expect(
          outcome.toolResults.any(
            (result) =>
                result.sources.any((source) => source.url.contains(token)),
          ),
          isFalse,
        );
      }
    });
  });
}

class _MatrixCase {
  const _MatrixCase(
    this.name,
    this.provider, {
    required this.search,
    required this.readGitHub,
    required this.tools,
    this.external = false,
    this.kadoSearchHeader,
  });

  final String name;
  final AiProvider provider;
  final bool search;
  final bool readGitHub;
  final bool external;
  final List<String> tools;

  /// Expected `x-kado-web-search` value, or null when the header must be absent.
  final String? kadoSearchHeader;
}
