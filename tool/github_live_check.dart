// GitHub 文件读取真实接口检查（不会把 Token 写入仓库或输出）。
//
// 用法（仓库根目录）：
//   $env:GITHUB_TOKEN = '<可选 GitHub PAT；私有仓库或提高 API 额度>'
//   $env:KADO_API_KEY = '<可选；提供后额外用真实 Kado 模型验证函数工具循环>'
//   dart run tool/github_live_check.dart
//
// 检查内容：公开仓库目录/文件、分页续读、含斜杠分支、>1MB 大文本、
// 私有仓库（需 GITHUB_TOKEN）、以及 Kado 模型实际调用 github_read（需 KADO_API_KEY）。

import 'dart:async';
import 'dart:io';

import 'package:keepsake/core/api/chat_backend.dart';
import 'package:keepsake/core/api/openai_client.dart';
import 'package:keepsake/core/api/provider_models.dart';
import 'package:keepsake/core/github/github_reader.dart';

late final String ghToken;
late final String kadoKey;

int passed = 0;
int failed = 0;
int skipped = 0;

Future<void> main() async {
  ghToken = (Platform.environment['GITHUB_TOKEN'] ?? '').trim();
  kadoKey = (Platform.environment['KADO_API_KEY'] ?? '').trim();
  stdout.writeln(
    'GitHub live check · ${DateTime.now().toUtc().toIso8601String()}',
  );
  final reader = GitHubReader(token: ghToken);
  try {
    await _check('公开仓库根目录', () async {
      final result = await reader.read(
        url: 'https://github.com/flutter/flutter',
      );
      _require(
        result.data['kind'] == 'directory',
        'kind=${result.data['kind']}',
      );
      _require('${result.data['ref']}'.isNotEmpty, '缺少默认分支');
      final entries = result.data['entries'] as List? ?? const <Object?>[];
      _require(
        entries.any((e) => e is Map && e['name'] == 'README.md'),
        '根目录缺少 README.md',
      );
      return 'ref=${result.data['ref']} entries=${result.data['returned_entries']}';
    });

    await _check('公开文件分页续读', () async {
      const url = 'https://github.com/2806577488/keepsake/blob/main/README.md';
      final first = await reader.read(url: url, lineCount: 20);
      _require(first.data['kind'] == 'file', 'kind=${first.data['kind']}');
      _require(first.data['has_more'] == true, '第一页应 has_more=true');
      _require(first.data['next_start_line'] is int, '缺少 next_start_line');
      final second = await reader.read(
        url: url,
        startLine: first.data['next_start_line'] as int,
        startColumn: first.data['next_start_column'] as int,
        lineCount: 20,
      );
      _require(second.data['kind'] == 'file', '第二页 kind 不对');
      _require('${second.data['content']}'.isNotEmpty, '第二页为空');
      return 'total_lines=${first.data['total_lines']}; '
          'first=${first.data['start_line']}-${first.data['end_line']}; '
          'second=${second.data['start_line']}-${second.data['end_line']}';
    });

    await _check('含斜杠分支 release/1.100', () async {
      final result = await reader.read(
        url: 'https://github.com/microsoft/vscode/blob/release/1.100/README.md',
        lineCount: 5,
      );
      _require(result.data['kind'] == 'file', 'kind=${result.data['kind']}');
      _require(
        result.data['ref'] == 'release/1.100',
        'ref=${result.data['ref']}',
      );
      _require(
        result.data['path'] == 'README.md',
        'path=${result.data['path']}',
      );
      return 'ref=${result.data['ref']} lines=${result.data['total_lines']}';
    });

    await _check('大于 1MB 的文本文件（Git Blob raw）', () async {
      final result = await reader.read(
        url: 'https://github.com/flutter/flutter/blob/master/packages/flutter/lib/src/material/icons.dart',
        lineCount: 5,
      );
      final size = result.data['size_bytes'] as int? ?? 0;
      _require(result.data['kind'] == 'file', 'kind=${result.data['kind']}');
      _require(size > 1024 * 1024, 'size=$size 不超过 1MB，未覆盖大文件路径');
      _require('${result.data['content']}'.contains('Copyright'), '大文件正文不符');
      return 'size=$size total_lines=${result.data['total_lines']}';
    });

    if (ghToken.isEmpty) {
      _skip('私有仓库', '没有 GITHUB_TOKEN');
    } else {
      await _check('私有仓库目录（需 Token）', () async {
        final result = await reader.read(
          url: 'https://github.com/2806577488/keepsake-1214',
        );
        _require(
          result.data['kind'] == 'directory',
          'kind=${result.data['kind']}',
        );
        _require(
          result.data['repository'] == '2806577488/keepsake-1214',
          'repo 不符',
        );
        return 'entries=${result.data['returned_entries']} ref=${result.data['ref']}';
      });
    }
  } finally {
    reader.dispose();
  }

  if (kadoKey.isEmpty) {
    _skip('Kado 模型实际调用 github_read', '没有 KADO_API_KEY');
  } else {
    final provider = AiProvider(
      id: 'github_live_check_7f3a9c1e',
      presetId: presetKadoId,
      name: 'Kado',
      baseUrl: kKadoBaseUrl,
      apiKey: kadoKey,
      model: kKadoDefaultModel,
      supportsThinking: true,
      supportsSearch: true,
      supportsImages: true,
    );
    await _check('Kado 模型实际调用 github_read（私有仓库目录）', () async {
      if (ghToken.isEmpty) {
        throw StateError('需要 GITHUB_TOKEN 才能验证私有仓库');
      }
      final spy = _SpyGitHub(GitHubReader(token: ghToken));
      final backend = OpenAiClient(provider: provider, githubService: spy);
      try {
        final events = <ChatEvent>[];
        await for (final event
            in backend
                .streamChat(
                  ChatRequest(
                    provider: provider,
                    messages: <ChatTurn>[
                      ChatTurn.user(
                        '请用 github_read 工具读取这个私有仓库的根目录，告诉我前 3 个条目：'
                        'https://github.com/2806577488/keepsake-1214 。不要凭记忆。',
                      ),
                    ],
                    readGitHub: true,
                    githubToken: ghToken,
                    maxTokens: 1024,
                  ),
                )
                .timeout(const Duration(seconds: 150))) {
          events.add(event);
        }
        final text = events.whereType<TextDelta>().map((e) => e.text).join();
        final errors = events
            .whereType<Failure>()
            .map((e) => e.error.message)
            .toList();
        _require(errors.isEmpty, 'errors=$errors');
        _require(spy.calls > 0, '模型没有调用 github_read');
        _require(spy.directoryCalls > 0, '没有成功读到目录');
        _require(text.trim().isNotEmpty, '最终正文为空');
        return 'github_read calls=${spy.calls}; directory=${spy.directoryCalls}; '
            'answer_chars=${text.length}';
      } finally {
        spy.dispose();
        backend.dispose();
      }
    });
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
    stdout.writeln('      $detail');
  } catch (error) {
    failed++;
    stdout.writeln('FAIL  $name  (${watch.elapsedMilliseconds}ms)');
    stdout.writeln(
      '      ${error.toString().replaceAll(ghToken, '***').replaceAll(kadoKey, '***').replaceAll(RegExp(r'\s+'), ' ')}',
    );
  }
}

void _skip(String name, String reason) {
  skipped++;
  stdout.writeln('SKIP  $name');
  stdout.writeln('      $reason');
}

void _require(bool condition, String message) {
  if (!condition) throw StateError(message);
}

class _SpyGitHub implements GitHubFileService {
  _SpyGitHub(this.inner);

  final GitHubReader inner;
  int calls = 0;
  int directoryCalls = 0;

  @override
  Future<GitHubReadResult> read({
    required String url,
    String? path,
    String? ref,
    int startLine = 1,
    int startColumn = 1,
    int lineCount = kGitHubToolDefaultLines,
  }) async {
    calls++;
    final result = await inner.read(
      url: url,
      path: path,
      ref: ref,
      startLine: startLine,
      startColumn: startColumn,
      lineCount: lineCount,
    );
    if (result.data['kind'] == 'directory') directoryCalls++;
    return result;
  }

  @override
  void dispose() => inner.dispose();
}
