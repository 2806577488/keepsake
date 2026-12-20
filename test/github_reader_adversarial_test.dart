// Adversarial (independent) tests for GitHubReader.
//
// These tests only use MockClient: no live network, no .secrets.
// Tests marked 回归（已修复） encode edge behaviour found during adversarial
// review; all are enabled and must stay green.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:keepsake/core/github/github_reader.dart';

const bool _runSuspectedBugs = true;

http.Response _json(
  Object? body, {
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

/// GitHub-like Contents metadata for a text file encoded as base64.
Map<String, Object?> _fileMeta(
  String text, {
  String path = 'docs/guide.md',
  int? size,
  String sha = 'sha-default',
  String encoding = 'base64',
}) => <String, Object?>{
  'type': 'file',
  'name': path.split('/').last,
  'path': path,
  'size': size ?? utf8.encode(text).length,
  'sha': sha,
  'encoding': encoding,
  'content': encoding == 'base64' ? base64Encode(utf8.encode(text)) : '',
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

/// Reads [text] through the canonical blob URL (default branch `main`) and
/// returns the JSON payload. The repo query is answered automatically.
Future<Map<String, Object?>> _readText(
  String text, {
  String path = 'docs/guide.md',
  String? url,
  int startLine = 1,
  int startColumn = 1,
  int lineCount = kGitHubToolDefaultLines,
}) async {
  final api = _Api((request) async {
    if (request.url.path == '/repos/octo/demo') return _json(_repo());
    return _json(_fileMeta(text, path: path));
  });
  final reader = api.reader();
  try {
    return (await reader.read(
      url: url ?? 'https://github.com/octo/demo/blob/main/$path',
      startLine: startLine,
      startColumn: startColumn,
      lineCount: lineCount,
    )).data;
  } finally {
    reader.dispose();
  }
}

/// Runs one read expected to fail and returns the typed error.
Future<GitHubReadException> _errorFor(
  Future<http.Response> Function(http.Request) handler, {
  String token = '',
  Duration timeout = const Duration(seconds: 5),
  String url = 'https://github.com/octo/demo',
}) async {
  final api = _Api(handler);
  final reader = api.reader(token: token, timeout: timeout);
  try {
    await reader.read(url: url);
    fail('expected GitHubReadException');
  } on GitHubReadException catch (error) {
    return error;
  } finally {
    reader.dispose();
  }
}

void main() {
  group('parseGitHubLink (adversarial)', () {
    test(
      'scheme/host case, port, userinfo, query and fragment are normalised',
      () {
        final link = parseGitHubLink(
          '  HTTPS://user:pass@GITHUB.COM:443/Octo/Demo/blob/main/README.md?plain=1#L3  ',
        )!;
        expect(link.owner, 'Octo');
        expect(link.repo, 'Demo');
        expect(link.kind, 'blob');
        expect(link.tail, <String>['main', 'README.md']);

        final noScheme = parseGitHubLink(
          'www.github.com/octo/demo/tree/main/lib',
        )!;
        expect(noScheme.owner, 'octo');
        expect(noScheme.repo, 'demo');
        expect(noScheme.kind, 'tree');
        expect(noScheme.tail, <String>['main', 'lib']);

        final withQuery = parseGitHubLink(
          'https://github.com/octo/demo?tab=readme-ov-file',
        )!;
        expect(withQuery.kind, 'repo');
        expect(withQuery.tail, isEmpty);
      },
    );

    test('percent-encoded path segments are decoded once; + stays plus', () {
      final link = parseGitHubLink(
        'https://github.com/octo/demo/blob/main/docs/a%20b/'
        '%E4%B8%AD%E6%96%87/%231%2B2+c%25.md',
      )!;
      expect(link.tail, <String>['main', 'docs', 'a b', '中文', '#1+2+c%.md']);
    });

    test(
      'raw forms: /raw/ marker, raw host, .git suffix, refs kept in tail',
      () {
        final rawMarker = parseGitHubLink(
          'https://github.com/octo/demo/raw/main/README.md',
        )!;
        expect(rawMarker.kind, 'raw');
        expect(rawMarker.tail, <String>['main', 'README.md']);

        final rawHost = parseGitHubLink(
          'https://raw.githubusercontent.com/octo/demo.git/refs/tags/v1.0/README.md',
        )!;
        expect(rawHost.owner, 'octo');
        expect(rawHost.repo, 'demo');
        expect(rawHost.kind, 'raw');
        expect(rawHost.tail, <String>['refs', 'tags', 'v1.0', 'README.md']);

        final refOnly = parseGitHubLink(
          'https://github.com/octo/demo/tree/v2.0',
        )!;
        expect(refOnly.kind, 'tree');
        expect(refOnly.tail, <String>['v2.0']);

        final encodedSlashRef = parseGitHubLink(
          'https://github.com/octo/demo/blob/refs%2Fheads%2Fmain/README.md',
        )!;
        expect(encodedSlashRef.tail, <String>['refs/heads/main', 'README.md']);
      },
    );

    test(
      'rejects non-repository, non-GitHub, non-http and empty repo names',
      () {
        expect(
          parseGitHubLink('https://github.com/octo/demo/archive/main.zip'),
          isNull,
        );
        expect(parseGitHubLink('https://github.com/octo/demo/pull/1'), isNull);
        expect(parseGitHubLink('https://gist.github.com/octo/abc'), isNull);
        expect(parseGitHubLink('ftp://github.com/octo/demo'), isNull);
        expect(parseGitHubLink('ssh://git@github.com/octo/demo'), isNull);
        expect(parseGitHubLink('https://github.com/octo/.git'), isNull);
        expect(parseGitHubLink('https://github.com/octo/demo/tree'), isNull);
        expect(parseGitHubLink('https://github.com/octo/demo/blob/'), isNull);
        expect(
          parseGitHubLink('https://raw.githubusercontent.com/octo/demo/main'),
          isNull,
        );
        expect(parseGitHubLink('   '), isNull);
      },
    );

    test(
      'containsGitHubLink: punctuation positives, spoofed hosts negative',
      () {
        expect(containsGitHubLink('见（https://github.com/octo/demo）'), isTrue);
        expect(
          containsGitHubLink(
            'raw: raw.githubusercontent.com/octo/demo/main/a.txt',
          ),
          isTrue,
        );
        expect(
          containsGitHubLink('https://api.github.com/repos/octo/demo'),
          isFalse,
        );
        expect(containsGitHubLink('https://github.com/'), isFalse);
        expect(
          containsGitHubLink('https://github.com.evil.com/octo/demo'),
          isFalse,
        );
        expect(
          containsGitHubLink(
            'https://raw.githubusercontent.com.evil.com/octo/demo',
          ),
          isFalse,
        );
        expect(containsGitHubLink('githubusercontent.com/octo/demo'), isFalse);
        expect(containsGitHubLink('xgithub.com/octo/demo'), isFalse);
      },
    );

    test(
      '回归（已修复）：containsGitHubLink must be case-insensitive like its regex',
      () {
        expect(containsGitHubLink('HTTPS://GITHUB.COM/octo/demo'), isTrue);
        expect(
          containsGitHubLink(
            'https://RAW.GITHUBUSERCONTENT.COM/octo/demo/main/a.txt',
          ),
          isTrue,
        );
      },
      skip: _runSuspectedBugs ? false : '回归（已修复）：the quick pre-check uses case-sensitive String.contains("github.com"/"githubusercontent.com") before the case-insensitive regex, so uppercase GitHub links are not detected (auto-enabling github_read can be skipped)',
    );

    test(
      '回归（已修复）：malformed percent-encoded UTF-8 is treated as an unrecognised link, not a raw FormatException',
      () async {
        const bad = 'https://github.com/octo/demo/blob/main/%E4%B8';
        expect(parseGitHubLink(bad), isNull);
        expect(
          parseGitHubLink(
            'https://raw.githubusercontent.com/octo/demo/main/%FF%FE.md',
          ),
          isNull,
        );
        final api = _Api((request) async => _json(_repo()));
        final reader = api.reader();
        try {
          await expectLater(
            reader.read(url: bad),
            throwsA(isA<GitHubReadException>()),
          );
          expect(api.requests, isEmpty);
        } finally {
          reader.dispose();
        }
      },
      skip: _runSuspectedBugs ? false : '回归（已修复）：parseGitHubLink accesses uri.pathSegments, which throws FormatException for %-escapes that are not valid UTF-8 (reader.read leaks it too)',
    );
  });

  group('URL / ref / path resolution', () {
    test('read accepts trimmed owner/repo and owner/repo.git input', () async {
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        if (request.url.path == '/repos/octo/demo/contents') {
          return _json(<Object?>[]);
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();
      final result = await reader.read(url: '  octo/demo.git  ');
      expect(result.data['kind'], 'directory');
      expect(result.data['repository'], 'octo/demo');
      expect(result.data['ref'], 'main');
      expect(api.requests[0].url.path, '/repos/octo/demo');
      expect(api.requests[1].url.path, '/repos/octo/demo/contents');
      expect(api.requests[1].url.queryParameters['ref'], 'main');
      reader.dispose();
    });

    test(
      'default branch and HEAD are used directly without matching-refs',
      () async {
        final refsSeen = <String>[];
        final pathsSeen = <String>[];
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') {
            return _json(_repo(defaultBranch: 'trunk'));
          }
          if (request.url.path.contains('/git/matching-refs')) {
            return _json(<String, Object?>{
              'message': 'unexpected',
            }, status: 500);
          }
          if (request.url.path.startsWith('/repos/octo/demo/contents')) {
            refsSeen.add(request.url.queryParameters['ref'] ?? '');
            pathsSeen.add(
              request.url.path.substring('/repos/octo/demo/contents'.length),
            );
            if (request.url.path == '/repos/octo/demo/contents/docs/a.md') {
              return _json(_fileMeta('x\n', path: 'docs/a.md'));
            }
            if (request.url.path == '/repos/octo/demo/contents/README.md') {
              return _json(_fileMeta('r\n', path: 'README.md'));
            }
            return _json(<Object?>[]);
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        final blob = await reader.read(
          url: 'https://github.com/octo/demo/blob/trunk/docs/a.md',
        );
        expect(blob.data['ref'], 'trunk');
        expect(blob.data['path'], 'docs/a.md');
        expect(blob.data['kind'], 'file');

        final head = await reader.read(
          url: 'https://raw.githubusercontent.com/octo/demo/HEAD/README.md',
        );
        expect(head.data['ref'], 'trunk');
        expect(head.data['path'], 'README.md');

        final tree = await reader.read(
          url: 'https://github.com/octo/demo/tree/trunk',
        );
        expect(tree.data['kind'], 'directory');
        expect(tree.data['path'], '');
        expect(tree.data['ref'], 'trunk');

        expect(refsSeen, <String>['trunk', 'trunk', 'trunk']);
        expect(pathsSeen, <String>['/docs/a.md', '/README.md', '']);
        expect(
          api.requests.where((r) => r.url.path.contains('matching-refs')),
          isEmpty,
        );
        reader.dispose();
      },
    );

    test(
      'refs/heads/HEAD resolves to the default branch without matching-refs',
      () async {
        final api = _Api((request) async {
          final p = request.url.path;
          if (p == '/repos/octo/demo') {
            return _json(_repo(defaultBranch: 'trunk'));
          }
          if (p == '/repos/octo/demo/contents/README.md' &&
              request.url.queryParameters['ref'] == 'trunk') {
            return _json(_fileMeta('via qualified HEAD\n', path: 'README.md'));
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        final data = (await reader.read(
          url: 'https://raw.githubusercontent.com/octo/demo/refs/heads/HEAD/README.md',
        )).data;
        expect(data['kind'], 'file');
        expect(data['ref'], 'trunk');
        expect(data['path'], 'README.md');
        expect('${data['content']}', contains('via qualified HEAD'));
        expect(
          api.requests.where((r) => r.url.path.contains('matching-refs')),
          isEmpty,
        );
        reader.dispose();
      },
    );

    test(
      'SHA-like first segments bypass matching-refs only for 7..40 hex chars',
      () async {
        final contentsRefs = <String>[];
        final matchingRefs = <String>[];
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          if (request.url.path.startsWith(
            '/repos/octo/demo/git/matching-refs/',
          )) {
            matchingRefs.add(request.url.path);
            return _json(<Object?>[]);
          }
          if (request.url.path == '/repos/octo/demo/contents/README.md') {
            contentsRefs.add(request.url.queryParameters['ref'] ?? '');
            return _json(_fileMeta('sha file\n', path: 'README.md'));
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        final upperSha = 'ABCDEF0123456789ABCDEF0123456789ABCDEF01';
        for (final sha in <String>['abc1234', 'a' * 40, upperSha]) {
          final r = await reader.read(
            url: 'https://github.com/octo/demo/blob/$sha/README.md',
          );
          expect(r.data['ref'], sha);
          expect(r.data['path'], 'README.md');
          expect(r.data['kind'], 'file');
        }
        expect(contentsRefs, <String>['abc1234', 'a' * 40, upperSha]);
        expect(matchingRefs, isEmpty);

        // 6 hex chars and 41 hex chars are not SHAs: matching-refs is consulted
        // and the first segment is still used as the fallback ref.
        for (final name in <String>['abc123', 'b' * 41]) {
          final r = await reader.read(
            url: 'https://github.com/octo/demo/blob/$name/README.md',
          );
          expect(r.data['ref'], name);
          expect(r.data['path'], 'README.md');
        }
        expect(matchingRefs, <String>[
          '/repos/octo/demo/git/matching-refs/heads/abc123',
          '/repos/octo/demo/git/matching-refs/tags/abc123',
          '/repos/octo/demo/git/matching-refs/heads/${'b' * 41}',
          '/repos/octo/demo/git/matching-refs/tags/${'b' * 41}',
        ]);
        reader.dispose();
      },
    );

    test('slashed branch resolves via matching-refs; tag-only ref falls back to tags', () async {
      final api = _Api((request) async {
        final p = request.url.path;
        if (p == '/repos/octo/demo') return _json(_repo());
        if (p == '/repos/octo/demo/git/matching-refs/heads/release') {
          return _json(<Object?>[
            <String, Object?>{'ref': 'refs/heads/release/2026/01'},
          ]);
        }
        if (p == '/repos/octo/demo/git/matching-refs/tags/release') {
          return _json(<Object?>[]);
        }
        if (p == '/repos/octo/demo/git/matching-refs/heads/v2.0') {
          return _json(<Object?>[]);
        }
        if (p == '/repos/octo/demo/git/matching-refs/tags/v2.0') {
          return _json(<Object?>[
            <String, Object?>{'ref': 'refs/tags/v2.0'},
          ]);
        }
        if (p == '/repos/octo/demo/contents/README.md' &&
            request.url.queryParameters['ref'] == 'release/2026/01') {
          return _json(_fileMeta('branch\n', path: 'README.md'));
        }
        if (p == '/repos/octo/demo/contents/README.md' &&
            request.url.queryParameters['ref'] == 'v2.0') {
          return _json(_fileMeta('tag\n', path: 'README.md'));
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();
      final branch = await reader.read(
        url: 'https://github.com/octo/demo/blob/release/2026/01/README.md',
      );
      expect(branch.data['ref'], 'release/2026/01');
      expect(branch.data['path'], 'README.md');
      expect('${branch.data['content']}', contains('branch'));

      final tag = await reader.read(
        url: 'https://github.com/octo/demo/blob/v2.0/README.md',
      );
      expect(tag.data['ref'], 'v2.0');
      expect(tag.data['path'], 'README.md');
      expect('${tag.data['content']}', contains('tag'));
      reader.dispose();
    });

    test(
      'refs/heads and refs/tags qualifiers query only their own namespace',
      () async {
        final queries = <String>[];
        final contentsRefs = <String>[];
        final api = _Api((request) async {
          final p = request.url.path;
          if (p == '/repos/octo/demo') return _json(_repo());
          if (p.startsWith('/repos/octo/demo/git/matching-refs/')) {
            queries.add(
              p.substring('/repos/octo/demo/git/matching-refs/'.length),
            );
            if (p.endsWith('/heads/release')) {
              return _json(<Object?>[
                <String, Object?>{'ref': 'refs/heads/release/1.0'},
              ]);
            }
            if (p.endsWith('/tags/v1.0')) {
              return _json(<Object?>[
                <String, Object?>{'ref': 'refs/tags/v1.0'},
              ]);
            }
            return _json(<String, Object?>{
              'message': 'unexpected namespace',
            }, status: 500);
          }
          if (p == '/repos/octo/demo/contents/README.md') {
            contentsRefs.add(request.url.queryParameters['ref'] ?? '');
            return _json(_fileMeta('qualified\n', path: 'README.md'));
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        final heads = await reader.read(
          url: 'https://github.com/octo/demo/blob/refs/heads/release/1.0/README.md',
        );
        expect(heads.data['ref'], 'refs/heads/release/1.0');
        expect(heads.data['path'], 'README.md');
        expect(heads.data['kind'], 'file');

        final tags = await reader.read(
          url: 'https://raw.githubusercontent.com/octo/demo/refs/tags/v1.0/README.md',
        );
        expect(tags.data['ref'], 'refs/tags/v1.0');
        expect(tags.data['path'], 'README.md');
        expect(tags.data['kind'], 'file');

        expect(queries, <String>['heads/release', 'tags/v1.0']);
        expect(contentsRefs, <String>[
          'refs/heads/release/1.0',
          'refs/tags/v1.0',
        ]);
        reader.dispose();
      },
    );

    test(
      'unknown refs/heads ref fails fast without a contents request',
      () async {
        var contentsCalls = 0;
        final api = _Api((request) async {
          final p = request.url.path;
          if (p == '/repos/octo/demo') return _json(_repo());
          if (p == '/repos/octo/demo/git/matching-refs/heads/nope') {
            return _json(<Object?>[]);
          }
          if (p.startsWith('/repos/octo/demo/contents')) contentsCalls++;
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        await expectLater(
          reader.read(
            url: 'https://raw.githubusercontent.com/octo/demo/refs/heads/nope/README.md',
          ),
          throwsA(
            isA<GitHubReadException>()
                .having((e) => e.statusCode, 'statusCode', isNull)
                .having(
                  (e) => e.message,
                  'message',
                  allOf(
                    contains('无法在 octo/demo 找到'),
                    contains('refs/heads/nope'),
                  ),
                ),
          ),
        );
        expect(contentsCalls, 0);
        expect(
          api.requests.where((r) => r.url.path.contains('/tags/')),
          isEmpty,
        );
        reader.dispose();
      },
    );

    test(
      'matching refs are tried longest first, falling back on 404',
      () async {
        final refsRequested = <String>[];
        final api = _Api((request) async {
          final p = request.url.path;
          if (p == '/repos/octo/demo') return _json(_repo());
          if (p == '/repos/octo/demo/git/matching-refs/heads/feature') {
            return _json(<Object?>[
              <String, Object?>{'ref': 'refs/heads/feature'},
              <String, Object?>{'ref': 'refs/heads/feature/foo'},
              <String, Object?>{'ref': 'refs/heads/feature/foo/bar'},
            ]);
          }
          if (p == '/repos/octo/demo/git/matching-refs/tags/feature') {
            return _json(<Object?>[]);
          }
          if (p.startsWith('/repos/octo/demo/contents/')) {
            refsRequested.add(request.url.queryParameters['ref'] ?? '');
            if (request.url.queryParameters['ref'] == 'feature' &&
                p == '/repos/octo/demo/contents/foo/bar/README.md') {
              return _json(_fileMeta('shortest\n', path: 'foo/bar/README.md'));
            }
            return _json(<String, Object?>{
              'message': 'Not Found',
            }, status: 404);
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        final result = await reader.read(
          url: 'https://github.com/octo/demo/blob/feature/foo/bar/README.md',
        );
        expect(refsRequested, <String>[
          'feature/foo/bar',
          'feature/foo',
          'feature',
        ]);
        expect(result.data['ref'], 'feature');
        expect(result.data['path'], 'foo/bar/README.md');
        expect('${result.data['content']}', contains('shortest'));
        reader.dispose();
      },
    );

    test(
      'when every ref candidate 404s, the error names the shortest candidate',
      () async {
        final api = _Api((request) async {
          final p = request.url.path;
          if (p == '/repos/octo/demo') return _json(_repo());
          if (p == '/repos/octo/demo/git/matching-refs/heads/feature') {
            return _json(<Object?>[
              <String, Object?>{'ref': 'refs/heads/feature'},
              <String, Object?>{'ref': 'refs/heads/feature/foo'},
            ]);
          }
          if (p == '/repos/octo/demo/git/matching-refs/tags/feature') {
            return _json(<Object?>[]);
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        await expectLater(
          reader.read(
            url: 'https://github.com/octo/demo/blob/feature/foo/README.md',
          ),
          throwsA(
            isA<GitHubReadException>()
                .having((e) => e.statusCode, 'statusCode', 404)
                .having(
                  (e) => e.message,
                  'message',
                  contains('octo/demo@feature:foo/README.md 不存在'),
                ),
          ),
        );
        reader.dispose();
      },
    );

    test('non-404 error on the longest candidate rethrows without trying shorter refs', () async {
      final refsRequested = <String>[];
      final api = _Api((request) async {
        final p = request.url.path;
        if (p == '/repos/octo/demo') return _json(_repo());
        if (p == '/repos/octo/demo/git/matching-refs/heads/feature') {
          return _json(<Object?>[
            <String, Object?>{'ref': 'refs/heads/feature'},
            <String, Object?>{'ref': 'refs/heads/feature/foo'},
          ]);
        }
        if (p == '/repos/octo/demo/git/matching-refs/tags/feature') {
          return _json(<Object?>[]);
        }
        if (p.startsWith('/repos/octo/demo/contents/')) {
          refsRequested.add(request.url.queryParameters['ref'] ?? '');
          if (request.url.queryParameters['ref'] == 'feature') {
            return _json(
              _fileMeta('should not be read\n', path: 'foo/README.md'),
            );
          }
          return _json(<String, Object?>{'message': 'boom'}, status: 500);
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();
      await expectLater(
        reader.read(
          url: 'https://github.com/octo/demo/blob/feature/foo/README.md',
        ),
        throwsA(
          isA<GitHubReadException>()
              .having((e) => e.statusCode, 'statusCode', 500)
              .having(
                (e) => e.message,
                'message',
                contains('GitHub 返回 HTTP 500：boom'),
              ),
        ),
      );
      expect(refsRequested, <String>['feature/foo']);
      reader.dispose();
    });

    test(
      'malformed 200 matching-refs bodies fall back to first segment as ref',
      () async {
        for (final response in <http.Response>[
          http.Response(
            'not json',
            200,
            headers: const <String, String>{'content-type': 'application/json'},
          ),
          _json(<String, Object?>{'message': 'not a list'}),
        ]) {
          final matchingCalls = <String>[];
          final api = _Api((request) async {
            final p = request.url.path;
            if (p == '/repos/octo/demo') return _json(_repo());
            if (p.startsWith('/repos/octo/demo/git/matching-refs/')) {
              matchingCalls.add(p);
              return response;
            }
            if (p == '/repos/octo/demo/contents/1.0/README.md' &&
                request.url.queryParameters['ref'] == 'release') {
              return _json(_fileMeta('fallback\n', path: '1.0/README.md'));
            }
            return _json(<String, Object?>{
              'message': 'Not Found',
            }, status: 404);
          });
          final reader = api.reader();
          final result = await reader.read(
            url: 'https://github.com/octo/demo/blob/release/1.0/README.md',
          );
          expect(result.data['ref'], 'release');
          expect(result.data['path'], '1.0/README.md');
          expect('${result.data['content']}', contains('fallback'));
          expect(matchingCalls, <String>[
            '/repos/octo/demo/git/matching-refs/heads/release',
            '/repos/octo/demo/git/matching-refs/tags/release',
          ]);
          reader.dispose();
        }
      },
    );

    test(
      'matching-refs parsing ignores malformed entries and other namespaces',
      () async {
        final api = _Api((request) async {
          final p = request.url.path;
          if (p == '/repos/octo/demo') return _json(_repo());
          if (p == '/repos/octo/demo/git/matching-refs/heads/v1') {
            return _json(<Object?>[]);
          }
          if (p == '/repos/octo/demo/git/matching-refs/tags/v1') {
            return _json(<Object?>[
              null,
              'junk',
              7,
              <String, Object?>{},
              <String, Object?>{'ref': 'refs/heads/v1'},
              <String, Object?>{'ref': 'refs/tags/v2'},
              <String, Object?>{'ref': 'refs/tags/v1'},
              <String, Object?>{'ref': 123},
            ]);
          }
          if (p == '/repos/octo/demo/contents/README.md' &&
              request.url.queryParameters['ref'] == 'v1') {
            return _json(_fileMeta('tag v1\n', path: 'README.md'));
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        final result = await reader.read(
          url: 'https://github.com/octo/demo/blob/v1/README.md',
        );
        expect(result.data['ref'], 'v1');
        expect(result.data['path'], 'README.md');
        expect('${result.data['content']}', contains('tag v1'));
        reader.dispose();
      },
    );

    test('explicit path/ref override URL and are trimmed/normalized; path-only keeps URL ref', () async {
      final seen = <String>[];
      final api = _Api((request) async {
        final p = request.url.path;
        if (p == '/repos/octo/demo') return _json(_repo(defaultBranch: 'main'));
        if (p == '/repos/octo/demo/git/matching-refs/heads/dev') {
          return _json(<Object?>[
            <String, Object?>{'ref': 'refs/heads/dev'},
          ]);
        }
        if (p == '/repos/octo/demo/git/matching-refs/tags/dev') {
          return _json(<Object?>[]);
        }
        if (p == '/repos/octo/demo/contents/lib/a.dart' &&
            request.url.queryParameters['ref'] == 'dev') {
          seen.add('dev:$p');
          return _json(_fileMeta('void main() {}\n', path: 'lib/a.dart'));
        }
        if (p == '/repos/octo/demo/contents' &&
            request.url.queryParameters['ref'] == 'dev') {
          seen.add('dev:root');
          return _json(<Object?>[]);
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();

      final a = await reader.read(
        url: 'https://github.com/octo/demo/blob/dev/old/path.md',
        path: '  /lib//./a.dart  ',
      );
      expect(a.data['ref'], 'dev');
      expect(a.data['path'], 'lib/a.dart');
      expect(a.data['kind'], 'file');

      final b = await reader.read(
        url: 'https://github.com/octo/demo/blob/main/lib/a.dart',
        ref: '  dev  ',
      );
      expect(b.data['ref'], 'dev');
      expect(b.data['path'], 'lib/a.dart');
      expect(b.data['kind'], 'file');

      final c = await reader.read(url: 'octo/demo', ref: 'dev');
      expect(c.data['kind'], 'directory');
      expect(c.data['ref'], 'dev');
      expect(c.data['path'], '');

      expect(seen, <String>[
        'dev:/repos/octo/demo/contents/lib/a.dart',
        'dev:root',
      ]);
      reader.dispose();
    });

    test(
      'explicit path with .. segments is rejected before any contents request',
      () async {
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          return _json(
            _fileMeta('should not be reached\n', path: 'secret.txt'),
          );
        });
        final reader = api.reader();
        for (final bad in <String>[
          '../secret.txt',
          'lib/../secret.txt',
          'lib/..',
          '..',
        ]) {
          await expectLater(
            reader.read(url: 'https://github.com/octo/demo', path: bad),
            throwsA(
              isA<GitHubReadException>().having(
                (e) => e.message,
                'message',
                contains('..'),
              ),
            ),
            reason: bad,
          );
        }
        expect(
          api.requests.where((r) => r.url.path.contains('/contents')),
          isEmpty,
        );
        expect(
          api.requests,
          hasLength(1),
        ); // repo metadata, cached after first read
        reader.dispose();
      },
    );

    test(
      '回归（已修复）：explicit ref+path overrides must not resolve (or fail on) the URL tail',
      () async {
        final api = _Api((request) async {
          final p = request.url.path;
          if (p == '/repos/octo/demo') return _json(_repo());
          if (p == '/repos/octo/demo/git/matching-refs/heads/nope') {
            return _json(<Object?>[]);
          }
          if (p == '/repos/octo/demo/git/matching-refs/tags/nope') {
            return _json(<Object?>[]);
          }
          if (p == '/repos/octo/demo/contents/lib/new.dart' &&
              request.url.queryParameters['ref'] == 'release') {
            return _json(_fileMeta('void main() {}\n', path: 'lib/new.dart'));
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        try {
          final result = await reader.read(
            url: 'https://github.com/octo/demo/blob/refs/heads/nope/old.md',
            ref: 'release',
            path: 'lib/new.dart',
          );
          expect(result.data['ref'], 'release');
          expect(result.data['path'], 'lib/new.dart');
          expect(result.data['kind'], 'file');
          expect(
            api.requests.any((r) => r.url.path.contains('matching-refs')),
            isFalse,
            reason: 'explicit ref+path make the URL tail irrelevant',
          );
        } finally {
          reader.dispose();
        }
      },
      skip: _runSuspectedBugs ? false : '回归（已修复）：read() always calls _resolveTargets(link).first even when explicit ref AND path are supplied; a qualified URL tail that fails to resolve throws before applying overrides (and non-qualified tails make pointless matching-refs calls)',
    );

    test(
      '回归（已修复）：a hex-looking first segment must not hide a longer branch ref',
      () async {
        final refsSeen = <String>[];
        final api = _Api((request) async {
          final p = request.url.path;
          if (p == '/repos/octo/demo') return _json(_repo());
          if (p == '/repos/octo/demo/git/matching-refs/heads/deadbeef') {
            return _json(<Object?>[
              <String, Object?>{'ref': 'refs/heads/deadbeef/feature'},
            ]);
          }
          if (p == '/repos/octo/demo/git/matching-refs/tags/deadbeef') {
            return _json(<Object?>[]);
          }
          if (p.startsWith('/repos/octo/demo/contents/')) {
            refsSeen.add(request.url.queryParameters['ref'] ?? '');
            if (p == '/repos/octo/demo/contents/README.md' &&
                request.url.queryParameters['ref'] == 'deadbeef/feature') {
              return _json(
                _fileMeta('from hex-prefixed branch\n', path: 'README.md'),
              );
            }
            return _json(<String, Object?>{
              'message': 'Not Found',
            }, status: 404);
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        try {
          final result = await reader.read(
            url: 'https://github.com/octo/demo/blob/deadbeef/feature/README.md',
          );
          expect(result.data['ref'], 'deadbeef/feature');
          expect(result.data['path'], 'README.md');
          expect(
            '${result.data['content']}',
            contains('from hex-prefixed branch'),
          );
          expect(refsSeen, <String>['deadbeef/feature']);
        } finally {
          reader.dispose();
        }
      },
      skip: _runSuspectedBugs ? false : '回归（已修复）：_looksLikeSha() short-circuit in _resolveTargets treats the first segment of branch names like deadbeef/feature (or cafe1234/fix) as a commit SHA, never consults matching-refs, and returns a 404 for a valid branch',
    );

    test(
      '回归（已修复）：a branch extending the default branch name is shadowed by the default-branch shortcut',
      () async {
        final api = _Api((request) async {
          final p = request.url.path;
          if (p == '/repos/octo/demo') {
            return _json(_repo(defaultBranch: 'main'));
          }
          if (p == '/repos/octo/demo/git/matching-refs/heads/main') {
            return _json(<Object?>[
              <String, Object?>{'ref': 'refs/heads/main'},
              <String, Object?>{'ref': 'refs/heads/main/feature'},
            ]);
          }
          if (p == '/repos/octo/demo/git/matching-refs/tags/main') {
            return _json(<Object?>[]);
          }
          if (p == '/repos/octo/demo/contents/README.md' &&
              request.url.queryParameters['ref'] == 'main/feature') {
            return _json(
              _fileMeta('from main-prefixed branch\n', path: 'README.md'),
            );
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        try {
          final result = await reader.read(
            url: 'https://github.com/octo/demo/blob/main/feature/README.md',
          );
          expect(result.data['ref'], 'main/feature');
          expect(result.data['path'], 'README.md');
          expect(
            '${result.data['content']}',
            contains('from main-prefixed branch'),
          );
        } finally {
          reader.dispose();
        }
      },
      skip: _runSuspectedBugs ? false : '回归（已修复）：_resolveTargets short-circuits when first == defaultBranch, so branch main/feature is unreachable via /blob/main/feature/README.md when default branch main exists (longest-ref matching is skipped)',
    );

    test(
      '回归（已修复）：refs/heads/<name> and refs/tags/<name> must stay distinguishable in the contents request',
      () async {
        final refQueries = <String>[];
        final api = _Api((request) async {
          final p = request.url.path;
          if (p == '/repos/octo/demo') return _json(_repo());
          if (p == '/repos/octo/demo/git/matching-refs/heads/v1') {
            return _json(<Object?>[
              <String, Object?>{'ref': 'refs/heads/v1'},
            ]);
          }
          if (p == '/repos/octo/demo/git/matching-refs/tags/v1') {
            return _json(<Object?>[
              <String, Object?>{'ref': 'refs/tags/v1'},
            ]);
          }
          if (p == '/repos/octo/demo/contents/README.md') {
            final ref = request.url.queryParameters['ref'] ?? '';
            refQueries.add(ref);
            if (ref == 'refs/heads/v1') {
              return _json(_fileMeta('branch body\n', path: 'README.md'));
            }
            if (ref == 'refs/tags/v1') {
              return _json(_fileMeta('tag body\n', path: 'README.md'));
            }
            // An unqualified ambiguous name cannot say which one was wanted.
            return _json(<String, Object?>{
              'message': 'Not Found',
            }, status: 404);
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        try {
          final branch = await reader.read(
            url: 'https://raw.githubusercontent.com/octo/demo/refs/heads/v1/README.md',
          );
          final tag = await reader.read(
            url: 'https://raw.githubusercontent.com/octo/demo/refs/tags/v1/README.md',
          );
          expect('${branch.data['content']}', contains('branch body'));
          expect('${tag.data['content']}', contains('tag body'));
          expect(refQueries.toSet(), hasLength(2));
        } finally {
          reader.dispose();
        }
      },
      skip: _runSuspectedBugs ? false : '回归（已修复）：_resolveTargets strips the refs/heads|tags namespace and _readAt only sends the short ref, so a branch and tag sharing a name both resolve to ?ref=v1 and cannot be told apart',
    );
  });

  group('directory payloads', () {
    test(
      'empty array is an empty, non-truncated listing with an explicit notice',
      () async {
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          if (request.url.path == '/repos/octo/demo/contents') {
            return _json(<Object?>[]);
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        final data = (await reader.read(url: 'https://github.com/octo/demo'))
            .data;
        expect(data['kind'], 'directory');
        expect(data['total_entries'], 0);
        expect(data['returned_entries'], 0);
        expect(data['truncated'], isFalse);
        expect(data['has_more'], isFalse);
        expect(data['next_start_line'], isNull);
        expect(data['next_start_column'], isNull);
        expect(data['entries'], isEmpty);
        expect(data['notice'], '目录为空');
        expect(data['repository'], 'octo/demo');
        expect(data['ref'], 'main');
        expect(data['path'], '');

        // A start_line past the end of an empty listing still reports it as empty.
        final past = (await reader.read(
          url: 'https://github.com/octo/demo',
          startLine: 5,
        )).data;
        expect(past['total_entries'], 0);
        expect(past['returned_entries'], 0);
        expect(past['has_more'], isFalse);
        expect(past['notice'], '目录为空');
        expect(
          api.requests,
          hasLength(2),
        ); // repo metadata + one cached Contents response
        reader.dispose();
      },
    );

    test(
      'malformed rows are dropped; optional fields are normalized',
      () async {
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          if (request.url.path == '/repos/octo/demo/contents/dir') {
            return _json(<Object?>[
              null,
              'junk',
              7,
              <String, Object?>{'name': 'only-name'},
              <String, Object?>{'path': 'only/path', 'type': 'dir'},
              <String, Object?>{
                'name': 'f.txt',
                'path': 'dir/f.txt',
                'type': 'file',
                'size': '12',
              },
              <String, Object?>{
                'name': 'g.bin',
                'path': 'dir/g.bin',
                'type': 'file',
                'size': 3.9,
              },
              <String, Object?>{
                'name': 'zero',
                'path': 'dir/zero',
                'type': 'file',
                'size': 0,
              },
              <String, Object?>{
                'name': 'missing-type',
                'path': 'dir/missing-type',
              },
            ]);
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        final data = (await reader.read(
          url: 'https://github.com/octo/demo/tree/main/dir',
        )).data;
        final entries = (data['entries'] as List).cast<Map<String, Object?>>();
        expect(data['total_entries'], 6);
        expect(entries, hasLength(6));
        expect(entries[0], <String, Object?>{
          'name': 'only-name',
          'path': '',
          'type': '',
        });
        expect(entries[1], <String, Object?>{
          'name': '',
          'path': 'only/path',
          'type': 'dir',
        });
        expect(entries[2], <String, Object?>{
          'name': 'f.txt',
          'path': 'dir/f.txt',
          'type': 'file',
        });
        expect(entries[3], <String, Object?>{
          'name': 'g.bin',
          'path': 'dir/g.bin',
          'type': 'file',
          'size_bytes': 3,
        });
        expect(entries[4], <String, Object?>{
          'name': 'zero',
          'path': 'dir/zero',
          'type': 'file',
          'size_bytes': 0,
        });
        expect(entries[5], <String, Object?>{
          'name': 'missing-type',
          'path': 'dir/missing-type',
          'type': '',
        });
        expect(data['path'], 'dir');
        reader.dispose();
      },
    );

    test('directory page boundary: 200 entries fit one page, 201 need a second page', () async {
      for (final count in <int>[200, 201]) {
        final raw = List<Object?>.generate(
          count,
          (i) => <String, Object?>{
            'name': 'f$i',
            'path': 'dir/f$i',
            'type': 'file',
            'size': i,
          },
        );
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          return _json(raw);
        });
        final reader = api.reader();
        const url = 'https://github.com/octo/demo/tree/main/dir';
        final data = (await reader.read(url: url)).data;
        expect(data['total_entries'], count, reason: 'count=$count');
        expect(data['returned_entries'], 200, reason: 'count=$count');
        expect(data['start_entry'], 1, reason: 'count=$count');
        expect(data['end_entry'], 200, reason: 'count=$count');
        expect(data['truncated'], count > 200, reason: 'count=$count');
        expect(data['has_more'], count > 200, reason: 'count=$count');
        final entries = data['entries'] as List;
        expect(entries, hasLength(200), reason: 'count=$count');
        expect((entries.last as Map)['name'], 'f199', reason: 'count=$count');
        if (count > 200) {
          expect(data['next_start_line'], 201, reason: 'count=$count');
          expect(data['next_start_column'], 1, reason: 'count=$count');
          expect(
            data['notice'],
            allOf(
              contains('目录还有条目'),
              contains('start_line=201'),
              contains('line_count=200'),
            ),
            reason: 'count=$count',
          );
          final second = (await reader.read(url: url, startLine: 201)).data;
          expect(second['total_entries'], count);
          expect(second['start_entry'], 201);
          expect(second['end_entry'], count);
          expect(second['returned_entries'], 1);
          expect(second['truncated'], isFalse);
          expect(second['has_more'], isFalse);
          expect(second['next_start_line'], isNull);
          expect(second['next_start_column'], isNull);
          expect((second['entries'] as List).single, <String, Object?>{
            'name': 'f200',
            'path': 'dir/f200',
            'type': 'file',
            'size_bytes': 200,
          });
          expect(second.containsKey('notice'), isFalse);
          expect(
            api.requests.where((r) => r.url.path.contains('/contents')),
            hasLength(
              1,
            ), // the second page comes from the cached Contents response
          );
        } else {
          expect(data['next_start_line'], isNull, reason: 'count=$count');
          expect(data['next_start_column'], isNull, reason: 'count=$count');
          expect(data.containsKey('notice'), isFalse, reason: 'count=$count');
        }
        reader.dispose();
      }
    });

    test('directory pagination: walking cursors with a small line_count lists every entry once', () async {
      final raw = List<Object?>.generate(
        23,
        (i) => <String, Object?>{
          'name': 'e$i',
          'path': 'dir/e$i',
          'type': 'file',
          'size': i,
        },
      );
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        return _json(raw);
      });
      final reader = api.reader();
      const url = 'https://github.com/octo/demo/tree/main/dir';
      final seen = <String>[];
      var startLine = 1;
      var guard = 0;
      while (true) {
        guard++;
        expect(guard, lessThan(20));
        final data = (await reader.read(
          url: url,
          startLine: startLine,
          lineCount: 5,
        )).data;
        expect(data['kind'], 'directory');
        expect(data['total_entries'], 23);
        final entries = (data['entries'] as List).cast<Map<String, Object?>>();
        for (final entry in entries) {
          seen.add(entry['name'] as String);
        }
        final endEntry = data['end_entry'] as int;
        expect(data['returned_entries'], entries.length);
        expect(data['start_entry'], startLine);
        expect(endEntry, startLine + entries.length - 1);
        if (data['has_more'] == true) {
          expect(data['truncated'], isTrue);
          expect(data['next_start_line'], endEntry + 1);
          expect(data['next_start_column'], 1);
          expect('${data['notice']}', contains('start_line=${endEntry + 1}'));
          expect('${data['notice']}', contains('line_count=5'));
          startLine = data['next_start_line'] as int;
        } else {
          expect(data['truncated'], isFalse);
          expect(data['next_start_line'], isNull);
          expect(data['next_start_column'], isNull);
          expect(data.containsKey('notice'), isFalse);
          break;
        }
      }
      expect(seen, <String>[for (var i = 0; i < 23; i++) 'e$i']);
      expect(
        api.requests.where((r) => r.url.path.contains('/contents')),
        hasLength(1),
      );
      reader.dispose();
    });

    test('directory: start_line past the end, non-positive starts and oversized line_count', () async {
      final raw = List<Object?>.generate(
        5,
        (i) => <String, Object?>{
          'name': 'e$i',
          'path': 'dir/e$i',
          'type': 'file',
          'size': i,
        },
      );
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        return _json(raw);
      });
      final reader = api.reader();
      const url = 'https://github.com/octo/demo/tree/main/dir';

      final one = (await reader.read(url: url, lineCount: 0)).data;
      expect(one['start_entry'], 1);
      expect(one['end_entry'], 1);
      expect(one['returned_entries'], 1);
      expect(one['entries'], <Object?>[
        <String, Object?>{
          'name': 'e0',
          'path': 'dir/e0',
          'type': 'file',
          'size_bytes': 0,
        },
      ]);
      expect(one['has_more'], isTrue);
      expect(one['next_start_line'], 2);
      expect('${one['notice']}', contains('line_count=1'));

      final clampedStart = (await reader.read(
        url: url,
        startLine: 0,
        startColumn: 0,
        lineCount: -3,
      )).data;
      expect(clampedStart['start_entry'], 1);
      expect(clampedStart['end_entry'], 1);
      expect(clampedStart['returned_entries'], 1);
      expect(clampedStart['next_start_line'], 2);

      final negativeStart = (await reader.read(
        url: url,
        startLine: -10,
        lineCount: 2,
      )).data;
      expect(negativeStart['start_entry'], 1);
      expect(negativeStart['end_entry'], 2);
      expect(negativeStart['next_start_line'], 3);

      final all = (await reader.read(url: url, lineCount: 9999)).data;
      expect(all['returned_entries'], 5);
      expect(all['start_entry'], 1);
      expect(all['end_entry'], 5);
      expect(all['has_more'], isFalse);
      expect(all['truncated'], isFalse);
      expect(all['next_start_line'], isNull);

      final past = (await reader.read(url: url, startLine: 6)).data;
      expect(past['total_entries'], 5);
      expect(past['returned_entries'], 0);
      expect(past['entries'], isEmpty);
      expect(past['truncated'], isFalse);
      expect(past['has_more'], isFalse);
      expect(past['next_start_line'], isNull);
      expect(past['next_start_column'], isNull);
      expect(past['notice'], 'start_line=6 超出目录总条目数 5');
      expect(
        api.requests.where((r) => r.url.path.contains('/contents')),
        hasLength(1),
      );
      reader.dispose();
    });

    test(
      'a contents array is always a directory, even from a /blob/ URL',
      () async {
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          if (request.url.path == '/repos/octo/demo/contents/lib') {
            return _json(<Object?>[
              <String, Object?>{
                'name': 'a.dart',
                'path': 'lib/a.dart',
                'type': 'file',
                'size': 1,
              },
            ]);
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        final data = (await reader.read(
          url: 'https://github.com/octo/demo/blob/main/lib',
        )).data;
        expect(data['kind'], 'directory');
        expect(data['path'], 'lib');
        expect(data['ref'], 'main');
        expect(data['entries'], <Object?>[
          <String, Object?>{
            'name': 'a.dart',
            'path': 'lib/a.dart',
            'type': 'file',
            'size_bytes': 1,
          },
        ]);
        reader.dispose();
      },
    );
  });

  group('file metadata shapes', () {
    test(
      'symlink and submodule return non_text without fetching blobs',
      () async {
        final contents = <String, Map<String, Object?>>{
          'link': <String, Object?>{
            'type': 'symlink',
            'name': 'link',
            'path': 'link',
            'size': 11,
            'sha': 'link-sha',
            'target': 'README.md',
          },
          'sub': <String, Object?>{
            'type': 'submodule',
            'name': 'sub',
            'path': 'sub',
            'sha': 'sub-sha',
            'submodule_git_url': 'https://github.com/octo/other.git',
          },
        };
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          for (final entry in contents.entries) {
            if (request.url.path == '/repos/octo/demo/contents/${entry.key}') {
              return _json(entry.value);
            }
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        final link = (await reader.read(
          url: 'https://github.com/octo/demo/blob/main/link',
        )).data;
        expect(link['ok'], isTrue);
        expect(link['kind'], 'non_text');
        expect(link['type'], 'symlink');
        expect(link['path'], 'link');
        expect(link['size_bytes'], 11);
        expect('${link['message']}', contains('symlink'));

        final sub = (await reader.read(
          url: 'https://github.com/octo/demo/blob/main/sub',
        )).data;
        expect(sub['ok'], isTrue);
        expect(sub['kind'], 'non_text');
        expect(sub['type'], 'submodule');
        expect(sub.containsKey('size_bytes'), isFalse);
        expect('${sub['message']}', contains('submodule'));

        expect(
          api.requests.any((r) => r.url.path.contains('/git/blobs/')),
          isFalse,
        );
        expect(
          api.requests,
          hasLength(3),
        ); // repo metadata cached: repo + 2 contents
        reader.dispose();
      },
    );

    test(
      'missing type defaults to file; missing size uses decoded byte length',
      () async {
        const text = 'hello\n';
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          if (request.url.path == '/repos/octo/demo/contents/a.txt') {
            return _json(<String, Object?>{
              'name': 'a.txt',
              'path': 'a.txt',
              'sha': 'x',
              'encoding': 'base64',
              'content': base64Encode(utf8.encode(text)),
            });
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        final data = (await reader.read(
          url: 'https://github.com/octo/demo/blob/main/a.txt',
        )).data;
        expect(data['kind'], 'file');
        expect(data['size_bytes'], utf8.encode(text).length);
        expect(data['total_lines'], 1);
        expect(data['content'], '   1| hello');
        reader.dispose();
      },
    );

    test('missing encoding with no content falls back to the Git blob and uses its bytes', () async {
      const body = 'from blob\nsecond\n';
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        if (request.url.path == '/repos/octo/demo/contents/big.txt') {
          return _json(<String, Object?>{
            'type': 'file',
            'name': 'big.txt',
            'path': 'big.txt',
            'size': 2000000,
            'sha': 'blob-missing-encoding',
          });
        }
        if (request.url.path ==
            '/repos/octo/demo/git/blobs/blob-missing-encoding') {
          return http.Response.bytes(utf8.encode(body), 200);
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();
      final data = (await reader.read(
        url: 'https://github.com/octo/demo/blob/main/big.txt',
      )).data;
      expect(data['kind'], 'file');
      expect(data['total_lines'], 2);
      expect(data['content'], '   1| from blob\n   2| second');
      expect(data['size_bytes'], utf8.encode(body).length);
      expect(data['returned_chars'], '   1| from blob\n   2| second'.length);
      expect(
        api.requests.last.url.path,
        '/repos/octo/demo/git/blobs/blob-missing-encoding',
      );
      expect(
        api.requests.last.headers['accept'],
        'application/vnd.github.raw+json',
      );
      reader.dispose();
    });

    test(
      'base64 content tolerates arbitrary whitespace between characters',
      () async {
        const text = 'whitespace ok\n';
        final encoded = base64Encode(utf8.encode(text));
        final messy = encoded.split('').join(' \n\t');
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          return _json(<String, Object?>{
            'type': 'file',
            'name': 'a.txt',
            'path': 'a.txt',
            'size': utf8.encode(text).length,
            'sha': 'x',
            'encoding': 'base64',
            'content': messy,
          });
        });
        final reader = api.reader();
        final data = (await reader.read(
          url: 'https://github.com/octo/demo/blob/main/a.txt',
        )).data;
        expect(data['kind'], 'file');
        expect(data['content'], '   1| whitespace ok');
        expect(data['total_lines'], 1);
        reader.dispose();
      },
    );

    test('invalid base64 throws GitHubReadException without calling the blob endpoint', () async {
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        return _json(<String, Object?>{
          'type': 'file',
          'name': 'a.txt',
          'path': 'a.txt',
          'size': 4,
          'sha': 'sha-x',
          'encoding': 'base64',
          'content': '!!!not base64!!!',
        });
      });
      final reader = api.reader();
      await expectLater(
        reader.read(url: 'https://github.com/octo/demo/blob/main/a.txt'),
        throwsA(
          isA<GitHubReadException>()
              .having((e) => e.statusCode, 'statusCode', isNull)
              .having((e) => e.message, 'message', contains('base64')),
        ),
      );
      expect(api.requests, hasLength(2));
      reader.dispose();
    });

    test(
      'file without base64 content and without sha reports the missing sha',
      () async {
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          return _json(<String, Object?>{
            'type': 'file',
            'name': 'a.txt',
            'path': 'a.txt',
            'size': 10,
            'encoding': 'none',
            'content': '',
          });
        });
        final reader = api.reader();
        await expectLater(
          reader.read(url: 'https://github.com/octo/demo/blob/main/a.txt'),
          throwsA(
            isA<GitHubReadException>()
                .having((e) => e.statusCode, 'statusCode', isNull)
                .having((e) => e.message, 'message', contains('缺少 sha')),
          ),
        );
        expect(api.requests, hasLength(2));
        reader.dispose();
      },
    );

    test(
      'metadata size above kGitHubMaxFileBytes is rejected before download',
      () async {
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          return _json(<String, Object?>{
            'type': 'file',
            'name': 'huge.txt',
            'path': 'huge.txt',
            'size': kGitHubMaxFileBytes + 1,
            'sha': 'huge-sha',
            'encoding': 'none',
            'content': '',
          });
        });
        final reader = api.reader();
        await expectLater(
          reader.read(url: 'https://github.com/octo/demo/blob/main/huge.txt'),
          throwsA(
            isA<GitHubReadException>()
                .having((e) => e.statusCode, 'statusCode', isNull)
                .having(
                  (e) => e.message,
                  'message',
                  allOf(
                    contains('huge.txt'),
                    contains('8.0 MiB'),
                    contains('超过'),
                  ),
                ),
          ),
        );
        expect(api.requests, hasLength(2));
        reader.dispose();
      },
    );

    test('contents 200 with invalid JSON or non-object/non-array JSON is reported clearly', () async {
      final cases = <http.Response>[
        http.Response(
          '{not json',
          200,
          headers: const <String, String>{
            'content-type': 'application/json; charset=utf-8',
          },
        ),
        _json('just a string'),
        _json(null),
      ];
      for (final response in cases) {
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          return response;
        });
        final reader = api.reader();
        await expectLater(
          reader.read(url: 'https://github.com/octo/demo/blob/main/a.txt'),
          throwsA(
            isA<GitHubReadException>()
                .having((e) => e.statusCode, 'statusCode', isNull)
                .having(
                  (e) => e.message,
                  'message',
                  anyOf(contains('不是有效 JSON'), contains('格式异常')),
                ),
          ),
        );
        reader.dispose();
      }
    });
  });

  group('pagination boundaries', () {
    test('default line_count is 200; next page reads the rest', () async {
      final lines = List<String>.generate(205, (i) => 'l${i + 1}');
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        return _json(_fileMeta(lines.join('\n'), path: 'docs/guide.md'));
      });
      final reader = api.reader();
      final url = 'https://github.com/octo/demo/blob/main/docs/guide.md';
      final first = (await reader.read(url: url)).data;
      expect(first['total_lines'], 205);
      expect(first['start_line'], 1);
      expect(first['end_line'], 200);
      expect(first['returned_lines'], 200);
      expect(first['returned_chars'], (first['content'] as String).length);
      expect(first['has_more'], isTrue);
      expect(first['next_start_line'], 201);
      expect(first['next_start_column'], 1);
      expect('${first['content']}', contains(' 200| l200'));
      expect('${first['content']}', isNot(contains('l201')));

      final second = (await reader.read(url: url, startLine: 201)).data;
      expect(second['start_line'], 201);
      expect(second['end_line'], 205);
      expect(second['returned_lines'], 5);
      expect(second['has_more'], isFalse);
      expect(second['next_start_line'], isNull);
      expect(second['next_start_column'], isNull);
      expect('${second['content']}', contains(' 201| l201'));
      expect('${second['content']}', contains(' 205| l205'));
      expect(second['returned_chars'], (second['content'] as String).length);
      reader.dispose();
    });

    test('line_count clamps to 1..kGitHubToolMaxLines; non-positive starts clamp to 1', () async {
      final lines = List<String>.generate(405, (i) => 'v${i + 1}');
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        return _json(_fileMeta(lines.join('\n'), path: 'docs/guide.md'));
      });
      final reader = api.reader();
      const url = 'https://github.com/octo/demo/blob/main/docs/guide.md';

      final zero = (await reader.read(url: url, lineCount: 0)).data;
      expect(zero['start_line'], 1);
      expect(zero['returned_lines'], 1);
      expect(zero['end_line'], 1);
      expect(zero['has_more'], isTrue);
      expect(zero['next_start_line'], 2);
      expect(zero['next_start_column'], 1);

      final negative = (await reader.read(url: url, lineCount: -10)).data;
      expect(negative['returned_lines'], 1);
      expect(negative['end_line'], 1);
      expect(negative['has_more'], isTrue);

      final capped = (await reader.read(url: url, lineCount: 10000)).data;
      expect(capped['returned_lines'], kGitHubToolMaxLines);
      expect(capped['end_line'], 400);
      expect(capped['has_more'], isTrue);
      expect(capped['next_start_line'], 401);
      expect(capped['returned_chars'], (capped['content'] as String).length);

      final rest = (await reader.read(
        url: url,
        lineCount: 10000,
        startLine: 401,
      )).data;
      expect(rest['returned_lines'], 5);
      expect(rest['end_line'], 405);
      expect(rest['has_more'], isFalse);
      expect(rest['next_start_line'], isNull);

      final clampedStart = (await reader.read(
        url: url,
        lineCount: 2,
        startLine: 0,
        startColumn: 0,
      )).data;
      expect(clampedStart['start_line'], 1);
      expect(clampedStart['content'], '   1| v1\n   2| v2');
      expect(clampedStart['end_line'], 2);
      expect(clampedStart['returned_lines'], 2);
      expect(clampedStart['has_more'], isTrue);
      expect(clampedStart['next_start_line'], 3);

      final clampedNegative = (await reader.read(
        url: url,
        lineCount: 1,
        startLine: -5,
        startColumn: -7,
      )).data;
      expect(clampedNegative['start_line'], 1);
      expect(clampedNegative['content'], '   1| v1');
      reader.dispose();
    });

    test('start_line at/after end and start_column boundaries', () async {
      const text = 'abcdef\nghij\nklmno';
      Future<Map<String, Object?>> read({
        int startLine = 1,
        int startColumn = 1,
        int lineCount = kGitHubToolDefaultLines,
      }) => _readText(
        text,
        startLine: startLine,
        startColumn: startColumn,
        lineCount: lineCount,
      );

      final last = await read(startLine: 3);
      expect(last['total_lines'], 3);
      expect(last['start_line'], 3);
      expect(last['end_line'], 3);
      expect(last['returned_lines'], 1);
      expect(last['has_more'], isFalse);
      expect(last['content'], '   3| klmno');
      expect(last['next_start_line'], isNull);
      expect(last['next_start_column'], isNull);

      final past = await read(startLine: 4);
      expect(past['total_lines'], 3);
      expect(past['start_line'], 4);
      expect(past['returned_lines'], 0);
      expect(past['returned_chars'], 0);
      expect(past['content'], '');
      expect(past['has_more'], isFalse);
      expect(past['next_start_line'], isNull);
      expect(past['next_start_column'], isNull);
      expect('${past['notice']}', contains('超出总行数'));

      final mid = await read(startColumn: 3, lineCount: 2);
      expect(mid['content'], '   1| cdef\n   2| ghij');
      expect(mid['returned_chars'], 21);
      expect((mid['content'] as String).length, 21);
      expect(mid['end_line'], 2);
      expect(mid['returned_lines'], 2);
      expect(mid['has_more'], isTrue);
      expect(mid['next_start_line'], 3);
      expect(mid['next_start_column'], 1);

      final atEnd = await read(startColumn: 6, lineCount: 1);
      expect(atEnd['content'], '   1| f');
      expect(atEnd['returned_lines'], 1);
      expect(atEnd['has_more'], isTrue);

      final justPast = await read(startColumn: 7, lineCount: 2);
      expect(justPast['content'], '   1| \n   2| ghij');
      expect(justPast['returned_lines'], 2);
      expect(justPast['has_more'], isTrue);
      expect(justPast['next_start_line'], 3);

      final wayPast = await read(startColumn: 100, lineCount: 2);
      expect(wayPast['content'], '   1| \n   2| ghij');
      expect(wayPast['next_start_line'], 3);
    });

    test(
      'empty file (blob path) yields zero lines and the empty-file notice',
      () async {
        final requested = <String>[];
        final api = _Api((request) async {
          final p = request.url.path;
          requested.add(p);
          if (p == '/repos/octo/demo') return _json(_repo());
          if (p == '/repos/octo/demo/contents/empty.txt') {
            // GitHub returns encoding=base64 with an empty content string for a 0-byte file.
            return _json(<String, Object?>{
              'type': 'file',
              'name': 'empty.txt',
              'path': 'empty.txt',
              'size': 0,
              'sha': 'empty-blob-sha',
              'encoding': 'base64',
              'content': '',
            });
          }
          if (p == '/repos/octo/demo/git/blobs/empty-blob-sha') {
            return http.Response.bytes(<int>[], 200);
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        final data = (await reader.read(
          url: 'https://github.com/octo/demo/blob/main/empty.txt',
          startLine: 9,
          startColumn: 9,
        )).data;
        expect(data['kind'], 'file');
        expect(data['total_lines'], 0);
        expect(data['returned_lines'], 0);
        expect(data['returned_chars'], 0);
        expect(data['has_more'], isFalse);
        expect(data['next_start_line'], isNull);
        expect(data['next_start_column'], isNull);
        expect(data['content'], '');
        expect(data['notice'], '文件为空');
        expect(data['size_bytes'], 0);
        expect(data['start_line'], 9);
        expect(
          requested,
          contains('/repos/octo/demo/git/blobs/empty-blob-sha'),
        );
        expect(
          api.requests.last.headers['accept'],
          'application/vnd.github.raw+json',
        );
        reader.dispose();
      },
    );

    test('trailing newline: one final newline terminates, extra ones are real blank lines', () async {
      final two = await _readText('a\nb\n');
      expect(two['total_lines'], 2);
      expect(two['content'], '   1| a\n   2| b');
      expect(two['returned_lines'], 2);
      expect(two['returned_chars'], 15);
      expect(two['has_more'], isFalse);

      final three = await _readText('a\nb\n\n');
      expect(three['total_lines'], 3);
      expect(three['end_line'], 3);
      expect(three['returned_lines'], 3);
      expect(three['content'], '   1| a\n   2| b\n   3| ');
      expect(three['returned_chars'], 22);
      expect(three['has_more'], isFalse);

      final singleBlank = await _readText('\n');
      expect(singleBlank['total_lines'], 1);
      expect(singleBlank['content'], '   1| ');
      expect(singleBlank['returned_chars'], 6);
      expect(singleBlank['returned_lines'], 1);
      expect(singleBlank['has_more'], isFalse);

      final threeBlanks = await _readText('\n\n\n');
      expect(threeBlanks['total_lines'], 3);
      expect(threeBlanks['content'], '   1| \n   2| \n   3| ');
      expect(threeBlanks['returned_chars'], 20);
      expect(threeBlanks['has_more'], isFalse);
    });

    test(
      'CRLF and lone CR are normalized before line counting and column slicing',
      () async {
        final crlf = await _readText('a\r\nb\r\n\r\nc');
        expect(crlf['total_lines'], 4);
        expect(crlf['size_bytes'], 9);
        expect(crlf['end_line'], 4);
        expect(crlf['returned_lines'], 4);
        expect(crlf['content'], '   1| a\n   2| b\n   3| \n   4| c');
        expect('${crlf['content']}', isNot(contains('\r')));
        expect(crlf['returned_chars'], 30);
        expect(crlf['has_more'], isFalse);

        final cr = await _readText('a\rb\rc');
        expect(cr['total_lines'], 3);
        expect(cr['content'], '   1| a\n   2| b\n   3| c');
        expect(cr['returned_chars'], 23);

        final column = await _readText(
          'a\r\nbcd\r\n',
          startLine: 2,
          startColumn: 2,
          lineCount: 1,
        );
        expect(column['content'], '   2| cd');
        expect(column['returned_chars'], 8);
        expect(column['has_more'], isFalse);
      },
    );

    test('exact budget: a line ending exactly at kGitHubToolMaxChars is complete and the cursor moves to the next line', () async {
      final line1 = 'x' * 13994;
      final text = '$line1\ny';
      final first = await _readText(text, lineCount: 2);
      expect(first['total_lines'], 2);
      expect(first['returned_chars'], kGitHubToolMaxChars);
      expect((first['content'] as String).length, kGitHubToolMaxChars);
      expect(first['content'], '   1| $line1');
      expect(first['end_line'], 1);
      expect(first['returned_lines'], 1);
      expect(first['has_more'], isTrue);
      expect(first['next_start_line'], 2);
      expect(first['next_start_column'], 1);

      final second = await _readText(text, lineCount: 1, startLine: 2);
      expect(second['start_line'], 2);
      expect(second['content'], '   2| y');
      expect(second['returned_chars'], 7);
      expect(second['returned_lines'], 1);
      expect(second['has_more'], isFalse);
      expect(second['next_start_line'], isNull);
      expect(second['next_start_column'], isNull);
    });

    test(
      'one char over budget splits the line at the exact column with no loss',
      () async {
        final line1 = 'x' * 13995;
        final text = '$line1\ny';
        final first = await _readText(text, lineCount: 2);
        expect(first['returned_chars'], kGitHubToolMaxChars);
        expect(first['content'], '   1| ${'x' * 13994}');
        expect(first['end_line'], 1);
        expect(first['has_more'], isTrue);
        expect(first['next_start_line'], 1);
        expect(first['next_start_column'], 13995);

        final second = await _readText(
          text,
          lineCount: 1,
          startLine: 1,
          startColumn: 13995,
        );
        expect(second['content'], '   1| x');
        expect(second['returned_chars'], 7);
        expect(second['returned_lines'], 1);
        expect(second['end_line'], 1);
        expect(second['has_more'], isTrue);
        expect(second['next_start_line'], 2);
        expect(second['next_start_column'], 1);

        final third = await _readText(text, lineCount: 1, startLine: 2);
        expect(third['content'], '   2| y');
        expect(third['returned_lines'], 1);
        expect(third['has_more'], isFalse);
      },
    );

    test('prefix and separator are charged against the budget before splitting a long second line', () async {
      final line2 = 'z' * 13985;
      final text = 'abc\n$line2';
      final first = await _readText(text, lineCount: 2);
      expect(first['returned_chars'], kGitHubToolMaxChars);
      expect((first['content'] as String).length, kGitHubToolMaxChars);
      expect(first['content'], '   1| abc\n   2| ${'z' * 13984}');
      expect(first['end_line'], 2);
      expect(first['has_more'], isTrue);
      expect(first['next_start_line'], 2);
      expect(first['next_start_column'], 13985);

      final second = await _readText(
        text,
        lineCount: 1,
        startLine: 2,
        startColumn: 13985,
      );
      expect(second['content'], '   2| z');
      expect(second['returned_chars'], 7);
      expect(second['returned_lines'], 1);
      expect(second['end_line'], 2);
      expect(second['has_more'], isFalse);
      expect(second['next_start_line'], isNull);
    });

    test(
      'long line is fully recoverable by following cursors with line_count=1',
      () async {
        final line = 'abc${'0123456789' * 5000}';
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          return _json(_fileMeta(line, path: 'minified.json'));
        });
        final reader = api.reader();
        const url = 'https://github.com/octo/demo/blob/main/minified.json';
        final chunks = <String>[];
        final columns = <int>[];
        var startLine = 1;
        var startColumn = 1;
        var guard = 0;
        while (true) {
          guard++;
          expect(guard, lessThan(20));
          final data = (await reader.read(
            url: url,
            startLine: startLine,
            startColumn: startColumn,
            lineCount: 1,
          )).data;
          expect(data['total_lines'], 1);
          final content = data['content'] as String;
          expect(content, startsWith('   1| '));
          expect(data['returned_chars'], content.length);
          expect(content.length, lessThanOrEqualTo(kGitHubToolMaxChars));
          chunks.add(content.substring(6));
          columns.add(startColumn);
          if (data['has_more'] != true) {
            expect(data['next_start_line'], isNull);
            expect(data['next_start_column'], isNull);
            expect(data['returned_lines'], 1);
            expect(data['end_line'], 1);
            break;
          }
          expect(data['next_start_line'], 1);
          startLine = data['next_start_line'] as int;
          startColumn = data['next_start_column'] as int;
        }
        expect(chunks, hasLength(4));
        expect(columns, <int>[1, 13995, 27989, 41983]);
        expect(
          <int>[for (final c in chunks) c.length],
          <int>[13994, 13994, 13994, 8021],
        );
        expect(chunks.join(), line);
        reader.dispose();
      },
    );

    test('mixed short, empty and long lines paginate without loss or overlap', () async {
      final lines = List<String>.generate(57, (i) {
        if (i == 0) return 'x' * 30000;
        if (i % 7 == 0) return '';
        return 'line ${i + 1} ${'y' * (i % 5)}';
      });
      final source = '${lines.join('\n')}\n';
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        return _json(_fileMeta(source, path: 'docs/big.txt'));
      });
      final reader = api.reader();
      const url = 'https://github.com/octo/demo/blob/main/docs/big.txt';
      final built = <int, String>{};
      final pageSizes = <int>[];
      var startLine = 1;
      var startColumn = 1;
      var guard = 0;
      while (true) {
        guard++;
        expect(guard, lessThan(200));
        final data = (await reader.read(
          url: url,
          startLine: startLine,
          startColumn: startColumn,
          lineCount: 7,
        )).data;
        expect(data['total_lines'], 57);
        expect(data['start_line'], startLine);
        final content = data['content'] as String;
        expect(data['returned_chars'], content.length);
        expect(content.length, lessThanOrEqualTo(kGitHubToolMaxChars));
        pageSizes.add(content.length);

        final parts = content.split('\n');
        var lineNo = startLine;
        for (var j = 0; j < parts.length; j++) {
          final part = parts[j];
          final prefix = '${lineNo.toString().padLeft(4)}| ';
          expect(
            part,
            startsWith(prefix),
            reason: 'page at $startLine:$startColumn part $j (line $lineNo)',
          );
          final textPart = part.substring(prefix.length);
          if (j == 0) {
            built[lineNo] = (built[lineNo] ?? '') + textPart;
          } else {
            expect(
              built.containsKey(lineNo),
              isFalse,
              reason: 'line $lineNo written twice',
            );
            built[lineNo] = textPart;
          }
          if (j < parts.length - 1) lineNo++;
        }
        expect(data['end_line'], lineNo);

        if (data['has_more'] != true) {
          expect(data['next_start_line'], isNull);
          expect(data['next_start_column'], isNull);
          expect(lineNo, 57);
          break;
        }
        final nextLine = data['next_start_line'] as int;
        final nextColumn = data['next_start_column'] as int;
        expect(
          nextLine > startLine ||
              (nextLine == startLine && nextColumn > startColumn),
          isTrue,
          reason:
              'cursor must advance ($startLine:$startColumn -> $nextLine:$nextColumn)',
        );
        startLine = nextLine;
        startColumn = nextColumn;
      }
      expect(pageSizes.length, greaterThan(3));
      expect(built.keys.toList()..sort(), List<int>.generate(57, (i) => i + 1));
      for (var i = 1; i <= 57; i++) {
        expect(built[i], lines[i - 1], reason: 'line $i');
      }
      reader.dispose();
    });

    test('non-ASCII: columns and returned_chars are UTF-16 offsets; size_bytes is UTF-8 bytes', () async {
      final data = await _readText('你好\n世界\n', lineCount: 1);
      expect(data['total_lines'], 2);
      expect(data['size_bytes'], 14);
      expect(data['content'], '   1| 你好');
      expect(data['returned_chars'], 8);
      expect(data['returned_lines'], 1);
      expect(data['has_more'], isTrue);
      expect(data['next_start_line'], 2);

      final part = await _readText(
        '你好\n世界\n',
        lineCount: 2,
        startLine: 1,
        startColumn: 2,
      );
      expect(part['content'], '   1| 好\n   2| 世界');
      expect(part['returned_chars'], 16);
      expect(part['returned_lines'], 2);
      expect(part['has_more'], isFalse);
    });

    test(
      '回归（已修复）：long-line pagination must not split a UTF-16 surrogate pair across pages',
      () async {
        final emoji = String.fromCharCodes(<int>[0xD83D, 0xDE00]); // 😀
        final line = '${'a' * 13993}$emoji${'b' * 5}';
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          return _json(_fileMeta(line, path: 'emoji.txt'));
        });
        final reader = api.reader();
        try {
          final first = (await reader.read(
            url: 'https://github.com/octo/demo/blob/main/emoji.txt',
            lineCount: 1,
          )).data;
          expect(first['has_more'], isTrue);
          final content = first['content'] as String;
          final last = content.codeUnitAt(content.length - 1);
          expect(
            last >= 0xD800 && last <= 0xDBFF,
            isFalse,
            reason: 'first page ends with an unpaired high surrogate: jsonEncode escaped it as \\ud83d',
          );
        } finally {
          reader.dispose();
        }
      },
      skip: _runSuspectedBugs ? false : '回归（已修复）：substring()/start_column count UTF-16 code units and never check for a surrogate boundary; an emoji straddling kGitHubToolMaxChars is split into lone surrogates across two tool results',
    );
  });

  group('notebook rendering', () {
    test(
      'headers, string/list sources, raw cells, outputs omitted per code cell',
      () async {
        final notebook = jsonEncode(<String, Object?>{
          'nbformat': 4,
          'cells': <Object?>[
            <String, Object?>{
              'cell_type': 'markdown',
              'source': 'Plain string source',
            },
            <String, Object?>{
              'source': <String>['raw ', 'cell\n'],
            },
            <String, Object?>{
              'cell_type': 'markdown',
              'source': 'md with output',
              'outputs': <Object?>[
                <String, Object?>{'text': 'x'},
              ],
            },
            <String, Object?>{
              'cell_type': 'code',
              'source': <String>['print(', '"hi")\n'],
              'outputs': <Object?>[
                <String, Object?>{
                  'output_type': 'stream',
                  'text': <String>['hi'],
                },
                <String, Object?>{'output_type': 'execute_result'},
              ],
            },
            <String, Object?>{
              'cell_type': 'code',
              'source': 'x = 1',
              'outputs': <Object?>[],
            },
            <String, Object?>{'cell_type': 'code', 'source': 'y = 2'},
          ],
        });
        final data = await _readText(
          notebook,
          path: 'nb/demo.ipynb',
          lineCount: 100,
        );
        expect(data['kind'], 'file');
        expect(data['extension'], 'ipynb');
        expect('${data['rendered_from']}', contains('ipynb'));

        final expectedLines = <String>[
          '# Notebook: nb/demo.ipynb',
          '# 6 cells · outputs omitted',
          '',
          '## Cell 1 · markdown',
          'Plain string source',
          '',
          '## Cell 2 · raw',
          'raw cell',
          '',
          '## Cell 3 · markdown',
          'md with output',
          '',
          '## Cell 4 · code',
          'print("hi")',
          '<!-- 2 output(s) omitted -->',
          '',
          '## Cell 5 · code',
          'x = 1',
          '',
          '## Cell 6 · code',
          'y = 2',
        ];
        final expected = <String>[
          for (var i = 0; i < expectedLines.length; i++)
            '${(i + 1).toString().padLeft(4)}| ${expectedLines[i]}',
        ].join('\n');
        expect(data['total_lines'], expectedLines.length);
        expect(data['content'], expected);
        expect(data['returned_lines'], expectedLines.length);
        expect(data['returned_chars'], expected.length);
        expect(data['has_more'], isFalse);
      },
    );

    test('invalid or non-notebook .ipynb content falls back to raw text without rendered_from', () async {
      for (final raw in <String>[
        'not json\n',
        '[]\n',
        '{"cells":"not a list"}\n',
      ]) {
        final data = await _readText(raw, path: 'broken.ipynb');
        expect(data['kind'], 'file', reason: raw);
        expect(data['extension'], 'ipynb', reason: raw);
        expect(data.containsKey('rendered_from'), isFalse, reason: raw);
        expect(data['total_lines'], 1, reason: raw);
        expect('${data['content']}', startsWith('   1| '), reason: raw);
        expect('${data['content']}', contains(raw.trim()), reason: raw);
      }
    });

    test('notebook with zero cells renders two header lines', () async {
      final notebook = jsonEncode(<String, Object?>{'cells': <Object?>[]});
      final data = await _readText(notebook, path: 'empty.ipynb');
      expect(data['kind'], 'file');
      expect('${data['rendered_from']}', contains('ipynb'));
      expect(data['total_lines'], 2);
      expect(
        data['content'],
        '   1| # Notebook: empty.ipynb\n   2| # 0 cells · outputs omitted',
      );
      expect(data['returned_chars'], 63);
      expect(data['has_more'], isFalse);
      expect(data['extension'], 'ipynb');
    });

    test('rendering applies to blob-downloaded content and uppercase extension; rendered pages keep the marker', () async {
      final notebook = jsonEncode(<String, Object?>{
        'cells': <Object?>[
          <String, Object?>{'cell_type': 'code', 'source': 'print(1)\n'},
        ],
      });
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        if (request.url.pathSegments.join('/') ==
            'repos/octo/demo/contents/dir/nb one.IPYNB') {
          return _json(<String, Object?>{
            'type': 'file',
            'name': 'nb one.IPYNB',
            'path': 'dir/nb one.IPYNB',
            'size': utf8.encode(notebook).length,
            'sha': 'nb-sha',
            'encoding': 'none',
            'content': '',
          });
        }
        if (request.url.path == '/repos/octo/demo/git/blobs/nb-sha') {
          return http.Response.bytes(utf8.encode(notebook), 200);
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();
      const url = 'https://github.com/octo/demo/blob/main/dir/nb%20one.IPYNB';
      final first = (await reader.read(url: url, lineCount: 1)).data;
      expect(first['kind'], 'file');
      expect(first['extension'], 'ipynb');
      expect(first['path'], 'dir/nb one.IPYNB');
      expect('${first['rendered_from']}', contains('ipynb'));
      expect(first['total_lines'], 5);
      expect(first['content'], '   1| # Notebook: dir/nb one.IPYNB');
      expect(first['has_more'], isTrue);
      expect(first['next_start_line'], 2);
      expect(first['next_start_column'], 1);

      final second = (await reader.read(
        url: url,
        startLine: 2,
        lineCount: 10,
      )).data;
      expect('${second['rendered_from']}', contains('ipynb'));
      expect(second['start_line'], 2);
      expect(second['end_line'], 5);
      expect(second['has_more'], isFalse);
      expect(
        second['content'],
        '   2| # 1 cells · outputs omitted\n'
        '   3| \n'
        '   4| ## Cell 1 · code\n'
        '   5| print(1)',
      );
      reader.dispose();
    });
  });

  group('binary / LFS / BOM', () {
    test('UTF-8 BOM is stripped before line splitting; size_bytes still counts BOM bytes', () async {
      final data = await _readText('\uFEFFa\nb\n');
      expect(data['kind'], 'file');
      expect(data['total_lines'], 2);
      expect(data['size_bytes'], 7);
      expect(data['returned_chars'], 15);
      expect(data['content'], '   1| a\n   2| b');
      expect('${data['content']}', isNot(contains('\uFEFF')));

      final bomOnly = await _readText('\uFEFF');
      expect(bomOnly['kind'], 'file');
      expect(bomOnly['total_lines'], 0);
      expect(bomOnly['size_bytes'], 3);
      expect(bomOnly['content'], '');
      expect(bomOnly['notice'], '文件为空');
      expect(bomOnly['has_more'], isFalse);
    });

    test(
      'LFS pointers: CRLF and BOM variants recognized; near-misses remain text',
      () async {
        const pointer = 'version https://git-lfs.github.com/spec/v1';
        const body = '$pointer\noid sha256:abc\nsize 5\n';
        final plain = await _readText(body, path: 'weights.lfs');
        expect(plain['kind'], 'lfs_pointer');
        expect(plain['path'], 'weights.lfs');
        expect(plain['size_bytes'], utf8.encode(body).length);
        expect('${plain['content']}', contains('oid sha256:abc'));
        expect('${plain['message']}', contains('Git LFS'));

        final crlf = await _readText(
          '$pointer\r\noid sha256:abc\r\nsize 5\r\n',
          path: 'weights.lfs',
        );
        expect(crlf['kind'], 'lfs_pointer');
        expect('${crlf['content']}', contains('oid sha256:abc'));

        final bom = await _readText(
          '\uFEFF$pointer\noid sha256:abc\nsize 5\n',
          path: 'weights.lfs',
        );
        expect(bom['kind'], 'lfs_pointer');
        expect('${bom['content']}', startsWith(pointer));

        final noOid = await _readText(
          '$pointer\nsize 5\n',
          path: 'weights.lfs',
        );
        expect(noOid['kind'], 'file');
        expect(noOid['total_lines'], 2);
        expect('${noOid['content']}', contains('git-lfs.github.com'));

        final notAtStart = await _readText(
          'notes\n$pointer\noid sha256:abc\nsize 5\n',
          path: 'weights.lfs',
        );
        expect(notAtStart['kind'], 'file');
        expect(notAtStart['total_lines'], 4);
      },
    );

    test(
      'binary detection by content: magic bytes in a .txt and NUL bytes',
      () async {
        final pdfData = await _readText('%PDF-1.4', path: 'notes.txt');
        expect(pdfData['kind'], 'binary');
        expect(pdfData['size_bytes'], 8);
        expect('${pdfData['message']}', contains('二进制'));

        final nulApi = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          return _json(<String, Object?>{
            'type': 'file',
            'name': 'nul.txt',
            'path': 'nul.txt',
            'size': 3,
            'sha': 'x',
            'encoding': 'base64',
            'content': base64Encode(<int>[0x61, 0x00, 0x62]),
          });
        });
        final nulReader = nulApi.reader();
        final nul = (await nulReader.read(
          url: 'https://github.com/octo/demo/blob/main/nul.txt',
        )).data;
        expect(nul['kind'], 'binary');
        expect(nul['size_bytes'], 3);
        expect('${nul['message']}', contains('NUL'));
        nulReader.dispose();

        final badApi = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          return _json(<String, Object?>{
            'type': 'file',
            'name': 'bad.txt',
            'path': 'bad.txt',
            'size': 2,
            'sha': 'x',
            'encoding': 'base64',
            'content': base64Encode(<int>[0xc3, 0x28]),
          });
        });
        final badReader = badApi.reader();
        final bad = (await badReader.read(
          url: 'https://github.com/octo/demo/blob/main/bad.txt',
        )).data;
        expect(bad['kind'], 'binary');
        expect('${bad['message']}', contains('UTF-8'));
        expect(bad['size_bytes'], 2);
        badReader.dispose();
      },
    );

    test('binary extension lookup: case-insensitive, last extension, dotfiles are not extensions, checked before decoding', () async {
      Future<Map<String, Object?>> readRaw(
        String path,
        Map<String, Object?> meta,
      ) async {
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          if (request.url.pathSegments.join('/') ==
              'repos/octo/demo/contents/$path') {
            return _json(meta);
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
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

      final upper = await readRaw('PHOTO.PNG', <String, Object?>{
        'type': 'file',
        'name': 'PHOTO.PNG',
        'path': 'PHOTO.PNG',
        'size': 5,
        'sha': '',
        'encoding': 'base64',
        'content': '!!!not-base64!!!',
      });
      expect(upper['kind'], 'binary');
      expect(upper['extension'], 'png');
      expect(upper['path'], 'PHOTO.PNG');
      expect('${upper['message']}', contains('.png'));

      final dotfile = await readRaw('.png', _fileMeta('hello', path: '.png'));
      expect(dotfile['kind'], 'file');
      expect(dotfile['extension'], '');
      expect(dotfile['content'], '   1| hello');

      final compound = await readRaw(
        'archive.tar.gz',
        _fileMeta('not really gzip', path: 'archive.tar.gz'),
      );
      expect(compound['kind'], 'binary');
      expect(compound['extension'], 'gz');

      final stillText = await readRaw(
        'report.png.md',
        _fileMeta('markdown', path: 'report.png.md'),
      );
      expect(stillText['kind'], 'file');
      expect(stillText['extension'], 'md');
      expect(stillText['content'], '   1| markdown');
    });
  });

  group('auth headers and token handling', () {
    test(
      'default headers and no authorization header when anonymous',
      () async {
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          return _json(<Object?>[]);
        });
        final reader = api.reader();
        expect(reader.hasToken, isFalse);
        await reader.read(url: 'https://github.com/octo/demo');
        expect(api.requests, hasLength(2));
        for (final r in api.requests) {
          expect(r.method, 'GET');
          expect(r.url.scheme, 'https');
          expect(r.url.host, 'api.github.com');
          expect(r.headers['accept'], 'application/vnd.github+json');
          expect(r.headers['x-github-api-version'], '2022-11-28');
          expect(r.headers['user-agent'], 'Keepsake-GitHub-Reader');
          expect(
            r.headers.keys.map((k) => k.toLowerCase()),
            isNot(contains('authorization')),
          );
        }
        reader.dispose();
      },
    );

    test('token is trimmed; whitespace-only token is anonymous', () async {
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        return _json(<Object?>[]);
      });
      final withToken = api.reader(token: '  ghp_trimmed_abc  ');
      expect(withToken.hasToken, isTrue);
      await withToken.read(url: 'https://github.com/octo/demo');
      expect(api.requests, hasLength(2));
      for (final r in api.requests) {
        expect(r.headers['authorization'], 'Bearer ghp_trimmed_abc');
      }
      withToken.dispose();

      final blankApi = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        return _json(<Object?>[]);
      });
      final blank = blankApi.reader(token: ' \t\n ');
      expect(blank.hasToken, isFalse);
      await blank.read(url: 'https://github.com/octo/demo');
      for (final r in blankApi.requests) {
        expect(
          r.headers.keys.map((k) => k.toLowerCase()),
          isNot(contains('authorization')),
        );
      }
      blank.dispose();

      const options = GitHubReadOptions(token: 'x');
      expect(options.copyWith().token, 'x');
      expect(options.copyWith(token: 'y').token, 'y');
      expect(const GitHubReadOptions().token, '');
    });

    test('raw.githubusercontent link: every request stays on api.github.com and carries the token; tool output is clean', () async {
      const token = 'ghp_SECRET_flow_token_1234567890';
      const blobBody = 'raw blob text\n';
      final api = _Api((request) async {
        final p = request.url.path;
        if (p == '/repos/octo/private-demo') {
          return _json(
            _repo(defaultBranch: 'dev', fullName: 'octo/private-demo'),
          );
        }
        if (p == '/repos/octo/private-demo/git/matching-refs/heads/release') {
          return _json(<Object?>[
            <String, Object?>{'ref': 'refs/heads/release/1.0'},
          ]);
        }
        if (p == '/repos/octo/private-demo/git/matching-refs/tags/release') {
          return _json(<Object?>[]);
        }
        if (p == '/repos/octo/private-demo/contents/big.txt' &&
            request.url.queryParameters['ref'] == 'release/1.0') {
          return _json(<String, Object?>{
            'type': 'file',
            'name': 'big.txt',
            'path': 'big.txt',
            'size': 1000,
            'sha': 'blob-sha-flow',
            'encoding': 'none',
            'content': '',
          });
        }
        if (p == '/repos/octo/private-demo/git/blobs/blob-sha-flow') {
          return http.Response.bytes(utf8.encode(blobBody), 200);
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader(token: token);
      final result = await reader.read(
        url: 'https://raw.githubusercontent.com/octo/private-demo/release/1.0/big.txt',
      );
      expect(result.data['kind'], 'file');
      expect(result.data['ref'], 'release/1.0');
      expect(result.data['path'], 'big.txt');
      expect(result.data['total_lines'], 1);
      expect(result.data['content'], contains('raw blob text'));
      expect(api.requests, hasLength(5));
      for (final r in api.requests) {
        expect(r.url.scheme, 'https');
        expect(r.url.host, 'api.github.com');
        expect(r.headers['authorization'], 'Bearer $token');
        expect(r.url.toString(), isNot(contains(token)));
      }
      expect(
        api.requests.any((r) => r.url.host == 'raw.githubusercontent.com'),
        isFalse,
      );
      final blobRequest = api.requests.last;
      expect(
        blobRequest.url.path,
        '/repos/octo/private-demo/git/blobs/blob-sha-flow',
      );
      expect(blobRequest.headers['accept'], 'application/vnd.github.raw+json');
      expect(result.toolContent, isNot(contains(token)));
      reader.dispose();
    });

    test(
      'token never appears in error messages across statuses/timeouts',
      () async {
        const token = 'ghp_leak_check_secret_9876543210';
        final handlers = <Future<http.Response> Function(http.Request)>[
          (r) async => _json(<String, Object?>{
            'message': 'Bad credentials',
          }, status: 401),
          (r) async => _json(
            <String, Object?>{'message': 'Forbidden'},
            status: 403,
            headers: <String, String>{'x-ratelimit-remaining': '4999'},
          ),
          (r) async => _json(
            <String, Object?>{'message': 'API rate limit exceeded'},
            status: 403,
            headers: <String, String>{'x-ratelimit-remaining': '0'},
          ),
          (r) async => _json(<String, Object?>{
            'message': 'Too many requests',
          }, status: 429),
          (r) async =>
              _json(<String, Object?>{'message': 'Not Found'}, status: 404),
          (r) async => _json(<String, Object?>{
            'message': 'Server exploded',
          }, status: 500),
        ];
        for (final handler in handlers) {
          final error = await _errorFor(handler, token: token);
          expect(error.message, isNot(contains(token)));
          expect(error.toString(), isNot(contains(token)));
        }
        final never = Completer<http.Response>();
        final timeout = await _errorFor(
          (request) => never.future,
          token: token,
          timeout: const Duration(milliseconds: 20),
        );
        expect(timeout.message, isNot(contains(token)));
      },
    );
  });

  group('status / error mapping', () {
    test('401: invalid token message and statusCode', () async {
      const token = 'ghp_invalid_secret_token_for_test_123';
      final error = await _errorFor(
        (request) async =>
            _json(<String, Object?>{'message': 'Bad credentials'}, status: 401),
        token: token,
      );
      expect(error.statusCode, 401);
      expect(
        error.message,
        allOf(
          contains('401'),
          contains('访问令牌无效或已过期'),
          contains(kGitHubTokenSettingPath),
        ),
      );
      expect(error.message, isNot(contains(token)));
    });

    test('403: forbidden includes API message; quota exhaustion uses token wording', () async {
      const token = 'ghp_token_for_403_test_123456';
      final forbidden = await _errorFor(
        (request) async => _json(
          <String, Object?>{'message': 'Forbidden'},
          status: 403,
          headers: <String, String>{'x-ratelimit-remaining': '4999'},
        ),
        token: token,
      );
      expect(forbidden.statusCode, 403);
      expect(
        forbidden.message,
        allOf(
          contains('403'),
          contains('Forbidden'),
          contains('Contents: Read'),
        ),
      );
      expect(forbidden.message, isNot(contains('限流')));
      expect(forbidden.message, isNot(contains(token)));

      final quota = await _errorFor(
        (request) async => _json(
          <String, Object?>{'message': 'API rate limit exceeded'},
          status: 403,
          headers: <String, String>{
            'x-ratelimit-remaining': '0',
            'x-ratelimit-reset': '1700000000',
          },
        ),
        token: token,
      );
      expect(quota.statusCode, 403);
      expect(
        quota.message,
        allOf(
          contains('限流'),
          contains('当前 GitHub Token 的额度已用完'),
          contains('额度预计'),
          contains('请稍后再试'),
        ),
      );
      expect(quota.message, isNot(contains('匿名')));
      expect(quota.message, isNot(contains(token)));

      final anonymous = await _errorFor(
        (request) async => _json(
          <String, Object?>{'message': 'API rate limit exceeded'},
          status: 403,
          headers: <String, String>{'x-ratelimit-remaining': '0'},
        ),
      );
      expect(
        anonymous.message,
        allOf(contains('限流'), contains('匿名请求额度已用完'), contains('GitHub 访问令牌')),
      );
      expect(anonymous.message, isNot(contains('额度预计')));
    });

    test('429 is a rate-limit error even when remaining is not 0', () async {
      final error = await _errorFor(
        (request) async => _json(
          <String, Object?>{'message': 'Too many requests'},
          status: 429,
          headers: <String, String>{
            'x-ratelimit-remaining': '59',
            'x-ratelimit-reset': '1700000000',
          },
        ),
      );
      expect(error.statusCode, 429);
      expect(
        error.message,
        allOf(contains('限流'), contains('GitHub 访问令牌'), isNot(contains('无权限'))),
      );
    });

    test('other non-2xx: JSON message included, non-JSON body not echoed, statusCode kept', () async {
      final server = await _errorFor(
        (request) async =>
            _json(<String, Object?>{'message': 'Server Error'}, status: 500),
      );
      expect(server.statusCode, 500);
      expect(server.message, 'GitHub 返回 HTTP 500：Server Error');

      final gateway = await _errorFor(
        (request) async => http.Response('<html>bad gateway</html>', 502),
      );
      expect(gateway.statusCode, 502);
      expect(gateway.message, 'GitHub 返回 HTTP 502');

      final invalid = await _errorFor(
        (request) async => _json(<String, Object?>{
          'message': 'Validation Failed',
        }, status: 422),
      );
      expect(invalid.statusCode, 422);
      expect(invalid.message, 'GitHub 返回 HTTP 422：Validation Failed');
    });

    test('404: non-JSON body still yields hints; token changes the repository hint', () async {
      final anon = await _errorFor(
        (request) async => http.Response('not json', 404),
      );
      expect(anon.statusCode, 404);
      expect(
        anon.message,
        allOf(contains('私有仓库'), contains('GitHub 访问令牌'), contains('不要在聊天里')),
      );

      const token = 'ghp_404_token_1234567890';
      final withToken = await _errorFor(
        (request) async =>
            _json(<String, Object?>{'message': 'Not Found'}, status: 404),
        token: token,
      );
      expect(withToken.statusCode, 404);
      expect(
        withToken.message,
        allOf(
          contains('仓库/路径不存在'),
          contains('当前 Token 没有访问权限'),
          contains('Contents: Read'),
        ),
      );
      expect(withToken.message, isNot(contains(token)));
    });

    test('repository response must be a JSON object with a non-empty default_branch', () async {
      final notJson = await _errorFor(
        (request) async => http.Response(
          'nope',
          200,
          headers: const <String, String>{'content-type': 'application/json'},
        ),
      );
      expect(notJson.message, 'GitHub 返回的不是有效 JSON 对象');
      expect(notJson.statusCode, isNull);

      final array = await _errorFor((request) async => _json(<Object?>[]));
      expect(array.message, 'GitHub 返回的不是有效 JSON 对象');

      final missing = await _errorFor(
        (request) async => _json(<String, Object?>{'full_name': 'octo/demo'}),
      );
      expect(missing.message, contains('缺少默认分支'));

      final blank = await _errorFor(
        (request) async => _json(<String, Object?>{'default_branch': '   '}),
      );
      expect(blank.message, contains('缺少默认分支'));
    });

    test('transport errors: timeout, ClientException and unknown errors are wrapped with statusCode null', () async {
      final never = Completer<http.Response>();
      final timeout = await _errorFor(
        (request) => never.future,
        timeout: const Duration(milliseconds: 20),
      );
      expect(timeout.statusCode, isNull);
      expect(timeout.message, '连接 GitHub 超时，请检查网络后重试');

      final client = await _errorFor(
        (request) async => throw http.ClientException('socket closed'),
      );
      expect(client.statusCode, isNull);
      expect(client.message, '连接 GitHub 失败：socket closed');

      final other = await _errorFor(
        (request) async => throw StateError('weird state'),
      );
      expect(other.statusCode, isNull);
      expect(other.message, startsWith('连接 GitHub 失败：'));
      expect(other.message, contains('weird state'));
    });

    test('403 secondary rate limit is detected via retry-after or API message even when remaining > 0', () async {
      final byHeader = await _errorFor(
        (request) async => _json(
          <String, Object?>{'message': 'Forbidden'},
          status: 403,
          headers: <String, String>{
            'x-ratelimit-remaining': '4999',
            'retry-after': '60',
          },
        ),
      );
      expect(byHeader.statusCode, 403);
      expect(
        byHeader.message,
        allOf(
          contains('限流'),
          contains('触发次级限流'),
          contains('Retry-After=60'),
          contains('GitHub 访问令牌'),
        ),
      );
      expect(byHeader.message, isNot(contains('无权限')));

      const token = 'ghp_secondary_limit_token_123';
      final byMessage = await _errorFor(
        (request) async => _json(
          <String, Object?>{
            'message': 'You have exceeded a secondary rate limit.',
          },
          status: 403,
          headers: <String, String>{'x-ratelimit-remaining': '4999'},
        ),
        token: token,
      );
      expect(byMessage.statusCode, 403);
      expect(
        byMessage.message,
        allOf(contains('限流'), contains('触发次级限流'), contains('请稍后再试')),
      );
      expect(byMessage.message, isNot(contains('Retry-After')));
      expect(byMessage.message, isNot(contains(token)));
    });

    test(
      '回归（已修复）：GitHub 404 "This repository is empty." should not say the repository does not exist',
      () async {
        final error = await _errorFor((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          return _json(<String, Object?>{
            'message': 'This repository is empty.',
          }, status: 404);
        });
        expect(error.statusCode, 404);
        expect(
          error.message,
          contains('空'),
          reason: 'should explain that the repository is empty',
        );
      },
      skip: _runSuspectedBugs ? false : '回归（已修复）：an existing but empty repository answers 404 for /contents, and _pathNotFoundHint reports "octo/demo 不存在" instead of mentioning that the repository is empty',
    );
  });

  group('caching and dispose', () {
    test(
      'repository metadata is cached across reads, inputs and letter case',
      () async {
        final api = _Api((request) async {
          final p = request.url.path.toLowerCase();
          if (p == '/repos/octo/demo') {
            return _json(_repo(defaultBranch: 'main', fullName: 'octo/demo'));
          }
          if (p == '/repos/octo/demo/contents') {
            return _json(<Object?>[
              <String, Object?>{
                'name': 'README.md',
                'path': 'README.md',
                'type': 'file',
                'size': 3,
              },
            ]);
          }
          if (p == '/repos/octo/demo/contents/readme.md') {
            return _json(_fileMeta('hi\n', path: 'README.md'));
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        final root = await reader.read(url: 'https://github.com/Octo/Demo');
        expect(root.data['kind'], 'directory');
        expect(root.data['repository'], 'octo/demo');

        final viaSimple = await reader.read(
          url: 'octo/demo',
          path: 'README.md',
        );
        expect(viaSimple.data['kind'], 'file');
        expect(viaSimple.data['ref'], 'main');

        final viaBlob = await reader.read(
          url: 'https://github.com/octo/demo/blob/main/README.md',
        );
        expect(viaBlob.data['kind'], 'file');
        expect(viaBlob.data['path'], 'README.md');

        final repoCalls = api.requests
            .where((r) => r.url.path.toLowerCase() == '/repos/octo/demo')
            .toList();
        expect(repoCalls, hasLength(1));
        expect(repoCalls.single.url.path, '/repos/Octo/Demo');
        expect(
          api.requests,
          hasLength(3),
        ); // repo + root contents + one cached README.md
        reader.dispose();
      },
    );

    test('matching-refs and Contents results are cached; repeat read makes no new request', () async {
      final api = _Api((request) async {
        final p = request.url.path;
        if (p == '/repos/octo/demo') return _json(_repo());
        if (p == '/repos/octo/demo/git/matching-refs/heads/release') {
          return _json(<Object?>[
            <String, Object?>{'ref': 'refs/heads/release/1.0'},
          ]);
        }
        if (p == '/repos/octo/demo/git/matching-refs/tags/release') {
          return _json(<Object?>[]);
        }
        if (p == '/repos/octo/demo/contents/README.md') {
          return _json(_fileMeta('ok\n', path: 'README.md'));
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();
      const url = 'https://github.com/octo/demo/blob/release/1.0/README.md';
      final a = await reader.read(url: url);
      expect(a.data['ref'], 'release/1.0');
      final b = await reader.read(url: url);
      expect(b.data['ref'], 'release/1.0');
      expect(api.requests, hasLength(4));
      expect(
        api.requests.where(
          (r) => r.url.path.endsWith('/matching-refs/heads/release'),
        ),
        hasLength(1),
      );
      expect(
        api.requests.where(
          (r) => r.url.path.endsWith('/matching-refs/tags/release'),
        ),
        hasLength(1),
      );
      expect(
        api.requests.where((r) => r.url.path.endsWith('/contents/README.md')),
        hasLength(1),
      );
      reader.dispose();
    });

    test('a transient matching-refs 500 surfaces as an error and is retried after recovery', () async {
      var healthy = false;
      var headMatchingCalls = 0;
      final api = _Api((request) async {
        final p = request.url.path;
        if (p == '/repos/octo/demo') return _json(_repo());
        if (p == '/repos/octo/demo/git/matching-refs/heads/release') {
          headMatchingCalls++;
          if (!healthy) {
            return _json(<String, Object?>{
              'message': 'server hiccup',
            }, status: 500);
          }
          return _json(<Object?>[
            <String, Object?>{'ref': 'refs/heads/release/1.0'},
          ]);
        }
        if (p == '/repos/octo/demo/git/matching-refs/tags/release') {
          return _json(<Object?>[]);
        }
        if (p == '/repos/octo/demo/contents/README.md' &&
            request.url.queryParameters['ref'] == 'release/1.0') {
          return _json(_fileMeta('recovered\n', path: 'README.md'));
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();
      const url = 'https://github.com/octo/demo/blob/release/1.0/README.md';
      try {
        // First attempt: matching-refs is down (500). That error must surface
        // instead of silently falling back to a misleading 404.
        await expectLater(
          reader.read(url: url),
          throwsA(
            isA<GitHubReadException>()
                .having((e) => e.statusCode, 'statusCode', 500)
                .having((e) => e.message, 'message', contains('server hiccup')),
          ),
        );
        healthy = true;
        final second = await reader.read(url: url);
        expect(second.data['ref'], 'release/1.0');
        expect(second.data['path'], 'README.md');
        expect('${second.data['content']}', contains('recovered'));
        expect(
          headMatchingCalls,
          2,
          reason: 'the failed lookup must be retried once the server recovers',
        );
      } finally {
        reader.dispose();
      }
    });

    test(
      '回归（已修复）：a malformed 200 matching-refs response is cached as "no matching refs" forever',
      () async {
        var healthy = false;
        var headMatchingCalls = 0;
        final api = _Api((request) async {
          final p = request.url.path;
          if (p == '/repos/octo/demo') return _json(_repo());
          if (p == '/repos/octo/demo/git/matching-refs/heads/release') {
            headMatchingCalls++;
            if (!healthy) {
              return http.Response(
                'oops not json',
                200,
                headers: const <String, String>{
                  'content-type': 'application/json',
                },
              );
            }
            return _json(<Object?>[
              <String, Object?>{'ref': 'refs/heads/release/1.0'},
            ]);
          }
          if (p == '/repos/octo/demo/git/matching-refs/tags/release') {
            return _json(<Object?>[]);
          }
          if (p == '/repos/octo/demo/contents/README.md' &&
              request.url.queryParameters['ref'] == 'release/1.0') {
            return _json(_fileMeta('recovered\n', path: 'README.md'));
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        const url = 'https://github.com/octo/demo/blob/release/1.0/README.md';
        try {
          await expectLater(
            reader.read(url: url),
            throwsA(
              isA<GitHubReadException>().having(
                (e) => e.statusCode,
                'statusCode',
                404,
              ),
            ),
          );
          healthy = true;
          final second = await reader.read(url: url);
          expect(second.data['ref'], 'release/1.0');
          expect(second.data['path'], 'README.md');
          expect('${second.data['content']}', contains('recovered'));
          expect(
            headMatchingCalls,
            2,
            reason:
                'the malformed lookup must be retried once the server recovers',
          );
        } finally {
          reader.dispose();
        }
      },
      skip: _runSuspectedBugs ? false : '回归（已修复）：_matchingRefs() caches an empty name list when a 200 response fails JSON/shape parsing (catch block), so one malformed response permanently disables slashed-ref resolution on that reader and later reads return a misleading 404',
    );

    test('successful Contents responses are cached per URL; page/column and directory re-reads hit the cache', () async {
      final lines = List<String>.generate(30, (i) => 'cached line ${i + 1}');
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        if (request.url.path == '/repos/octo/demo/contents/docs/guide.md') {
          return _json(_fileMeta(lines.join('\n'), path: 'docs/guide.md'));
        }
        if (request.url.path == '/repos/octo/demo/contents/dir') {
          return _json(<Object?>[
            <String, Object?>{
              'name': 'a.txt',
              'path': 'dir/a.txt',
              'type': 'file',
              'size': 1,
            },
          ]);
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();
      const fileUrl = 'https://github.com/octo/demo/blob/main/docs/guide.md';
      final a = (await reader.read(url: fileUrl, lineCount: 5)).data;
      final b = (await reader.read(
        url: fileUrl,
        startLine: 6,
        lineCount: 5,
      )).data;
      final c = (await reader.read(
        url: fileUrl,
        startLine: 7,
        startColumn: 4,
        lineCount: 5,
      )).data;
      expect(a['has_more'], isTrue);
      expect(
        a['content'],
        '   1| cached line 1\n   2| cached line 2\n   3| cached line 3\n'
        '   4| cached line 4\n   5| cached line 5',
      );
      expect(b['start_line'], 6);
      expect('${b['content']}', startsWith('   6| cached line 6\n'));
      expect('${b['content']}', contains('  10| cached line 10'));
      expect(c['start_line'], 7);
      expect('${c['content']}', startsWith('   7| hed line 7\n'));
      expect(c['has_more'], isTrue);
      expect(c['next_start_line'], 12);
      expect(c['next_start_column'], 1);

      final dir1 = (await reader.read(
        url: 'https://github.com/octo/demo/tree/main/dir',
      )).data;
      final dir2 = (await reader.read(
        url: 'https://github.com/octo/demo/tree/main/dir',
      )).data;
      expect(dir1['kind'], 'directory');
      expect(dir2['entries'], dir1['entries']);
      expect(dir1['entries'], hasLength(1));

      expect(
        api.requests.where((r) => r.url.path.contains('/contents')),
        hasLength(2), // one for the file URL, one for the directory URL
      );
      expect(
        api.requests.where((r) => r.url.path == '/repos/octo/demo'),
        hasLength(1),
      );
      expect(api.requests, hasLength(3));
      reader.dispose();
    });

    test('failed Contents responses are not cached; a later successful read recovers', () async {
      var attempts = 0;
      final api = _Api((request) async {
        if (request.url.path == '/repos/octo/demo') return _json(_repo());
        if (request.url.path == '/repos/octo/demo/contents/README.md') {
          attempts++;
          if (attempts == 1) {
            return _json(<String, Object?>{
              'message': 'Not Found',
            }, status: 404);
          }
          return _json(_fileMeta('now available\n', path: 'README.md'));
        }
        return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
      });
      final reader = api.reader();
      const url = 'https://github.com/octo/demo/blob/main/README.md';
      await expectLater(
        reader.read(url: url),
        throwsA(
          isA<GitHubReadException>().having(
            (e) => e.statusCode,
            'statusCode',
            404,
          ),
        ),
      );
      final second = await reader.read(url: url);
      expect(second.data['kind'], 'file');
      expect(second.data['content'], '   1| now available');
      expect(attempts, 2);
      expect(
        api.requests.where(
          (r) => r.url.path == '/repos/octo/demo/contents/README.md',
        ),
        hasLength(2),
      );
      reader.dispose();
    });

    test(
      'Contents cache is keyed by ref/path and never mixes different revisions',
      () async {
        final contents = <String>[];
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          if (request.url.path == '/repos/octo/demo/contents/README.md') {
            final ref = request.url.queryParameters['ref'] ?? '';
            contents.add(ref);
            return _json(_fileMeta('content at $ref\n', path: 'README.md'));
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        final mainRead = await reader.read(
          url: 'https://github.com/octo/demo/blob/main/README.md',
        );
        final devRead = await reader.read(
          url: 'https://github.com/octo/demo',
          ref: 'dev',
          path: 'README.md',
        );
        final mainAgain = await reader.read(
          url: 'https://github.com/octo/demo/blob/main/README.md',
        );
        final devAgain = await reader.read(
          url: 'https://github.com/octo/demo',
          ref: 'dev',
          path: 'README.md',
        );
        expect(mainRead.data['content'], '   1| content at main');
        expect(devRead.data['content'], '   1| content at dev');
        expect(mainAgain.data['content'], '   1| content at main');
        expect(devAgain.data['content'], '   1| content at dev');
        expect(contents, <String>['main', 'dev']);
        expect(
          api.requests,
          hasLength(3),
        ); // repo + main contents + dev contents
        reader.dispose();
      },
    );

    test(
      'blob downloads are cached by sha across different paths and refs',
      () async {
        const body = 'shared blob body\n';
        var blobCalls = 0;
        final api = _Api((request) async {
          final p = request.url.path;
          if (p == '/repos/octo/demo') return _json(_repo());
          if (p == '/repos/octo/demo/contents/a.txt' ||
              p == '/repos/octo/demo/contents/b.txt') {
            final name = p.split('/').last;
            return _json(<String, Object?>{
              'type': 'file',
              'name': name,
              'path': name,
              'size': utf8.encode(body).length,
              'sha': 'shared-blob-sha',
              'encoding': 'none',
              'content': '',
            });
          }
          if (p == '/repos/octo/demo/git/blobs/shared-blob-sha') {
            blobCalls++;
            return http.Response.bytes(utf8.encode(body), 200);
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        final a = await reader.read(
          url: 'https://github.com/octo/demo/blob/main/a.txt',
        );
        final b = await reader.read(
          url: 'https://github.com/octo/demo/blob/main/b.txt',
        );
        expect(a.data['kind'], 'file');
        expect(a.data['content'], '   1| shared blob body');
        expect(b.data['kind'], 'file');
        expect(b.data['content'], '   1| shared blob body');
        expect(blobCalls, 1);
        expect(
          api.requests.where((r) => r.url.path.contains('/git/blobs/')),
          hasLength(1),
        );
        expect(api.requests, hasLength(4)); // repo + 2 Contents + 1 blob
        reader.dispose();
      },
    );

    test(
      'a failed blob download is not cached; a retry after recovery succeeds',
      () async {
        var blobCalls = 0;
        final api = _Api((request) async {
          final p = request.url.path;
          if (p == '/repos/octo/demo') return _json(_repo());
          if (p == '/repos/octo/demo/contents/flaky.txt') {
            return _json(<String, Object?>{
              'type': 'file',
              'name': 'flaky.txt',
              'path': 'flaky.txt',
              'size': 15,
              'sha': 'flaky-blob-sha',
              'encoding': 'none',
              'content': '',
            });
          }
          if (p == '/repos/octo/demo/git/blobs/flaky-blob-sha') {
            blobCalls++;
            if (blobCalls == 1) {
              return _json(<String, Object?>{
                'message': 'temporary blob failure',
              }, status: 500);
            }
            return http.Response.bytes(utf8.encode('recovered blob\n'), 200);
          }
          return _json(<String, Object?>{'message': 'Not Found'}, status: 404);
        });
        final reader = api.reader();
        const url = 'https://github.com/octo/demo/blob/main/flaky.txt';
        await expectLater(
          reader.read(url: url),
          throwsA(
            isA<GitHubReadException>()
                .having((e) => e.statusCode, 'statusCode', 500)
                .having(
                  (e) => e.message,
                  'message',
                  contains('temporary blob failure'),
                ),
          ),
        );
        final second = await reader.read(url: url);
        expect(second.data['kind'], 'file');
        expect(second.data['content'], '   1| recovered blob');
        expect(blobCalls, 2);
        expect(api.requests, hasLength(4)); // repo + contents + 2 blob attempts
        reader.dispose();
      },
    );

    test(
      'dispose is idempotent and rejects later reads before any network access',
      () async {
        final api = _Api((request) async => _json(_repo()));
        final reader = api.reader();
        reader.dispose();
        reader.dispose();
        await expectLater(
          reader.read(url: 'https://github.com/octo/demo'),
          throwsA(
            isA<GitHubReadException>().having(
              (e) => e.message,
              'message',
              contains('已关闭'),
            ),
          ),
        );
        await expectLater(
          reader.read(url: 'not a link at all'),
          throwsA(
            isA<GitHubReadException>().having(
              (e) => e.message,
              'message',
              contains('已关闭'),
            ),
          ),
        );
        expect(api.requests, isEmpty);
      },
    );

    test(
      'dispose after use rejects further reads without new requests',
      () async {
        final api = _Api((request) async {
          if (request.url.path == '/repos/octo/demo') return _json(_repo());
          return _json(<Object?>[]);
        });
        final reader = api.reader();
        await reader.read(url: 'https://github.com/octo/demo');
        expect(api.requests, hasLength(2));
        reader.dispose();
        await expectLater(
          reader.read(url: 'https://github.com/octo/demo'),
          throwsA(isA<GitHubReadException>()),
        );
        expect(api.requests, hasLength(2));
      },
    );
  });
}
