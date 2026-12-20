/// Keepsake（留声）— GitHub 仓库读取工具（给模型用，不是 HTML 网页抓取）。
///
/// 为什么不用内置联网搜索读 GitHub：
/// - github.com 的页面是带导航/脚本的 HTML，模型真正需要的是仓库里的原文；
/// - 网页抓取/搜索摘要会截断长文件，且通常拿不到私有仓库。
///
/// 这里直接走 GitHub API：Contents API 解析目录/文件元数据，Git Blob raw 读取
/// 大文件正文；工具结果按行分页（带 next_start_line/next_start_column），
/// 模型可以继续翻页，不会静默截断。Token 只发给 api.github.com，不发给聊天模型。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;

/// GitHub REST API 根地址。
const String kGitHubApiBase = 'https://api.github.com';

/// 单次 `github_read` 默认/最大读取行数与字符预算。
const int kGitHubToolDefaultLines = 200;
const int kGitHubToolMaxLines = 400;
const int kGitHubToolMaxChars = 14000;

/// 目录列表单次最多返回的条目数（超出会在结果里明确标 truncated）。
const int kGitHubToolMaxDirectoryEntries = 200;

/// 文本文件读取上限（保护手机内存；远超对话上下文可用规模）。
const int kGitHubMaxFileBytes = 8 * 1024 * 1024;

/// 工具/设置里统一引用的 Token 配置路径。
const String kGitHubTokenSettingPath = 'Keepsake「设置 → GitHub 访问令牌」';

/// 传给 [OpenAiClient] 的 GitHub 读取配置；[token] 只用于 GitHub API。
class GitHubReadOptions {
  const GitHubReadOptions({this.token = ''});

  /// 可选 GitHub PAT（经典令牌需 `repo`；fine-grained 需 Contents 读权限）。
  final String token;

  GitHubReadOptions copyWith({String? token}) =>
      GitHubReadOptions(token: token ?? this.token);
}

/// 模型可调用的 GitHub 读取服务接口（便于单测注入假实现）。
abstract interface class GitHubFileService {
  Future<GitHubReadResult> read({
    required String url,
    String? path,
    String? ref,
    int startLine = 1,
    int startColumn = 1,
    int lineCount = kGitHubToolDefaultLines,
  });

  void dispose();
}

/// 读取结果：`data` 会作为工具消息的 JSON 文本交给模型。
class GitHubReadResult {
  const GitHubReadResult(this.data);

  final Map<String, Object?> data;

  String get toolContent => jsonEncode(data);
}

/// 可直接给模型/用户看的 GitHub 读取错误。
class GitHubReadException implements Exception {
  const GitHubReadException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

/// 解析后的 GitHub 链接（纯数据，便于测试）。
class GitHubLink {
  const GitHubLink({
    required this.owner,
    required this.repo,
    required this.kind,
    required this.tail,
  });

  final String owner;
  final String repo;

  /// `repo`（仓库根）/ `blob` / `tree` / `raw`。
  final String kind;

  /// URL 中 ref 与仓库内路径所在的部分（尚未区分）。
  final List<String> tail;
}

/// 把用户贴的 GitHub 链接拆成 owner/repo/type/tail；不认识返回 null。
///
/// 支持：
/// - `github.com/{owner}/{repo}`（含尾斜杠/`.git`）
/// - `github.com/{owner}/{repo}/tree/{ref}/{path}`（目录/分支根）
/// - `github.com/{owner}/{repo}/blob/{ref}/{path}`（文件）
/// - `github.com/{owner}/{repo}/raw/{ref}/{path}`
/// - `raw.githubusercontent.com/{owner}/{repo}/{ref}/{path}`
///
/// `ref` 可能含 `/`，因此这里不强行拆分，由 [GitHubReader] 结合仓库 refs 解析。
GitHubLink? parseGitHubLink(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return null;
  if (!text.contains('://')) text = 'https://$text';
  final uri = Uri.tryParse(text);
  if (uri == null || !(uri.scheme == 'https' || uri.scheme == 'http')) {
    return null;
  }
  final host = uri.host.toLowerCase();
  final List<String> segments;
  try {
    segments = uri.pathSegments.where((segment) => segment.isNotEmpty).toList();
  } on FormatException {
    // 坏的 percent-encoding（例如截断的 UTF-8 字节）不是有效 GitHub 链接。
    return null;
  } on ArgumentError {
    return null;
  }
  if (host == 'github.com' || host == 'www.github.com') {
    if (segments.length < 2) return null;
    final owner = segments[0];
    final repo = _cleanRepoName(segments[1]);
    if (owner.isEmpty || repo.isEmpty) return null;
    final rest = segments.sublist(2);
    if (rest.isEmpty) {
      return GitHubLink(owner: owner, repo: repo, kind: 'repo', tail: const []);
    }
    final marker = rest.first.toLowerCase();
    if (marker != 'blob' && marker != 'tree' && marker != 'raw') return null;
    final tail = rest.sublist(1);
    if (tail.isEmpty) return null;
    return GitHubLink(owner: owner, repo: repo, kind: marker, tail: tail);
  }
  if (host == 'raw.githubusercontent.com') {
    if (segments.length < 4) return null;
    final owner = segments[0];
    final repo = _cleanRepoName(segments[1]);
    if (owner.isEmpty || repo.isEmpty) return null;
    return GitHubLink(
      owner: owner,
      repo: repo,
      kind: 'raw',
      tail: segments.sublist(2),
    );
  }
  return null;
}

/// 聊天文本里是否出现 GitHub 仓库链接（用于自动开启模型工具，不负责精确解析）。
bool containsGitHubLink(String text) {
  final lower = text.toLowerCase();
  if (!lower.contains('github.com') &&
      !lower.contains('githubusercontent.com')) {
    return false;
  }
  final pattern = RegExp(
    r'(?:^|[^A-Za-z0-9._/-])'
    r'((?:https?://)?(?:www\.)?(?:github\.com|raw\.githubusercontent\.com)/\S+)',
    caseSensitive: false,
  );
  for (final match in pattern.allMatches(text)) {
    final raw = match.group(1) ?? '';
    final candidate = raw.replaceFirst(RegExp(r'[\]\[(){}<>"，。；：！？、]+$'), '');
    if (parseGitHubLink(candidate) != null) return true;
  }
  return false;
}

String _cleanRepoName(String value) => value.toLowerCase().endsWith('.git')
    ? value.substring(0, value.length - 4)
    : value;

Uri _apiUri(List<String> pathSegments, [Map<String, String>? query]) => Uri(
  scheme: 'https',
  host: 'api.github.com',
  pathSegments: pathSegments,
  queryParameters: query == null || query.isEmpty ? null : query,
);

/// GitHub 仓库读取器：直接调用官方 API（公开库匿名、私有库用用户本机 Token）。
class GitHubReader implements GitHubFileService {
  GitHubReader({
    String token = '',
    http.Client Function()? clientFactory,
    this.timeout = const Duration(seconds: 35),
  }) : _token = token.trim(),
       _clientFactory = clientFactory ?? http.Client.new;

