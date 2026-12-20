import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:keepsake/core/github/github_reader.dart';

http.Response _json(
  Object body, {
  int status = 200,
  Map<String, String>? headers,
}) => http.Response(
  jsonEncode(body),
  status,
  headers: <String, String>{
    'content-type': 'application/json; charset=utf-8',
    ...?headers,
  },
);

Map<String, Object?> _repo({
  String defaultBranch = 'main',
  String fullName = 'octo/demo',
}) => <String, Object?>{
  'default_branch': defaultBranch,
  'full_name': fullName,
  'private': false,
};

Map<String, Object?> _fileMeta(
  String text, {
  String path = 'docs/guide.md',
  String sha = 'sha-default',
  String encoding = 'base64',
}) => <String, Object?>{
  'type': 'file',
  'name': path.split('/').last,
  'path': path,
  'size': utf8.encode(text).length,
  'sha': sha,
  'encoding': encoding,
  'content': encoding == 'base64'
      ? base64Encode(utf8.encode(text))
            .replaceAllMapped(RegExp(r'.{1,20}'), (m) => '${m.group(0)}\n')
      : '',
};

class _Api {
  _Api(this.handler);

  final Future<http.Response> Function(http.Request request) handler;
  final List<http.Request> requests = <http.Request>[];

  GitHubReader reader({
    String token = '',
    Duration timeout = const Duration(seconds: 5),
  }) => GitHubReader(
    token: token,
    timeout: timeout,
    clientFactory: () => MockClient((request) async {
      requests.add(request);
      return handler(request);
    }),
  );
}

