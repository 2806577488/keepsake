import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:keepsake/core/api/chat_backend.dart';
import 'package:keepsake/core/api/openai_client.dart';
import 'package:keepsake/core/api/provider_models.dart';
import 'package:keepsake/core/github/github_reader.dart';
import 'package:keepsake/core/search/web_search.dart';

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

String _sse(List<Map<String, Object?>> chunks) =>
    '${chunks.map((chunk) => 'data: ${jsonEncode(chunk)}\n\n').join()}'
    'data: [DONE]\n\n';

String _toolSse(Map<String, Map<String, Object?>> calls) {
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
  var index = 0;
  for (final entry in calls.entries) {
    chunks.add(<String, Object?>{
      'choices': <Object?>[
        <String, Object?>{
          'index': 0,
          'delta': <String, Object?>{
            'tool_calls': <Object?>[
              <String, Object?>{
                'index': index,
                'id': 'call_$index',
                'type': 'function',
                'function': <String, Object?>{
                  'name': entry.key,
                  'arguments': jsonEncode(entry.value),
                },
              },
            ],
          },
          'finish_reason': null,
        },
      ],
    });
    index++;
  }
  chunks.add(<String, Object?>{
    'choices': <Object?>[
      <String, Object?>{
        'index': 0,
        'delta': <String, Object?>{},
        'finish_reason': 'tool_calls',
      },
    ],
  });
  chunks.add(<String, Object?>{
    'choices': <Object?>[],
    'usage': <String, Object?>{'prompt_tokens': 100, 'completion_tokens': 5},
  });
  return _sse(chunks);
}

String _textSse(String text) => _sse(<Map<String, Object?>>[
  <String, Object?>{
    'choices': <Object?>[
      <String, Object?>{
        'index': 0,
        'delta': <String, Object?>{'role': 'assistant', 'content': text},
        'finish_reason': null,
      },
    ],
  },
  <String, Object?>{
    'choices': <Object?>[
      <String, Object?>{
        'index': 0,
        'delta': <String, Object?>{},
        'finish_reason': 'stop',
      },
    ],
  },
  <String, Object?>{
    'choices': <Object?>[],
    'usage': <String, Object?>{'prompt_tokens': 120, 'completion_tokens': 8},
  },
]);