  final String _token;
  final http.Client Function() _clientFactory;
  final Duration timeout;

  bool _disposed = false;
  final Map<String, _RepoInfo> _repoCache = <String, _RepoInfo>{};
  final Map<String, List<String>> _matchingRefsCache = <String, List<String>>{};
  final Map<String, List<int>> _contentsBodyCache = <String, List<int>>{};
  final Map<String, List<int>> _blobCache = <String, List<int>>{};
  int _blobCacheBytes = 0;
  static const int _kBlobCacheMaxBytes = 24 * 1024 * 1024;

  bool get hasToken => _token.isNotEmpty;

  @override
  Future<GitHubReadResult> read({
    required String url,
    String? path,
    String? ref,
    int startLine = 1,
    int startColumn = 1,
    int lineCount = kGitHubToolDefaultLines,
  }) async {
    if (_disposed) {
      throw const GitHubReadException('GitHub 读取工具已关闭');
    }
    // 允许模型在 url 里只给 owner/repo。
    final rawUrl = url.trim();
    if (rawUrl.isEmpty) {
      throw const GitHubReadException(
        '缺少 GitHub 链接或 owner/repo。示例：https://github.com/owner/repo',
      );
    }
    final link = _linkFromInput(rawUrl);
    if (link == null) {
      throw GitHubReadException(
        '无法识别 GitHub 链接：$rawUrl。支持仓库页、/tree/ 目录、/blob/ 或 /raw/ 文件、'
        'raw.githubusercontent.com 链接，或 owner/repo。',
      );
    }
    final info = await _repoInfo(link.owner, link.repo);
    final explicitRef = ref?.trim() ?? '';
    final explicitPath = path?.trim() ?? '';
    if (explicitRef.isNotEmpty || explicitPath.isNotEmpty) {
      String effectiveRef;
      String effectivePath;
      if (explicitRef.isNotEmpty && explicitPath.isNotEmpty) {
        // 模型已显式给出 ref 与 path：不再解析 URL 里的旧 ref/路径（二者可完全不同）。
        effectiveRef = explicitRef;
        effectivePath = _normalizePath(explicitPath);
      } else {
        final resolved = (await _resolveTargets(link, info)).first;
        effectiveRef = explicitRef.isNotEmpty
            ? explicitRef
            : (resolved.ref ?? info.defaultBranch);
        effectivePath = explicitPath.isNotEmpty
            ? _normalizePath(explicitPath)
            : resolved.path;
      }
      final payload = await _readAt(
        info,
        effectiveRef,
        effectivePath,
        startLine: startLine,
        startColumn: startColumn,
        lineCount: lineCount,
      );
      return GitHubReadResult(payload);
    }
    var candidates = await _resolveTargets(link, info);
    GitHubReadException? notFound;
    final tried = <String>{};
    var checkedLongerRefs = false;
    while (true) {
      for (final candidate in candidates) {
        final ref = candidate.ref ?? info.defaultBranch;
        if (!tried.add('$ref|${candidate.path}')) continue;
        try {
          final payload = await _readAt(
            info,
            ref,
            candidate.path,
            startLine: startLine,
            startColumn: startColumn,
            lineCount: lineCount,
          );
          return GitHubReadResult(payload);
        } on GitHubReadException catch (error) {
          if (error.statusCode != 404) rethrow;
          notFound = error;
        }
      }
      if (checkedLongerRefs) break;
      // 默认分支名可能是更长分支的前缀（如 main 与 main/feature），
      // 或 hex 形状的分支名被误当成 commit SHA：仅在快路径 404 后才多查一次 refs。
      if (!_usedQuickRefPath(link, info)) break;
      checkedLongerRefs = true;
      candidates = await _resolveTargets(link, info, preferLongerRef: true);
    }
    throw notFound ??
        GitHubReadException('无法在 ${info.fullName} 中解析这个 GitHub 链接的 ref/路径');
  }