void main() {
  group('GitHub URL parsing', () {
    test('仓库根 / blob / tree / raw / raw.githubusercontent 形式', () {
      final root = parseGitHubLink('https://github.com/octo/demo')!;
      expect(root.owner, 'octo');
      expect(root.repo, 'demo');
      expect(root.kind, 'repo');
      expect(root.tail, isEmpty);

      final blob = parseGitHubLink(
        'https://github.com/octo/demo/blob/main/docs/my%20file.md#L10',
      )!;
      expect(blob.owner, 'octo');
      expect(blob.repo, 'demo');
      expect(blob.kind, 'blob');
      expect(blob.tail, <String>['main', 'docs', 'my file.md']);

      final tree = parseGitHubLink(
        'github.com/octo/demo/tree/release/1.0/lib/src',
      )!;
      expect(tree.kind, 'tree');
      expect(tree.tail, <String>['release', '1.0', 'lib', 'src']);

      final raw = parseGitHubLink(
        'https://raw.githubusercontent.com/octo/demo/main/a.txt',
      )!;
      expect(raw.kind, 'raw');
      expect(raw.tail, <String>['main', 'a.txt']);

      final dotGit = parseGitHubLink('https://www.github.com/octo/demo.git/')!;
      expect(dotGit.repo, 'demo');
    });

    test('拒绝非 GitHub / 非文件链接', () {
      expect(parseGitHubLink('https://gitlab.com/octo/demo'), isNull);
      expect(parseGitHubLink('https://github.com/octo/demo/issues/12'), isNull);
      expect(parseGitHubLink('https://github.com/octo'), isNull);
      expect(parseGitHubLink('octo/demo'), isNull);
      expect(parseGitHubLink(''), isNull);
    });

    test('containsGitHubLink 只在聊天文本中出现真正 GitHub 仓库链接时为真', () {
      expect(
        containsGitHubLink(
          '帮我读 https://github.com/octo/demo/blob/main/README.md',
        ),
        isTrue,
      );
      expect(
        containsGitHubLink('看 github.com/octo/demo/tree/main/lib'),
        isTrue,
      );
      expect(
        containsGitHubLink(
          'https://raw.githubusercontent.com/octo/demo/main/a.txt',
        ),
        isTrue,
      );
      expect(containsGitHubLink('没有链接，只是普通聊天'), isFalse);
      expect(containsGitHubLink('https://notgithub.com/octo/demo'), isFalse);
    });
  });

  group('目录与文本读取', () {
    test('仓库根：用默认分支列目录；返回 path/type/size_bytes', () async {
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') {
          return _json(_repo(defaultBranch: 'trunk'));
        }
        if (request.url.path == '/repos/octo/demo/contents') {
          return _json(<Object?>[
            <String, Object?>{
              'name': 'lib',
              'path': 'lib',
              'type': 'dir',
              'size': 0,
            },
            <String, Object?>{
              'name': 'README.md',
              'path': 'README.md',
              'type': 'file',
              'size': 123,
            },
          ]);
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();
      final result = await reader.read(url: 'https://github.com/octo/demo');
      expect(result.data['ok'], isTrue);
      expect(result.data['kind'], 'directory');
      expect(result.data['ref'], 'trunk');
      expect(result.data['path'], '');
      expect(result.data['total_entries'], 2);
      expect(result.data['truncated'], isFalse);
      final entries = (result.data['entries'] as List)
          .cast<Map<String, Object?>>();
      expect(entries[0]['path'], 'lib');
      expect(entries[0]['type'], 'dir');
      expect(entries[1]['path'], 'README.md');
      expect(entries[1]['size_bytes'], 123);
      expect(api.requests[1].url.queryParameters['ref'], 'trunk');
      reader.dispose();
    });

    test('目录条目可翻页：第一页标 has_more/next_start_line，第二页拿剩余条目', () async {
      final entries = List<Object?>.generate(
        205,
        (i) => <String, Object?>{
          'name': 'f$i',
          'path': 'dir/f$i',
          'type': 'file',
          'size': i,
        },
      );
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        return _json(entries);
      });
      final reader = api.reader();
      final result = await reader.read(
        url: 'https://github.com/octo/demo/tree/main/dir',
      );
      expect(result.data['kind'], 'directory');
      expect(result.data['total_entries'], 205);
      expect(result.data['returned_entries'], kGitHubToolMaxDirectoryEntries);
      expect(result.data['truncated'], isTrue);
      expect(result.data['has_more'], isTrue);
      expect(result.data['next_start_line'], 201);
      expect(result.data['next_start_column'], 1);
      expect('${result.data['notice']}', contains('start_line=201'));
      expect(
        (result.data['entries'] as List).first,
        containsPair('name', 'f0'),
      );

      final second = await reader.read(
        url: 'https://github.com/octo/demo/tree/main/dir',
        startLine: result.data['next_start_line'] as int,
        lineCount: kGitHubToolMaxDirectoryEntries,
      );
      expect(second.data['returned_entries'], 5);
      expect(second.data['start_entry'], 201);
      expect(second.data['end_entry'], 205);
      expect(second.data['truncated'], isFalse);
      expect(second.data['has_more'], isFalse);
      expect(second.data['next_start_line'], isNull);
      expect(
        (second.data['entries'] as List)
            .map((e) => (e as Map)['name'])
            .toList(),
        <String>['f200', 'f201', 'f202', 'f203', 'f204'],
      );
      reader.dispose();
    });

    test('路径含空格/中文/#：每段只编码一次，ref 放在 query 参数', () async {
      late Uri contentUri;
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        contentUri = request.url;
        return _json(_fileMeta('全文\n', path: 'docs/my file/中文#1.md'));
      });
      final reader = api.reader();
      final result = await reader.read(
        url: 'https://github.com/octo/demo/blob/main/docs/my%20file/%E4%B8%AD%E6%96%87%231.md',
      );
      expect(result.data['kind'], 'file');
      expect(
        contentUri.toString(),
        'https://api.github.com/repos/octo/demo/contents/docs/my%20file/'
        '%E4%B8%AD%E6%96%87%231.md?ref=main',
      );
      expect(contentUri.queryParameters['ref'], 'main');
      expect(result.data['path'], 'docs/my file/中文#1.md');
      reader.dispose();
    });

    test('按行分页：返回 total_lines / has_more / next_start_line，无静默截断', () async {
      final text = List<String>.generate(12, (i) => 'line ${i + 1}').join('\n');
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        if (request.url.path == '/repos/octo/demo/contents/docs/guide.md') {
          return _json(_fileMeta(text));
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();
      final first = await reader.read(
        url: 'https://github.com/octo/demo/blob/main/docs/guide.md',
        startLine: 3,
        lineCount: 5,
      );
      expect(first.data['kind'], 'file');
      expect(first.data['total_lines'], 12);
      expect(first.data['start_line'], 3);
      expect(first.data['end_line'], 7);
      expect(first.data['returned_lines'], 5);
      expect(first.data['has_more'], isTrue);
      expect(first.data['next_start_line'], 8);
      expect(first.data['next_start_column'], 1);
      expect('${first.data['content']}', contains('   3| line 3'));
      expect('${first.data['content']}', contains('   7| line 7'));
      expect('${first.data['content']}', isNot(contains('   8| line 8')));
      expect(api.requests[1].url.queryParameters['ref'], 'main');

      final second = await reader.read(
        url: 'https://github.com/octo/demo/blob/main/docs/guide.md',
        startLine: first.data['next_start_line'] as int,
        startColumn: first.data['next_start_column'] as int,
        lineCount: 5,
      );
      expect(second.data['start_line'], 8);
      expect(second.data['end_line'], 12);
      expect(second.data['has_more'], isFalse);
      expect(second.data['next_start_line'], isNull);
      expect('${second.data['content']}', contains('  12| line 12'));
      reader.dispose();
    });

    test('单行超长：同一行按 next_start_column 续读，拼起来完整无缺', () async {
      final longLine = 'x' * (kGitHubToolMaxChars + 1234);
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        return _json(_fileMeta(longLine, path: 'minified.json'));
      });
      final reader = api.reader();
      final first = await reader.read(
        url: 'https://github.com/octo/demo/blob/main/minified.json',
        lineCount: 400,
      );
      expect(first.data['end_line'], 1);
      expect(first.data['returned_lines'], 1);
      expect(first.data['has_more'], isTrue);
      expect(first.data['next_start_line'], 1);
      final nextColumn = first.data['next_start_column'] as int;
      expect(nextColumn, greaterThan(1));
      final firstContent = first.data['content'] as String;
      expect(firstContent, startsWith('   1| '));
      expect(first.data['returned_chars'], kGitHubToolMaxChars);

      final second = await reader.read(
        url: 'https://github.com/octo/demo/blob/main/minified.json',
        startLine: first.data['next_start_line'] as int,
        startColumn: nextColumn,
        lineCount: 400,
      );
      final secondContent = second.data['content'] as String;
      expect(secondContent, startsWith('   1| '));
      final combined = firstContent.substring(6) + secondContent.substring(6);
      expect(combined, longLine);
      expect(second.data['has_more'], isFalse);
      reader.dispose();
    });

    test('起始行超出总行数：空内容 + 可读 notice', () async {
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        return _json(_fileMeta('a\nb\nc'));
      });
      final reader = api.reader();
      final result = await reader.read(
        url: 'https://github.com/octo/demo/blob/main/docs/guide.md',
        startLine: 99,
      );
      expect(result.data['total_lines'], 3);
      expect(result.data['returned_lines'], 0);
      expect(result.data['content'], '');
      expect(result.data['has_more'], isFalse);
      expect('${result.data['notice']}', contains('超出总行数'));
      reader.dispose();
    });

    test(
      '大文件（Contents 无 content / encoding=none）：走 Git Blob raw，带认证头',
      () async {
        final text = 'large docs\n第二行\n第三行\n';
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/private-demo') {
            return _json(
              _repo(defaultBranch: 'dev', fullName: 'octo/private-demo'),
            );
          }
          if (request.url.path == '/repos/octo/private-demo/contents/big.txt') {
            return _json(<String, Object?>{
              'type': 'file',
              'path': 'big.txt',
              'size': 1500000,
              'sha': 'blob-sha-1',
              'encoding': 'none',
              'content': '',
            });
          }
          if (request.url.path ==
              '/repos/octo/private-demo/git/blobs/blob-sha-1') {
            return http.Response.bytes(utf8.encode(text), 200);
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader(token: 'ghp_private_test_token_1234567890');
        final result = await reader.read(
          url: 'https://github.com/octo/private-demo/blob/dev/big.txt',
        );
        expect(result.data['kind'], 'file');
        expect(result.data['total_lines'], 3);
        expect('${result.data['content']}', contains('large docs'));
        final blobRequest = api.requests.firstWhere(
          (r) => r.url.path.endsWith('/git/blobs/blob-sha-1'),
        );
        expect(
          blobRequest.headers['accept'],
          'application/vnd.github.raw+json',
        );
        expect(
          blobRequest.headers['authorization'],
          'Bearer ghp_private_test_token_1234567890',
        );
        expect(
          api.requests.every(
            (r) =>
                r.headers['authorization'] ==
                'Bearer ghp_private_test_token_1234567890',
          ),
          isTrue,
        );
        expect(
          result.toolContent,
          isNot(contains('ghp_private_test_token_1234567890')),
        );
        reader.dispose();
      },
    );

    test('同一 reader 翻页复用 Contents 与 Git Blob 缓存，不重复下载大文件', () async {
      final lines = List<String>.generate(
        500,
        (i) => 'line ${i + 1}',
      ).join('\n');
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        if (request.url.path == '/repos/octo/demo/contents/docs/big.txt') {
          return _json(<String, Object?>{
            'type': 'file',
            'path': 'docs/big.txt',
            'size': 5000000,
            'sha': 'big-sha',
            'encoding': 'none',
            'content': '',
          });
        }
        if (request.url.path == '/repos/octo/demo/git/blobs/big-sha') {
          return http.Response.bytes(utf8.encode(lines), 200);
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();
      final first = await reader.read(
        url: 'https://github.com/octo/demo/blob/main/docs/big.txt',
        lineCount: 200,
      );
      final callsAfterFirst = api.requests.length;
      expect(callsAfterFirst, 3); // repo metadata + contents metadata + blob
      final second = await reader.read(
        url: 'https://github.com/octo/demo/blob/main/docs/big.txt',
        startLine: first.data['next_start_line'] as int,
        lineCount: 200,
      );
      expect(api.requests.length, callsAfterFirst, reason: '第二页不应再请求 GitHub');
      expect('${second.data['content']}', contains(' 201| line 201'));
      expect(second.data['has_more'], isTrue);
      reader.dispose();
    });

    test('ipynb：渲染 cell 代码/Markdown，省略输出；保留行号分页', () async {
      final notebook = jsonEncode(<String, Object?>{
        'nbformat': 4,
        'cells': <Object?>[
          <String, Object?>{
            'cell_type': 'markdown',
            'source': <String>['# Demo\n', 'Some text'],
          },
          <String, Object?>{
            'cell_type': 'code',
            'source': <String>['print("hi")'],
            'outputs': <Object?>[
              <String, Object?>{
                'output_type': 'stream',
                'text': <String>['hi'],
              },
            ],
          },
        ],
      });
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        return _json(_fileMeta(notebook, path: 'demo.ipynb'));
      });
      final reader = api.reader();
      final result = await reader.read(
        url: 'https://raw.githubusercontent.com/octo/demo/main/demo.ipynb',
        lineCount: 50,
      );
      final content = '${result.data['content']}';
      expect(result.data['kind'], 'file');
      expect('${result.data['rendered_from']}', contains('ipynb'));
      expect(content, contains('# Notebook: demo.ipynb'));
      expect(content, contains('## Cell 1 · markdown'));
      expect(content, contains('# Demo'));
      expect(content, contains('## Cell 2 · code'));
      expect(content, contains('print("hi")'));
      expect(content, contains('1 output(s) omitted'));
      expect(result.data['total_lines'], greaterThan(5));
      reader.dispose();
    });

    test('二进制 / 可疑扩展名 / 非 UTF-8 / LFS 指针：明确返回不可文本读取', () async {
      Future<Map<String, Object?>> readFile(
        String path,
        Map<String, Object?> meta,
      ) async {
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          return _json(meta);
        });
        final reader = api.reader();
        try {
          return (await reader.read(
            url: 'https://github.com/octo/demo/blob/main/$path',
          )).data;
        } finally {
          reader.dispose();
        }
      }

      final png = await readFile('a.png', <String, Object?>{
        'type': 'file',
        'path': 'a.png',
        'size': 100,
        'sha': 'x',
        'encoding': 'base64',
        'content': base64Encode(<int>[0x89, 0x50, 0x4e, 0x47]),
      });
      expect(png['kind'], 'binary');
      expect('${png['message']}', contains('二进制'));

      // 没有扩展名、但内容以 PNG 魔数开头：仍判为二进制。
      final magicApi = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        if (request.url.path == '/repos/octo/demo/contents/unknown') {
          return _json(<String, Object?>{
            'type': 'file',
            'path': 'unknown',
            'size': 4,
            'sha': 'magic-sha',
            'encoding': 'none',
            'content': '',
          });
        }
        if (request.url.path == '/repos/octo/demo/git/blobs/magic-sha') {
          return http.Response.bytes(<int>[0x89, 0x50, 0x4e, 0x47], 200);
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final magicReader = magicApi.reader();
      final magic = (await magicReader.read(
        url: 'https://github.com/octo/demo/blob/main/unknown',
      )).data;
      expect(magic['kind'], 'binary');
      magicReader.dispose();

      final badUtf8 = await readFile('a.dat', <String, Object?>{
        'type': 'file',
        'path': 'a.dat',
        'size': 4,
        'sha': 'x',
        'encoding': 'base64',
        'content': base64Encode(<int>[0xc3, 0x28, 0xa0, 0xa1]),
      });
      expect(badUtf8['kind'], 'binary');
      expect('${badUtf8['message']}', contains('UTF-8'));

      final lfs = await readFile('model.lfs', <String, Object?>{
        'type': 'file',
        'path': 'model.lfs',
        'size': 130,
        'sha': 'x',
        'encoding': 'base64',
        'content': base64Encode(
          utf8.encode(
            'version https://git-lfs.github.com/spec/v1\noid sha256:abc\nsize 123\n',
          ),
        ),
      });
      expect(lfs['kind'], 'lfs_pointer');
      expect('${lfs['message']}', contains('Git LFS'));
    });
  });

  group('ref / 路径解析与错误', () {
    test('含斜杠分支：matching-refs 查 heads + tags，读 release/1.100', () async {
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        if (request.url.path ==
            '/repos/octo/demo/git/matching-refs/heads/release') {
          return _json(<Object?>[
            <String, Object?>{'ref': 'refs/heads/release/1.100'},
          ]);
        }
        if (request.url.path ==
            '/repos/octo/demo/git/matching-refs/tags/release') {
          return _json(<Object?>[]);
        }
        if (request.url.path == '/repos/octo/demo/contents/README.md' &&
            request.url.queryParameters['ref'] == 'release/1.100') {
          return _json(_fileMeta('release readme\n', path: 'README.md'));
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();
      final result = await reader.read(
        url: 'https://github.com/octo/demo/blob/release/1.100/README.md',
      );
      expect(result.data['kind'], 'file');
      expect(result.data['ref'], 'release/1.100');
      expect(result.data['path'], 'README.md');
      expect('${result.data['content']}', contains('release readme'));
      expect(
        api.requests.any(
          (r) => r.url.path.endsWith('/git/matching-refs/heads/release'),
        ),
        isTrue,
      );
      reader.dispose();
    });

    test('最长 ref 候选路径不存在时，回退到较短 ref 的正确文件', () async {
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        if (request.url.path ==
            '/repos/octo/demo/git/matching-refs/heads/feature') {
          return _json(<Object?>[
            <String, Object?>{'ref': 'refs/heads/feature'},
            <String, Object?>{'ref': 'refs/heads/feature/foo'},
          ]);
        }
        if (request.url.path ==
            '/repos/octo/demo/git/matching-refs/tags/feature') {
          return _json(<Object?>[]);
        }
        if (request.url.queryParameters['ref'] == 'feature/foo' &&
            request.url.path == '/repos/octo/demo/contents/README.md') {
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        }
        if (request.url.queryParameters['ref'] == 'feature' &&
            request.url.path == '/repos/octo/demo/contents/foo/README.md') {
          return _json(_fileMeta('short ref file\n', path: 'foo/README.md'));
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();
      final result = await reader.read(
        url: 'https://github.com/octo/demo/blob/feature/foo/README.md',
      );
      expect(result.data['ref'], 'feature');
      expect(result.data['path'], 'foo/README.md');
      expect('${result.data['content']}', contains('short ref file'));
      reader.dispose();
    });

    test('refs/heads 限定形式、HEAD 别名、显式 ref+path 覆盖', () async {
      final requestedRefs = <String>[];
      final requestedPaths = <String>[];
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') {
          return _json(_repo(defaultBranch: 'trunk'));
        }
        if (request.url.path ==
            '/repos/octo/demo/git/matching-refs/heads/release') {
          return _json(<Object?>[
            <String, Object?>{'ref': 'refs/heads/release/1.100'},
          ]);
        }
        if (request.url.path.startsWith('/repos/octo/demo/contents/')) {
          requestedRefs.add(request.url.queryParameters['ref'] ?? '');
          requestedPaths.add(
            request.url.path.substring('/repos/octo/demo/contents/'.length),
          );
          return _json(_fileMeta('ok\n', path: 'README.md'));
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();

      final qualified = await reader.read(
        url: 'https://raw.githubusercontent.com/octo/demo/refs/heads/release/1.100/README.md',
      );
      expect(qualified.data['ref'], 'refs/heads/release/1.100');
      expect(qualified.data['path'], 'README.md');

      final head = await reader.read(
        url: 'https://raw.githubusercontent.com/octo/demo/HEAD/docs/other.md',
      );
      expect(head.data['ref'], 'trunk');
      expect(head.data['path'], 'docs/other.md');

      final override = await reader.read(
        url: 'https://github.com/octo/demo',
        ref: 'dev',
        path: 'lib/main.dart',
      );
      expect(override.data['ref'], 'dev');
      expect(override.data['path'], 'lib/main.dart');
      expect(
        requestedRefs,
        containsAll(<String>['refs/heads/release/1.100', 'trunk', 'dev']),
      );
      expect(
        requestedPaths,
        containsAll(<String>['README.md', 'docs/other.md', 'lib/main.dart']),
      );
      reader.dispose();
    });

    test('无 Token 的 404：提示可能是私有仓库，去设置填 Token，不要在聊天里要 Token', () async {
      final api = _Api(
        (request) async =>
            _json(<String, Object?>{'message': 'Not Found'}, status: 404),
      );
      final reader = api.reader();
      await expectLater(
        reader.read(url: 'https://github.com/octo/private-demo'),
        throwsA(
          isA<GitHubReadException>()
              .having((e) => e.statusCode, 'statusCode', 404)
              .having((e) => e.message, 'message', contains('私有仓库'))
              .having((e) => e.message, 'message', contains('GitHub 访问令牌'))
              .having((e) => e.message, 'message', contains('不要在聊天里')),
        ),
      );
      reader.dispose();
    });

    test('无效 Token 的 401：明确提示，且错误消息不回显 Token', () async {
      const token = 'ghp_invalid_secret_token_1234567890';
      final api = _Api(
        (request) async =>
            _json(<String, Object?>{'message': 'Bad credentials'}, status: 401),
      );
      final reader = api.reader(token: token);
      try {
        await reader.read(url: 'https://github.com/octo/demo');
        fail('应当抛出');
      } on GitHubReadException catch (error) {
        expect(error.statusCode, 401);
        expect(error.message, contains('401'));
        expect(error.message, contains('GitHub 访问令牌'));
        expect(error.message, isNot(contains(token)));
      }
      expect(api.requests.single.headers['authorization'], 'Bearer $token');
      reader.dispose();
    });

    test('403 限流：读 x-ratelimit-remaining=0 并提示可配置只读 PAT', () async {
      final reset = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
      final api = _Api(
        (request) async => _json(
          <String, Object?>{'message': 'API rate limit exceeded'},
          status: 403,
          headers: <String, String>{
            'x-ratelimit-remaining': '0',
            'x-ratelimit-reset': '$reset',
          },
        ),
      );
      final reader = api.reader();
      await expectLater(
        reader.read(url: 'https://github.com/octo/demo'),
        throwsA(
          isA<GitHubReadException>()
              .having((e) => e.statusCode, 'statusCode', 403)
              .having((e) => e.message, 'message', contains('限流'))
              .having((e) => e.message, 'message', contains('GitHub 访问令牌')),
        ),
      );
      reader.dispose();
    });

    test('仓库存在但路径 404：提示具体 repo/ref/path', () async {
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();
      await expectLater(
        reader.read(url: 'https://github.com/octo/demo/blob/main/no/such.md'),
        throwsA(
          isA<GitHubReadException>().having(
            (e) => e.message,
            'message',
            allOf(contains('octo/demo@main:no/such.md'), contains('不存在')),
          ),
        ),
      );
      reader.dispose();
    });

    test('dispose 后拒绝继续读取', () async {
      final api = _Api((request) async => _json(_repo()));
      final reader = api.reader()..dispose();
      await expectLater(
        reader.read(url: 'https://github.com/octo/demo'),
        throwsA(isA<GitHubReadException>()),
      );
      expect(api.requests, isEmpty);
    });
  });
}