http.StreamedResponse _stream(String body) => http.StreamedResponse(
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

class _FakeGitHub implements GitHubFileService {
  _FakeGitHub({this.error});

  final GitHubReadException? error;
  final List<Map<String, Object?>> calls = <Map<String, Object?>>[];
  bool disposed = false;

  @override
  Future<GitHubReadResult> read({
    required String url,
    String? path,
    String? ref,
    int startLine = 1,
    int startColumn = 1,
    int lineCount = kGitHubToolDefaultLines,
  }) async {
    calls.add(<String, Object?>{
      'url': url,
      'path': path,
      'ref': ref,
      'startLine': startLine,
      'startColumn': startColumn,
      'lineCount': lineCount,
    });
    if (error != null) throw error!;
    return GitHubReadResult(<String, Object?>{
      'ok': true,
      'kind': 'file',
      'repository': 'octo/demo',
      'ref': 'main',
      'path': 'README.md',
      'total_lines': 120,
      'has_more': false,
      'content': '   1| hello from github',
    });
  }

  @override
  void dispose() {
    disposed = true;
  }
}

class _FakeSearch implements WebSearchService {
  bool disposed = false;
  final List<String> queries = <String>[];

  @override
  bool get isConfigured => true;

  @override
  bool get supportsFetch => true;

  @override
  Future<List<WebSearchItem>> search(String query, {int count = 8}) async {
    queries.add(query);
    return const <WebSearchItem>[
      WebSearchItem(
        url: 'https://example.com/a',
        title: '结果 A',
        snippet: '搜索摘要',
        summary: '搜索内容',
      ),
    ];
  }

  @override
  Future<WebFetchPage> fetchPage(String url) async =>
      WebFetchPage(url: url, title: '页面', content: '正文');

  @override
  void dispose() {
    disposed = true;
  }
}

void main() {
  group('OpenAI 兼容客户端 · GitHub 工具循环', () {
    test('Kado：模型收到 github_read 工具，用户贴链接后可列目录/读文件并回填结果', () async {
      final provider = _kado();
      final github = _FakeGitHub();
      final bodies = <Map<String, Object?>>[];
      final headers = <Map<String, String>>[];
      final client = MockClient.streaming((request, bodyStream) async {
        headers.add(Map<String, String>.from(request.headers));
        bodies.add(
          Map<String, Object?>.from(
            jsonDecode(utf8.decode(await bodyStream.toBytes())) as Map,
          ),
        );
        if (bodies.length == 1) {
          return _stream(
            _toolSse(<String, Map<String, Object?>>{
              'github_read': <String, Object?>{
                'url': 'https://github.com/octo/demo/blob/main/README.md',
                'line_count': 30,
              },
            }),
          );
        }
        return _stream(_textSse('README 已读'));
      });
      final backend = OpenAiClient(
        provider: provider,
        clientFactory: () => client,
        githubService: github,
      );
      const token = 'ghp_never_send_this_to_model_1234567890';
      final events = await _collect(
        backend,
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[
            const ChatTurn.user(
              '帮我读 https://github.com/octo/demo/blob/main/README.md',
            ),
          ],
          readGitHub: true,
          githubToken: token,
        ),
      );

      expect(bodies, hasLength(2));
      expect(github.calls, hasLength(1));
      expect(
        github.calls.single['url'],
        'https://github.com/octo/demo/blob/main/README.md',
      );
      expect(github.calls.single['lineCount'], 30);
      expect(github.disposed, isFalse, reason: '注入的 service 由调用方释放');

      final first = bodies[0];
      expect(first['model'], 'kado');
      expect(first['safety_identifier'], 'keepsake_p-kado');
      expect(first.containsKey('thinking'), isFalse);
      expect(first.containsKey('tools'), isTrue);
      final tools = (first['tools'] as List).cast<Map<String, Object?>>();
      expect(tools, hasLength(1));
      final function = (tools.single['function'] as Map)
          .cast<String, Object?>();
      expect(function['name'], 'github_read');
      expect('${function['description']}', contains('GitHub 访问令牌'));
      expect('${function['description']}', contains('不要让用户在聊天里发送或粘贴 Token'));
      final props = ((function['parameters'] as Map)['properties'] as Map).keys
          .toSet();
      expect(
        props,
        containsAll(<String>[
          'url',
          'path',
          'ref',
          'start_line',
          'start_column',
          'line_count',
        ]),
      );
      expect(first.containsKey('web_search'), isFalse);
      expect(headers[0]['x-kado-web-search'], 'off');

      // 第二轮：assistant tool_calls + role:tool 已回填；不含 GitHub Token。
      final second = bodies[1];
      final messages = (second['messages'] as List)
          .cast<Map<String, Object?>>();
      final assistant = messages.firstWhere(
        (m) => m['role'] == 'assistant' && m['tool_calls'] != null,
      );
      expect((assistant['tool_calls'] as List).single, isA<Map>());
      final toolMessage = messages.firstWhere((m) => m['role'] == 'tool');
      expect(toolMessage['tool_call_id'], 'call_0');
      expect('${toolMessage['content']}', contains('hello from github'));
      for (final body in bodies) {
        final text = jsonEncode(body);
        expect(text, isNot(contains(token)));
        expect(text, isNot(contains('githubToken')));
      }
      expect(
        headers.every((h) => h['authorization'] == 'Bearer kado_live_test_key'),
        isTrue,
      );

      expect(
        events.whereType<TextDelta>().map((e) => e.text).join(),
        'README 已读',
      );
      expect(events.whereType<Done>().single.finishReason, 'stop');
      expect(events.whereType<Usage>(), isNotEmpty);
      github.dispose();
      backend.dispose();
    });

    test('Kado 开着内置联网 + GitHub：仍允许服务端 web_search；只声明 github_read', () async {
      final provider = _kado();
      final github = _FakeGitHub();
      final bodies = <Map<String, Object?>>[];
      final headers = <Map<String, String>>[];
      final client = MockClient.streaming((request, bodyStream) async {
        headers.add(Map<String, String>.from(request.headers));
        bodies.add(
          Map<String, Object?>.from(
            jsonDecode(utf8.decode(await bodyStream.toBytes())) as Map,
          ),
        );
        if (bodies.length == 1) {
          return _stream(
            _toolSse(<String, Map<String, Object?>>{
              'github_read': <String, Object?>{
                'url': 'https://github.com/octo/demo',
              },
            }),
          );
        }
        return _stream(_textSse('ok'));
      });
      final backend = OpenAiClient(
        provider: provider,
        clientFactory: () => client,
        githubService: github,
      );
      await _collect(
        backend,
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[const ChatTurn.user('读这个 GitHub 仓库')],
          search: true,
          readGitHub: true,
        ),
      );
      expect(headers[0].containsKey('x-kado-web-search'), isFalse);
      final tools = (bodies[0]['tools'] as List).cast<Map<String, Object?>>();
      expect(
        tools.map((t) => (t['function'] as Map)['name']).toList(),
        <String>['github_read'],
      );
      expect(bodies[0].toString(), isNot(contains('deepseek_web_search')));
      github.dispose();
      backend.dispose();
    });

    test('DeepSeek 同样可用；普通轮默认不声明 GitHub 工具，且不发 Kado 自定义头', () async {
      final provider = _deepSeek();
      final github = _FakeGitHub();
      final bodies = <Map<String, Object?>>[];
      final client = MockClient.streaming((request, bodyStream) async {
        bodies.add(
          Map<String, Object?>.from(
            jsonDecode(utf8.decode(await bodyStream.toBytes())) as Map,
          ),
        );
        if (bodies.length == 1) {
          return _stream(
            _toolSse(<String, Map<String, Object?>>{
              'github_read': <String, Object?>{
                'url': 'https://github.com/octo/demo',
                'path': 'lib/main.dart',
              },
            }),
          );
        }
        return _stream(_textSse('done'));
      });
      final backend = OpenAiClient(
        provider: provider,
        clientFactory: () => client,
        githubService: github,
      );
      final events = await _collect(
        backend,
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[
            const ChatTurn.user(
              '读 github.com/octo/demo/blob/main/lib/main.dart',
            ),
          ],
          readGitHub: true,
        ),
      );
      expect(bodies, hasLength(2));
      final tools = (bodies[0]['tools'] as List).cast<Map<String, Object?>>();
      expect(tools.single['type'], 'function');
      expect((tools.single['function'] as Map)['name'], 'github_read');
      expect(bodies[0]['thinking'], <String, Object?>{'type': 'disabled'});
      expect(bodies[0].toString(), isNot(contains('deepseek_web_search')));
      expect(bodies[0].toString(), isNot(contains('safety_identifier')));
      expect(github.calls.single['path'], 'lib/main.dart');
      expect(events.whereType<TextDelta>().last.text, 'done');
      expect(
        (bodies[1]['messages'] as List).whereType<Map>().any(
          (m) => m['role'] == 'tool',
        ),
        isTrue,
      );
      github.dispose();
      backend.dispose();

      // 普通 DeepSeek 请求（readGitHub=false）仍走原 _pump，不应出现 GitHub 工具。
      final plainBodies = <Map<String, Object?>>[];
      final plainClient = MockClient.streaming((request, bodyStream) async {
        plainBodies.add(
          Map<String, Object?>.from(
            jsonDecode(utf8.decode(await bodyStream.toBytes())) as Map,
          ),
        );
        return _stream(_textSse('plain'));
      });
      final plainBackend = OpenAiClient(
        provider: provider,
        clientFactory: () => plainClient,
        githubService: github,
      );
      await _collect(
        plainBackend,
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[const ChatTurn.user('hello')],
        ),
      );
      expect(plainBodies.single.containsKey('tools'), isFalse);
      expect(github.calls, hasLength(1));
      plainBackend.dispose();
    });

    test('外部搜索 + GitHub 工具同轮可用，多工具并行回填', () async {
      final provider = _kado();
      final github = _FakeGitHub();
      final search = _FakeSearch();
      final bodies = <Map<String, Object?>>[];
      final client = MockClient.streaming((request, bodyStream) async {
        bodies.add(
          Map<String, Object?>.from(
            jsonDecode(utf8.decode(await bodyStream.toBytes())) as Map,
          ),
        );
        if (bodies.length == 1) {
          return _stream(
            _toolSse(<String, Map<String, Object?>>{
              'web_search': <String, Object?>{'query': 'GitHub 文档'},
              'github_read': <String, Object?>{
                'url': 'https://github.com/octo/demo/blob/main/README.md',
                'start_line': 2,
                'line_count': 12,
              },
            }),
          );
        }
        return _stream(_textSse('combined'));
      });
      final backend = OpenAiClient(
        provider: provider,
        clientFactory: () => client,
        webSearchService: search,
        githubService: github,
      );
      final events = await _collect(
        backend,
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[const ChatTurn.user('查这个 GitHub 文档')],
          search: true,
          webSearch: const WebSearchConfig(
            mode: WebSearchMode.external,
            apiKey: 'search-test-key',
          ),
          readGitHub: true,
        ),
      );
      final tools = (bodies[0]['tools'] as List).cast<Map<String, Object?>>();
      expect(tools.map((t) => (t['function'] as Map)['name']).toSet(), <String>{
        'web_search',
        'read_url',
        'github_read',
      });
      expect(github.calls.single['startLine'], 2);
      expect(github.calls.single['lineCount'], 12);
      expect(search.queries, <String>['GitHub 文档']);
      final toolMessages = (bodies[1]['messages'] as List)
          .whereType<Map>()
          .where((m) => m['role'] == 'tool')
          .toList();
      expect(toolMessages, hasLength(2));
      expect(toolMessages.map((m) => m['tool_call_id']).toSet(), <String>{
        'call_0',
        'call_1',
      });
      expect(
        events.whereType<TextDelta>().map((e) => e.text).join(),
        'combined',
      );
      expect(search.disposed, isFalse);
      expect(github.disposed, isFalse);
      search.dispose();
      github.dispose();
      backend.dispose();
    });

    test('GitHub 读取失败回填成工具文本，模型仍继续回答', () async {
      final provider = _kado();
      final github = _FakeGitHub(
        error: const GitHubReadException(
          'GitHub 返回 404：私有仓库，请让用户在 Keepsake「设置 → GitHub 访问令牌」填写 Token。',
          statusCode: 404,
        ),
      );
      final bodies = <Map<String, Object?>>[];
      final client = MockClient.streaming((request, bodyStream) async {
        bodies.add(
          Map<String, Object?>.from(
            jsonDecode(utf8.decode(await bodyStream.toBytes())) as Map,
          ),
        );
        if (bodies.length == 1) {
          return _stream(
            _toolSse(<String, Map<String, Object?>>{
              'github_read': <String, Object?>{
                'url': 'https://github.com/octo/private',
              },
            }),
          );
        }
        return _stream(_textSse('需要配置 GitHub Token 才能读取私有仓库。'));
      });
      final backend = OpenAiClient(
        provider: provider,
        clientFactory: () => client,
        githubService: github,
      );
      final events = await _collect(
        backend,
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[const ChatTurn.user('读这个私有仓库')],
          readGitHub: true,
        ),
      );
      final toolMessage = (bodies[1]['messages'] as List)
          .whereType<Map>()
          .firstWhere((m) => m['role'] == 'tool');
      expect(
        '${toolMessage['content']}',
        contains('GitHub 读取失败：GitHub 返回 404'),
      );
      expect('${toolMessage['content']}', contains('GitHub 访问令牌'));
      expect(
        events.whereType<TextDelta>().map((e) => e.text).join(),
        contains('配置 GitHub Token'),
      );
      expect(events.whereType<Done>().single.finishReason, 'stop');
      github.dispose();
      backend.dispose();
    });

    test('GitHub 模式最多允许超过旧的 4 轮上限（长文档多次翻页），最后强制作答', () async {
      final provider = _kado();
      final github = _FakeGitHub();
      final bodies = <Map<String, Object?>>[];
      final client = MockClient.streaming((request, bodyStream) async {
        bodies.add(
          Map<String, Object?>.from(
            jsonDecode(utf8.decode(await bodyStream.toBytes())) as Map,
          ),
        );
        if (bodies.length <= 9) {
          return _stream(
            _toolSse(<String, Map<String, Object?>>{
              'github_read': <String, Object?>{
                'url': 'https://github.com/octo/demo/blob/main/long.md',
                'start_line': bodies.length * 2,
              },
            }),
          );
        }
        return _stream(_textSse('长文档读完了'));
      });
      final backend = OpenAiClient(
        provider: provider,
        clientFactory: () => client,
        githubService: github,
      );
      final events = await _collect(
        backend,
        ChatRequest(
          provider: provider,
          messages: <ChatTurn>[const ChatTurn.user('读长文档')],
          readGitHub: true,
        ),
      );
      expect(github.calls, hasLength(9));
      expect(bodies, hasLength(10));
      // 第 10 轮是最后一轮：不再给工具（旧的 4 轮上限已被长文档模式放宽）。
      expect(bodies.last.containsKey('tools'), isFalse);
      expect(bodies.last['messages'], isA<List>());
      expect(events.whereType<TextDelta>().map((e) => e.text).join(), '长文档读完了');
      expect(events.whereType<Done>().single.finishReason, 'stop');
      github.dispose();
      backend.dispose();
    });
  });
}