  GitHubLink? _linkFromInput(String raw) {
    final link = parseGitHubLink(raw);
    if (link != null) return link;
    // 模型也可能直接传 owner/repo（可带 @ref/path 不在这里支持，调用参数用 ref/path）。
    final simple = RegExp(r'^([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$')
        .firstMatch(raw);
    if (simple == null) return null;
    final repo = _cleanRepoName(simple.group(2)!);
    if (repo.isEmpty) return null;
    return GitHubLink(
      owner: simple.group(1)!,
      repo: repo,
      kind: 'repo',
      tail: const <String>[],
    );
  }

  Future<_RepoInfo> _repoInfo(String owner, String repo) async {
    final key = '${owner.toLowerCase()}/${repo.toLowerCase()}';
    final cached = _repoCache[key];
    if (cached != null) return cached;
    final uri = _apiUri(<String>['repos', owner, repo]);
    final response = await _get(uri);
    _ensureSuccess(response, notFoundHint: _repoNotFoundHint());
    final decoded = _decodeObject(response);
    final defaultBranch = (decoded['default_branch'] ?? '').toString().trim();
    if (defaultBranch.isEmpty) {
      throw const GitHubReadException('GitHub 返回的仓库信息缺少默认分支');
    }
    final info = _RepoInfo(
      owner: owner,
      repo: repo,
      fullName: (decoded['full_name'] ?? '$owner/$repo').toString(),
      defaultBranch: defaultBranch,
    );
    _repoCache[key] = info;
    return info;
  }

  Future<List<_ResolvedPath>> _resolveTargets(
    GitHubLink link,
    _RepoInfo info, {
    bool preferLongerRef = false,
  }) async {
    if (link.tail.isEmpty) {
      return const <_ResolvedPath>[_ResolvedPath(ref: null, path: '')];
    }
    var tail = link.tail;
    String? namespace;
    if (tail.length >= 3 &&
        tail[0] == 'refs' &&
        (tail[1] == 'heads' || tail[1] == 'tags')) {
      namespace = tail[1];
      tail = tail.sublist(2);
    }
    if (tail.isEmpty) {
      throw const GitHubReadException('GitHub 链接缺少分支/标签和文件路径');
    }
    final first = tail.first;
    final rest = tail.sublist(1);
    if (first == 'HEAD' && (namespace == null || namespace == 'heads')) {
      return <_ResolvedPath>[
        _ResolvedPath(ref: info.defaultBranch, path: rest.join('/')),
      ];
    }
    // 常见路径先信默认分支 / SHA，避免每次读文件都多打两个 matching-refs 请求。
    // 若后续 Contents 404，read() 会用 preferLongerRef=true 再解析一次分支前缀。
    if (!preferLongerRef && namespace == null && first == info.defaultBranch) {
      return <_ResolvedPath>[_ResolvedPath(ref: first, path: rest.join('/'))];
    }
    if (!preferLongerRef &&
        namespace == null &&
        _looksLikeSha(first) &&
        (first.length == 40 || rest.length <= 1)) {
      return <_ResolvedPath>[_ResolvedPath(ref: first, path: rest.join('/'))];
    }
    if (namespace == null && first == info.defaultBranch && rest.isEmpty) {
      return <_ResolvedPath>[_ResolvedPath(ref: first, path: '')];
    }
    final refs = <String>[];
    if (namespace == null) {
      refs.addAll(await _matchingRefs(info, first, 'heads'));
      refs.addAll(await _matchingRefs(info, first, 'tags'));
    } else {
      refs.addAll(await _matchingRefs(info, first, namespace));
    }
    final matched = <(int, String)>[];
    for (var n = 0; n < refs.length; n++) {
      final name = refs[n];
      final parts = name.split('/');
      if (parts.length > tail.length) continue;
      var isPrefix = true;
      for (var i = 0; i < parts.length; i++) {
        if (parts[i] != tail[i]) {
          isPrefix = false;
          break;
        }
      }
      if (isPrefix) matched.add((n, name));
    }
    // 最长匹配优先；长度相同保持 heads 在 tags 前的原始顺序。
    matched.sort((a, b) {
      final byLength = b.$2.length.compareTo(a.$2.length);
      return byLength != 0 ? byLength : a.$1.compareTo(b.$1);
    });
    final seen = <String>{};
    final result = <_ResolvedPath>[];
    for (final entry in matched) {
      final name = entry.$2;
      final qualified = namespace == null ? name : 'refs/$namespace/$name';
      if (!seen.add(qualified)) continue;
      final left = tail.sublist(name.split('/').length);
      result.add(_ResolvedPath(ref: qualified, path: left.join('/')));
    }
    if (result.isNotEmpty) return result;
    if (namespace != null) {
      throw GitHubReadException(
        '无法在 ${info.fullName} 找到 refs/$namespace/$first 匹配的分支/标签',
      );
    }
    // 候选分支/标签都没有命中时，SHA 或无法识别的 ref 交给 Contents API 判断；
    // 候选读取遇到 404 会返回明确的路径提示。
    return <_ResolvedPath>[_ResolvedPath(ref: first, path: rest.join('/'))];
  }

  bool _looksLikeSha(String value) =>
      RegExp(r'^[0-9a-fA-F]{7,40}$').hasMatch(value);

  bool _usedQuickRefPath(GitHubLink link, _RepoInfo info) {
    if (link.tail.isEmpty) return false;
    final tail = link.tail;
    if (tail.length >= 3 &&
        tail[0] == 'refs' &&
        (tail[1] == 'heads' || tail[1] == 'tags')) {
      return false;
    }
    final first = tail.first;
    final rest = tail.sublist(1);
    if (first == 'HEAD') return false;
    if (first == info.defaultBranch) return true;
    return _looksLikeSha(first) && (first.length == 40 || rest.length <= 1);
  }

  Future<List<String>> _matchingRefs(
    _RepoInfo info,
    String prefix,
    String namespace,
  ) async {
    final key = '${info.fullName.toLowerCase()}|$namespace|$prefix';
    final cached = _matchingRefsCache[key];
    if (cached != null) return cached;
    final uri = _apiUri(<String>[
      'repos',
      info.owner,
      info.repo,
      'git',
      'matching-refs',
      namespace,
      ...prefix.split('/').where((part) => part.isNotEmpty),
    ]);
    final response = await _get(uri);
    final names = <String>[];
    if (response.statusCode == 401 ||
        response.statusCode == 403 ||
        response.statusCode == 429 ||
        response.statusCode >= 500) {
      _ensureSuccess(response, notFoundHint: _repoNotFoundHint());
    }
    var cacheable = false;
    if (response.statusCode == 200) {
      try {
        final decoded = jsonDecode(utf8.decode(response.bodyBytes));
        if (decoded is List) {
          cacheable = true;
          for (final item in decoded) {
            if (item is! Map) continue;
            final ref = (item['ref'] ?? '').toString();
            final prefixRef = 'refs/$namespace/';
            if (ref.startsWith(prefixRef)) {
              names.add(ref.substring(prefixRef.length));
            }
          }
        }
      } catch (_) {
        // matching-refs 只是辅助解析；响应异常时回退到首段当 ref。
      }
    }
    if (cacheable) _matchingRefsCache[key] = names;
    return names;
  }

  Future<Map<String, Object?>> _readAt(
    _RepoInfo info,
    String ref,
    String path, {
    required int startLine,
    required int startColumn,
    required int lineCount,
  }) async {
    final uri = _apiUri(
      <String>[
        'repos',
        info.owner,
        info.repo,
        'contents',
        ...path.split('/').where((part) => part.isNotEmpty),
      ],
      <String, String>{'ref': ref},
    );
    final cacheKey = uri.toString();
    final cachedBody = _contentsBodyCache[cacheKey];
    final http.Response response;
    if (cachedBody != null) {
      response = http.Response.bytes(cachedBody, 200);
    } else {
      response = await _get(uri);
      if (response.statusCode >= 200 && response.statusCode < 300) {
        _contentsBodyCache[cacheKey] = response.bodyBytes;
      }
    }
    _ensureSuccess(response, notFoundHint: _pathNotFoundHint(info, ref, path));
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes));
    } catch (error) {
      throw GitHubReadException('GitHub contents 响应不是有效 JSON：$error');
    }
    if (decoded is List) {
      return _directoryPayload(
        info,
        ref,
        path,
        decoded,
        startLine: startLine,
        lineCount: lineCount,
      );
    }
    if (decoded is! Map) {
      throw GitHubReadException(
        'GitHub contents 响应格式异常（${decoded.runtimeType}）',
      );
    }
    return _filePayload(
      info,
      ref,
      path,
      Map<String, Object?>.from(decoded),
      startLine: startLine,
      startColumn: startColumn,
      lineCount: lineCount,
    );
  }

  Map<String, Object?> _directoryPayload(
    _RepoInfo info,
    String ref,
    String path,
    List<Object?> rawEntries, {
    required int startLine,
    required int lineCount,
  }) {
    final entries = <Map<String, Object?>>[];
    for (final raw in rawEntries) {
      if (raw is! Map) continue;
      final entry = Map<String, Object?>.from(raw);
      final type = (entry['type'] ?? '').toString();
      final name = (entry['name'] ?? '').toString();
      final entryPath = (entry['path'] ?? '').toString();
      if (name.isEmpty && entryPath.isEmpty) continue;
      entries.add(<String, Object?>{
        'name': name,
        'path': entryPath,
        'type': type,
        if (entry['size'] is num) 'size_bytes': (entry['size'] as num).toInt(),
      });
    }
    final total = entries.length;
    final start = math.max(1, startLine);
    final pageSize = lineCount.clamp(1, kGitHubToolMaxDirectoryEntries);
    if (total == 0 || start > total) {
      return <String, Object?>{
        'ok': true,
        'kind': 'directory',
        'repository': info.fullName,
        'ref': ref,
        'path': path,
        'total_entries': total,
        'returned_entries': 0,
        'truncated': false,
        'has_more': false,
        'next_start_line': null,
        'next_start_column': null,
        'entries': const <Object?>[],
        'notice': total == 0 ? '目录为空' : 'start_line=$start 超出目录总条目数 $total',
      };
    }
    final startIndex = start - 1;
    final end = math.min(total, startIndex + pageSize);
    final shown = entries.sublist(startIndex, end);
    final hasMore = end < total;
    return <String, Object?>{
      'ok': true,
      'kind': 'directory',
      'repository': info.fullName,
      'ref': ref,
      'path': path,
      'total_entries': total,
      'returned_entries': shown.length,
      'start_entry': start,
      'end_entry': end,
      'truncated': hasMore,
      'has_more': hasMore,
      'next_start_line': hasMore ? end + 1 : null,
      'next_start_column': hasMore ? 1 : null,
      'entries': shown,
      if (hasMore)
        'notice':
            '目录还有条目：继续调用 github_read 并传 start_line=${end + 1}、line_count=$pageSize'
            '（对目录 start_line/line_count 表示条目序号/条数）；不要声称已列出全部目录。',
    };
  }

  Future<Map<String, Object?>> _filePayload(
    _RepoInfo info,
    String ref,
    String path,
    Map<String, Object?> meta, {
    required int startLine,
    required int startColumn,
    required int lineCount,
  }) async {
    final type = (meta['type'] ?? 'file').toString();
    final size = meta['size'] is num ? (meta['size'] as num).toInt() : null;
    final extension = _extensionOf(path);
    if (type != 'file') {
      return <String, Object?>{
        'ok': true,
        'kind': 'non_text',
        'repository': info.fullName,
        'ref': ref,
        'path': path,
        'type': type,
        'size_bytes': ?size,
        'message': 'GitHub 条目类型是 $type，不是普通文本文件；目录请用目录 URL 读取。',
      };
    }
    if (size != null && size > kGitHubMaxFileBytes) {
      throw GitHubReadException(
        '$path 大小为 ${_formatBytes(size)}，超过本工具 ${_formatBytes(kGitHubMaxFileBytes)} 的文本读取上限。',
      );
    }
    if (kGitHubBinaryExtensions.contains(extension)) {
      return <String, Object?>{
        'ok': true,
        'kind': 'binary',
        'repository': info.fullName,
        'ref': ref,
        'path': path,
        'size_bytes': size,
        'extension': extension,
        'message': '这是二进制/富媒体文件（.$extension），不能按纯文本给模型阅读；只返回元数据。',
      };
    }
    List<int> bytes;
    final encoding = (meta['encoding'] ?? '').toString();
    final content = meta['content'];
    if (encoding == 'base64' &&
        content is String &&
        content.trim().isNotEmpty) {
      try {
        bytes = base64Decode(content.replaceAll(RegExp(r'\s+'), ''));
      } catch (error) {
        throw GitHubReadException('GitHub 返回的 base64 文件内容无法解码：$error');
      }
    } else {
      final sha = (meta['sha'] ?? '').toString().trim();
      if (sha.isEmpty) {
        throw const GitHubReadException('GitHub 文件元数据缺少 sha，无法读取正文');
      }
      bytes = await _downloadBlob(info, sha);
    }
    if (bytes.length > kGitHubMaxFileBytes) {
      throw GitHubReadException(
        '$path 大小为 ${_formatBytes(bytes.length)}，超过本工具 ${_formatBytes(kGitHubMaxFileBytes)} 的文本读取上限。',
      );
    }
    if (_looksLikeBinaryBytes(bytes)) {
      return <String, Object?>{
        'ok': true,
        'kind': 'binary',
        'repository': info.fullName,
        'ref': ref,
        'path': path,
        'size_bytes': bytes.length,
        'message': '文件头是二进制格式（图片/PDF/压缩包/可执行文件等），不能按纯文本读取。',
      };
    }
    String text;
    try {
      text = utf8.decode(bytes);
    } on FormatException {
      return <String, Object?>{
        'ok': true,
        'kind': 'binary',
        'repository': info.fullName,
        'ref': ref,
        'path': path,
        'size_bytes': bytes.length,
        'message': '文件不是有效的 UTF-8 文本（可能是二进制/其他编码），不能按纯文本读取。',
      };
    }
    if (text.contains('\u0000')) {
      return <String, Object?>{
        'ok': true,
        'kind': 'binary',
        'repository': info.fullName,
        'ref': ref,
        'path': path,
        'size_bytes': bytes.length,
        'message': '文件包含 NUL 字节，判断为二进制文件，不能按纯文本读取。',
      };
    }
    if (text.startsWith('\uFEFF')) text = text.substring(1);
    if (text.startsWith('version https://git-lfs.github.com/spec/v1') &&
        text.contains('oid sha256:')) {
      return <String, Object?>{
        'ok': true,
        'kind': 'lfs_pointer',
        'repository': info.fullName,
        'ref': ref,
        'path': path,
        'size_bytes': bytes.length,
        'message':
            '这是 Git LFS 指针文件，真实大文件没有通过 GitHub Git 对象直接提供；'
            '当前不能读取其内容。',
        'content': text,
      };
    }
    var normalized = text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    var renderedFrom = 'text';
    if (extension == 'ipynb') {
      final rendered = _renderNotebook(normalized, path);
      if (rendered != null) {
        normalized = rendered;
        renderedFrom = 'ipynb';
      }
    }
    final lines = _splitLines(normalized);
    final totalLines = lines.length;
    final safeStartLine = math.max(1, startLine);
    final safeStartColumn = math.max(1, startColumn);
    final safeLineCount = lineCount.clamp(1, kGitHubToolMaxLines);
    if (totalLines == 0 || safeStartLine > totalLines) {
      return <String, Object?>{
        'ok': true,
        'kind': 'file',
        'repository': info.fullName,
        'ref': ref,
        'path': path,
        'size_bytes': bytes.length,
        'total_lines': totalLines,
        'start_line': safeStartLine,
        'start_column': safeStartColumn,
        'returned_lines': 0,
        'returned_chars': 0,
        'has_more': false,
        'next_start_line': null,
        'next_start_column': null,
        'content': '',
        'notice': totalLines == 0
            ? '文件为空'
            : 'start_line=$safeStartLine 超出总行数 $totalLines',
      };
    }
    final width = math.max(4, totalLines.toString().length);
    final buffer = StringBuffer();
    var chars = 0;
    var lineNo = safeStartLine;
    var column = safeStartColumn;
    var lastLineWritten = safeStartLine - 1;
    var lastCountedLine = -1;
    var returnedLines = 0;
    while (lineNo <= totalLines && returnedLines < safeLineCount) {
      final line = lines[lineNo - 1];
      var startOffset = math.min(column - 1, line.length);
      if (startOffset > 0 &&
          startOffset < line.length &&
          _isLowSurrogate(line.codeUnitAt(startOffset)) &&
          _isHighSurrogate(line.codeUnitAt(startOffset - 1))) {
        startOffset++;
      }
      final remaining = line.substring(startOffset);
      final prefix = '${lineNo.toString().padLeft(width)}| ';
      final separator = buffer.isEmpty ? 0 : 1;
      final available = kGitHubToolMaxChars - chars - separator - prefix.length;
      if (available <= 0) break;
      if (remaining.length <= available) {
        if (separator == 1) buffer.write('\n');
        buffer.write(prefix);
        buffer.write(remaining);
        if (lastCountedLine != lineNo) {
          lastCountedLine = lineNo;
          returnedLines++;
        }
        chars += separator + prefix.length + remaining.length;
        lastLineWritten = lineNo;
        lineNo++;
        column = 1;
        continue;
      }
      var take = math.max(0, available);
      if (take <= 0) break;
      // 不在 UTF-16 代理对中间切开 emoji/生僻字（否则两页 JSON 都会含 lone surrogate）。
      if (take > 0 && take < remaining.length) {
        final last = remaining.codeUnitAt(take - 1);
        final next = remaining.codeUnitAt(take);
        if (_isHighSurrogate(last) && _isLowSurrogate(next)) {
          take = take > 1 ? take - 1 : take + 1;
        }
      }
      if (separator == 1) buffer.write('\n');
      buffer.write(prefix);
      buffer.write(remaining.substring(0, take));
      if (lastCountedLine != lineNo) {
        lastCountedLine = lineNo;
        returnedLines++;
      }
      chars += separator + prefix.length + take;
      lastLineWritten = lineNo;
      if (take >= remaining.length) {
        lineNo++;
        column = 1;
      } else {
        // 单行本身超预算：同一行从下一列继续，绝不悄悄丢掉后半行。
        column = startOffset + take + 1;
        break;
      }
    }
    final hasMore = lineNo <= totalLines;
    final result = <String, Object?>{
      'ok': true,
      'kind': 'file',
      'repository': info.fullName,
      'ref': ref,
      'path': path,
      'extension': extension,
      'size_bytes': bytes.length,
      'total_lines': totalLines,
      'start_line': safeStartLine,
      'start_column': safeStartColumn,
      'end_line': lastLineWritten,
      'returned_lines': returnedLines,
      'returned_chars': chars,
      'has_more': hasMore,
      'next_start_line': hasMore ? lineNo : null,
      'next_start_column': hasMore ? column : null,
      'content': buffer.toString(),
      if (renderedFrom == 'ipynb')
        'rendered_from': 'ipynb（只渲染 cell 的代码/Markdown，省略输出）',
      if (hasMore)
        'notice':
            '还有内容：继续调用 github_read，使用 next_start_line='
            '${hasMore ? lineNo : ''}、next_start_column=${hasMore ? column : ''}；'
            '不要声称已读完。',
    };
    return result;
  }

  Future<List<int>> _downloadBlob(_RepoInfo info, String sha) async {
    final cached = _blobCache.remove(sha);
    if (cached != null) {
      _blobCache[sha] = cached;
      return cached;
    }
    final uri = _apiUri(<String>[
      'repos',
      info.owner,
      info.repo,
      'git',
      'blobs',
      sha,
    ]);
    final response = await _get(uri, accept: 'application/vnd.github.raw+json');
    _ensureSuccess(
      response,
      notFoundHint: _pathNotFoundHint(info, 'blob:$sha', ''),
    );
    final bytes = response.bodyBytes;
    if (bytes.length <= _kBlobCacheMaxBytes) {
      while (_blobCache.isNotEmpty &&
          _blobCacheBytes + bytes.length > _kBlobCacheMaxBytes) {
        final oldestKey = _blobCache.keys.first;
        final removed = _blobCache.remove(oldestKey);
        if (removed != null) _blobCacheBytes -= removed.length;
      }
      _blobCache[sha] = bytes;
      _blobCacheBytes += bytes.length;
    }
    return bytes;
  }

  Future<http.Response> _get(
    Uri uri, {
    String accept = 'application/vnd.github+json',
  }) async {
    final headers = <String, String>{
      'accept': accept,
      'x-github-api-version': '2022-11-28',
      'user-agent': 'Keepsake-GitHub-Reader',
    };
    if (_token.isNotEmpty) headers['authorization'] = 'Bearer $_token';
    final client = _clientFactory();
    try {
      return await client.get(uri, headers: headers).timeout(timeout);
    } on TimeoutException {
      throw const GitHubReadException('连接 GitHub 超时，请检查网络后重试');
    } on http.ClientException catch (error) {
      throw GitHubReadException('连接 GitHub 失败：${error.message}');
    } catch (error) {
      throw GitHubReadException('连接 GitHub 失败：$error');
    } finally {
      client.close();
    }
  }

  void _ensureSuccess(http.Response response, {required String notFoundHint}) {
    final status = response.statusCode;
    if (status >= 200 && status < 300) return;
    String? apiMessage;
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map && decoded['message'] != null) {
        apiMessage = decoded['message'].toString();
      }
    } catch (_) {}
    if (status == 401) {
      throw GitHubReadException(
        'GitHub 返回 401：GitHub 访问令牌无效或已过期。请到 $kGitHubTokenSettingPath 更新令牌。',
        statusCode: status,
      );
    }
    if (status == 404) {
      if ((apiMessage ?? '').toLowerCase().contains('repository is empty')) {
        throw GitHubReadException(
          'GitHub 返回 404：${apiMessage!.trim()}（空仓库还没有任何文件/提交）。',
          statusCode: status,
        );
      }
      throw GitHubReadException(notFoundHint, statusCode: status);
    }
    if (status == 403 || status == 429) {
      final remaining = response.headers['x-ratelimit-remaining'];
      final resetRaw = response.headers['x-ratelimit-reset'];
      DateTime? reset;
      final seconds = int.tryParse(resetRaw ?? '');
      if (seconds != null) {
        reset = DateTime.fromMillisecondsSinceEpoch(
          seconds * 1000,
          isUtc: true,
        ).toLocal();
      }
      final lowerMessage = (apiMessage ?? '').toLowerCase();
      final isRateLimit =
          status == 429 ||
          remaining == '0' ||
          response.headers.containsKey('retry-after') ||
          lowerMessage.contains('rate limit');
      if (isRateLimit) {
        final quota = _token.isEmpty ? '匿名请求额度' : '当前 GitHub Token 的额度';
        final retryAfter = response.headers['retry-after'];
        final exhausted = remaining == '0' || status == 429;
        final when = reset == null
            ? ''
            : '，额度预计 ${reset.hour.toString().padLeft(2, '0')}:${reset.minute.toString().padLeft(2, '0')} 重置';
        final hint = _token.isEmpty
            ? '可在 $kGitHubTokenSettingPath填入任意只读 PAT 提高额度（匿名每小时 60 次，带 Token 每小时 5000 次）。'
            : '请稍后再试，或检查该 Token 的额度/权限。';
        final reason = exhausted
            ? '$quota已用完$when'
            : '触发次级限流${retryAfter == null ? '' : '（Retry-After=$retryAfter 秒）'}';
        throw GitHubReadException(
          'GitHub API 限流（$reason）。$hint',
          statusCode: status,
        );
      }
      throw GitHubReadException(
        'GitHub 返回 403（无权限或访问受限）${apiMessage == null ? '' : '：$apiMessage'}。'
        '如果是私有仓库，请确认 $kGitHubTokenSettingPath 里的 Token 有 Contents: Read 权限。',
        statusCode: status,
      );
    }
    final detail = apiMessage == null || apiMessage.trim().isEmpty
        ? ''
        : '：$apiMessage';
    throw GitHubReadException(
      'GitHub 返回 HTTP $status$detail',
      statusCode: status,
    );
  }

  String _repoNotFoundHint() {
    if (_token.isEmpty) {
      return 'GitHub 返回 404：仓库不存在，或者它是私有仓库。'
          '如果这是私有仓库，请让用户在 $kGitHubTokenSettingPath 填入有读取权限的 GitHub Token 后再试；'
          '不要在聊天里索要或复述 Token。';
    }
    return 'GitHub 返回 404：仓库/路径不存在，或当前 Token 没有访问权限。'
        '请检查仓库名，或让用户确认 $kGitHubTokenSettingPath 的 Token 有 Contents: Read 权限。';
  }

  String _pathNotFoundHint(_RepoInfo info, String ref, String path) {
    final where = path.isEmpty ? info.fullName : '${info.fullName}@$ref:$path';
    return 'GitHub 返回 404：$where 不存在（可能是分支/标签、路径不存在，或当前 Token 看不到）。'
        '如果是私有仓库或权限不足，请让用户检查 $kGitHubTokenSettingPath；不要在聊天里索要 Token。';
  }

  Map<String, Object?> _decodeObject(http.Response response) {
    try {
      final decoded = jsonDecode(utf8.decode(response.bodyBytes));
      if (decoded is Map) return Map<String, Object?>.from(decoded);
    } catch (_) {}
    throw const GitHubReadException('GitHub 返回的不是有效 JSON 对象');
  }

  @override
  void dispose() {
    _disposed = true;
    _repoCache.clear();
    _matchingRefsCache.clear();
    _contentsBodyCache.clear();
    _blobCache.clear();
    _blobCacheBytes = 0;
  }
}

class _RepoInfo {
  const _RepoInfo({
    required this.owner,
    required this.repo,
    required this.fullName,
    required this.defaultBranch,
  });

  final String owner;
  final String repo;
  final String fullName;
  final String defaultBranch;
}

class _ResolvedPath {
  const _ResolvedPath({required this.ref, required this.path});

  final String? ref;
  final String path;
}

String _normalizePath(String raw) {
  final parts = raw.replaceAll('\\', '/').split('/');
  final out = <String>[];
  for (final part in parts) {
    if (part.isEmpty || part == '.') continue;
    if (part == '..') {
      throw const GitHubReadException('仓库路径不允许包含 ..');
    }
    out.add(part);
  }
  return out.join('/');
}

String _extensionOf(String path) {
  final base = path.split('/').last;
  final dot = base.lastIndexOf('.');
  if (dot <= 0 || dot == base.length - 1) return '';
  return base.substring(dot + 1).toLowerCase();
}

List<String> _splitLines(String text) {
  if (text.isEmpty) return const <String>[];
  final lines = text.split('\n');
  if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
  return lines;
}

bool _isHighSurrogate(int codeUnit) => codeUnit >= 0xD800 && codeUnit <= 0xDBFF;

bool _isLowSurrogate(int codeUnit) => codeUnit >= 0xDC00 && codeUnit <= 0xDFFF;

String _formatBytes(int bytes) {
  if (bytes >= 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB';
  }
  if (bytes >= 1024) return '${(bytes / 1024).toStringAsFixed(1)} KiB';
  return '$bytes B';
}

bool _startsWithBytes(List<int> bytes, List<int> prefix) {
  if (bytes.length < prefix.length) return false;
  for (var i = 0; i < prefix.length; i++) {
    if (bytes[i] != prefix[i]) return false;
  }
  return true;
}

/// 常见二进制魔数；扩展名可能缺失/撒谎，不能只依赖后缀。
bool _looksLikeBinaryBytes(List<int> bytes) =>
    _startsWithBytes(bytes, const <int>[0x89, 0x50, 0x4e, 0x47]) ||
    _startsWithBytes(bytes, const <int>[0xff, 0xd8, 0xff]) ||
    _startsWithBytes(bytes, const <int>[0x47, 0x49, 0x46, 0x38]) ||
    _startsWithBytes(bytes, const <int>[0x25, 0x50, 0x44, 0x46]) ||
    _startsWithBytes(bytes, const <int>[0x50, 0x4b, 0x03, 0x04]) ||
    _startsWithBytes(bytes, const <int>[0x1f, 0x8b, 0x08]) ||
    _startsWithBytes(bytes, const <int>[0x7f, 0x45, 0x4c, 0x46]) ||
    _startsWithBytes(bytes, const <int>[0xd0, 0xcf, 0x11, 0xe0]) ||
    _startsWithBytes(bytes, const <int>[0xca, 0xfe, 0xba, 0xbe]) ||
    (bytes.length >= 12 &&
        _startsWithBytes(bytes, const <int>[0x52, 0x49, 0x46, 0x46]) &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50);

String? _renderNotebook(String raw, String path) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return null;
    final cells = decoded['cells'];
    if (cells is! List) return null;
    final output = StringBuffer();
    output.writeln('# Notebook: $path');
    output.writeln('# ${cells.length} cells · outputs omitted');
    for (var i = 0; i < cells.length; i++) {
      final rawCell = cells[i];
      if (rawCell is! Map) continue;
      final cell = Map<String, Object?>.from(rawCell);
      final cellType = (cell['cell_type'] ?? 'raw').toString();
      final source = cell['source'];
      final text = source is List
          ? source.map((part) => part.toString()).join()
          : (source ?? '').toString();
      output.writeln();
      output.writeln('## Cell ${i + 1} · $cellType');
      output.writeln(text.trimRight());
      final outputs = cell['outputs'];
      if (cellType == 'code' && outputs is List && outputs.isNotEmpty) {
        output.writeln('<!-- ${outputs.length} output(s) omitted -->');
      }
    }
    return output.toString();
  } catch (_) {
    return null;
  }
}

const Set<String> kGitHubBinaryExtensions = <String>{
  'png',
  'jpg',
  'jpeg',
  'gif',
  'webp',
  'bmp',
  'ico',
  'tif',
  'tiff',
  'avif',
  'pdf',
  'doc',
  'docx',
  'xls',
  'xlsx',
  'ppt',
  'pptx',
  'odt',
  'ods',
  'odp',
  'zip',
  'gz',
  'tgz',
  'bz2',
  'xz',
  '7z',
  'rar',
  'tar',
  'jar',
  'war',
  'apk',
  'aab',
  'ipa',
  'exe',
  'dll',
  'so',
  'dylib',
  'bin',
  'o',
  'a',
  'class',
  'pyc',
  'mp3',
  'wav',
  'ogg',
  'flac',
  'm4a',
  'aac',
  'mp4',
  'mov',
  'avi',
  'mkv',
  'webm',
  'ttf',
  'otf',
  'woff',
  'woff2',
  'eot',
  'sqlite',
  'db',
  'wasm',
};
