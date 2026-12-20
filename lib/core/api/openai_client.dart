/// Keepsake（留声）— OpenAI 兼容聊天客户端。
///
/// 协议证据（`reports/apk/http-api.md` §3/§4）：`POST {base}/chat/completions`、
/// `Authorization: Bearer`、SSE `data:` + `[DONE]`、
/// `choices[0].delta.content` / `delta.reasoning_content` / `finish_reason` /
/// `usage`、`stream_options.include_usage`；非流式回退文案
/// 「无法解析非流式响应」「意外的响应类型：」。
///
/// 符号证据：`OpenAiClient`、`openAiMessagesFromAnthropic`、`get:chatUrl`、
/// `get:modelsUrl`、`ensureReasoning`。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../chat/attachments.dart' show Attachment;
import '../github/github_reader.dart';
import '../search/web_search.dart';
import '../usage/usage.dart';
import 'chat_backend.dart';
import 'kado_ad_filter.dart';
import 'model_list.dart' show fetchProviderModels, modelsUrlOf;
import 'provider_models.dart' show isKadoProvider, kKadoMaxRequestBodyBytes;
import 'sse.dart';

/// OpenAI 兼容客户端。
class OpenAiClient extends HttpChatBackend {
  OpenAiClient({
    required super.provider,
    super.clientFactory,
    super.timeout,
    WebSearchService? webSearchService,
    GitHubFileService? githubService,
  }) : _injectedSearch = webSearchService,
       _injectedGitHub = githubService;

  /// 测试注入口；不传时用 DeepSeek 官方 Search / Fetch API。
  final WebSearchService? _injectedSearch;

  /// 测试注入口；不传时按 `request.githubToken` 创建真实 GitHubReader。
  final GitHubFileService? _injectedGitHub;

  /// `POST {base}/chat/completions`。
  @override
  String get chatUrl {
    final base = normalizedBase;
    if (base.toLowerCase().endsWith('/chat/completions')) return base;
    return '$base/chat/completions';
  }

  /// `GET {base}/models`。
  @override
  String get modelsUrl => modelsUrlOf(normalizedBase);

  /// 拉取真实模型列表。
  @override
  Future<List<ProviderModel>> listModels() async {
    final client = openClient();
    try {
      return await fetchProviderModels(
        baseUrl: normalizedBase,
        apiKey: apiKey,
        kind: provider.kind,
        client: client,
        timeout: defaultTimeout,
      );
    } finally {
      releaseClient(client);
    }
  }

  // -------------------------------------------------------------------
  // 请求体
  // -------------------------------------------------------------------

  /// 组装 `POST /chat/completions` 的 JSON body。
  ///
  /// 支持的 key：`model`、`messages`（含 `reasoning_content` 与 `file`
  /// content block）、`stream`、`max_tokens`、`thinking{type}`、
  /// `reasoning_effort`、`stop`、`tools`、`stream_options.include_usage`。
  Map<String, Object?> buildRequestBody(ChatRequest request) {
    final body = _baseBody(request, _buildMessages(request));
    // Kado 的 web_search 是服务端自动执行的；只有其它平台的旧路径才声明
    // DeepSeek 专属服务端工具。
    if (request.search && !_isKadoProvider) {
      // 非 DeepSeek 平台仍走服务端工具（老路径）。
      body['tools'] = _openAiTools();
    }
    return body;
  }

  /// 请求体公共部分（模型、messages、流式开关、思考、`max_tokens`、metadata）。
  Map<String, Object?> _baseBody(
    ChatRequest request,
    List<Map<String, Object?>> messages,
  ) {
    final model = request.modelName;
    if (model.isEmpty) {
      throw ApiError('先填一个模型名', kind: ApiErrorKind.parse);
    }
    final body = <String, Object?>{
      'model': model,
      'messages': messages,
      'stream': true,
      'stream_options': <String, Object?>{'include_usage': true},
    };
    final maxTokens = request.maxTokens;
    if (maxTokens != null && maxTokens > 0) {
      body['max_tokens'] = maxTokens;
    }
    if (_isKadoProvider) {
      // Kado 文档：商业 Workspace API Key 的每个请求必须带稳定、非 PII 的
      // safety_identifier；用本机平台实例的随机 id 加固定前缀，跨会话稳定。
      body['safety_identifier'] = _kadoSafetyIdentifier;
      // Kado 明确拒绝 DeepSeek 的 `thinking` 字段（unrecognized_request_argument），
      // 思考开关改用标准 OpenAI `reasoning_effort`；关闭时不发任何思考字段。
      if (request.thinking) {
        final effort = thinkingEffortOf(request.thinkingLevel);
        if (effort != null) body['reasoning_effort'] = effort;
      }
    } else {
      ensureReasoning(
        body,
        enabled: request.thinking,
        thinkingLevel: request.thinkingLevel,
      );
    }
    final stop = request.stop;
    if (stop != null && stop.isNotEmpty) {
      body['stop'] = stop;
    }
    final metadata = request.metadata;
    if (metadata != null && metadata.isNotEmpty) {
      body['metadata'] = metadata;
    }
    return body;
  }

  /// 历史轮 + system + 附件 → Chat Completions `messages`。
  List<Map<String, Object?>> _buildMessages(ChatRequest request) {
    final messages = <Map<String, Object?>>[];
    // v0.4.47：附件跟着**各自那条 user 消息**走，而不是只挂最后一条。
    // 只挂最后一条时，历史轮的图片下一轮就从请求里消失了（模型「不记得发过图」）。
    final attachedFileIds = <String>{};
    final inlineImageIds = <String>{};
    int? lastUserIndex;
    final system = request.effectiveSystemPrompt;
    if (system.isNotEmpty) {
      messages.add(<String, Object?>{'role': 'system', 'content': system});
    }
    for (final turn in request.messages) {
      final content = turn.content;
      if (content.trim().isEmpty && !turn.isUser) continue;
      final message = <String, Object?>{
        'role': _wireRole(turn.role),
        'content': content,
      };
      // 带 tools 的请求必须回传历史轮的 reasoning_content，否则官方 400；
      // 不带 tools 时该字段被官方忽略，所以只在搜索（tools）时回传。
      final reasoning = turn.reasoningContent?.trim() ?? '';
      if ((request.search || request.readGitHub) &&
          turn.isAssistant &&
          reasoning.isNotEmpty) {
        message['reasoning_content'] = reasoning;
      }
      if (turn.isUser) {
        final own = _isKadoProvider
            ? _kadoImageBlocksOf(turn.attachments, inlineImageIds)
            : _fileBlocksOf(turn.attachments, attachedFileIds);
        if (own.isNotEmpty) {
          message['content'] = <Map<String, Object?>>[
            if (content.trim().isNotEmpty)
              <String, Object?>{'type': 'text', 'text': content},
            ...own,
          ];
        }
      }
      messages.add(message);
      if (turn.isUser) lastUserIndex = messages.length - 1;
    }
    // 兜底：request.attachments 没随历史轮带来（非 DB 路径）时，仍挂到最后一条 user。
    _appendFileBlocks(
      messages,
      _isKadoProvider
          ? _kadoImageBlocksOf(request.attachments, inlineImageIds)
          : _fileBlocksOf(request.attachments, attachedFileIds),
      lastUserIndex,
    );
    return messages;
  }

  Map<String, String> _requestHeaders({bool disableKadoWebSearch = false}) {
    final headers = <String, String>{
      'content-type': 'application/json',
      'accept': sseContentType,
    };
    final key = apiKey.trim();
    if (key.isNotEmpty) headers['authorization'] = 'Bearer $key';
    if (_isKadoProvider && disableKadoWebSearch) {
      headers['x-kado-web-search'] = 'off';
    }
    return headers;
  }

  // -------------------------------------------------------------------
  // 流式请求
  // -------------------------------------------------------------------

  /// 发起流式请求。
  ///
  /// 用显式 [StreamController] 而不是 `async*`：`await subscription.cancel()`
  /// 在 `async*` 生成器卡在 pending await 时**不会完成**（Dart 取消不会打断
  /// await），而且取消后再断流会把 `SseInterruptedException` 变成未捕获错误。
  /// 这里取消回调同步关掉 HTTP client 并置位 `isCancelled`，
  /// 取消 future 立即完成；迟到事件/错误按「已取消」静默丢弃。
  @override
  Stream<ChatEvent> streamChat(ChatRequest request) {
    final client = openClient();
    late final StreamController<ChatEvent> controller;
    controller = StreamController<ChatEvent>(
      onListen: () => unawaited(
        _usesClientTools(request)
            ? _pumpClientTools(request, controller, client)
            : _pump(request, controller, client),
      ),
      // 同步 abort：cancel() 里没有 await，返回的 future 已立即完成。
      onCancel: () => unawaited(cancel()),
    );
    return controller.stream;
  }

  // -------------------------------------------------------------------
  // 客户端联网工具（DeepSeek Search / Fetch API）
  // -------------------------------------------------------------------

  /// 联网改为**客户端 function 工具**：模型自己决定搜什么，App 调外部
  /// Search / Fetch API（`$kMaxToolRounds` 轮以内）。
  ///
  /// 为什么不用服务端工具：一旦声明 `deepseek_web_search` / `deepseek_read_url`，
  /// 请求就进入 DeepSeek 的扩展模式，**当前这一轮最后一条 user 消息被限制在
  /// 32768 tokens**（2026-11-25 实测：385K tokens 的 PDF 直接 400）。
  static const String _kClientToolSearch = 'web_search';
  static const String _kClientToolReadUrl = 'read_url';
  static const String _kClientToolGitHub = 'github_read';
  static const int _kMaxToolRounds = 4;
  static const int _kMaxToolRoundsWithGitHub = 10;
  static const int _kToolResultMaxChars = 12000;

  bool get _isDeepSeekProvider =>
      normalizedBase.toLowerCase().contains('api.deepseek.com');

  bool get _isKadoProvider => isKadoProvider(provider);

  /// 稳定、非 PII 的每用户标识（长度限制 4–128；本机平台 id 是随机 UUID）。
  String get _kadoSafetyIdentifier {
    final raw = provider.id.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    final candidate = 'keepsake_${raw.isEmpty ? 'local_user' : raw}';
    return candidate.length <= 128 ? candidate : candidate.substring(0, 128);
  }

  /// 外部搜索服务的 Key：只有 DeepSeek 平台才复用平台 Key。
  String get _searchFallbackKey => _isDeepSeekProvider ? apiKey : '';

  bool _usesClientSearch(ChatRequest request) {
    if (!request.search) return false;
    final config = request.webSearch;
    if (config == null || !config.isExternal) return false;
    // 外部服务没配好（缺地址/Key）时退回服务端免费工具，而不是直接报错。
    final base = config.effectiveBaseUrl;
    final key = config.effectiveApiKey(_searchFallbackKey);
    return base.isNotEmpty && key.isNotEmpty;
  }

  /// 外部搜索客户端工具，或 GitHub 仓库读取工具。
  bool _usesClientTools(ChatRequest request) =>
      _usesClientSearch(request) || request.readGitHub;

  Future<void> _pumpClientTools(
    ChatRequest request,
    StreamController<ChatEvent> controller,
    http.Client client,
  ) async {
    final wantsSearch = _usesClientSearch(request);
    final config =
        request.webSearch ??
        const WebSearchConfig(mode: WebSearchMode.external);
    final injected = _injectedSearch;
    WebSearchService? search;
    if (wantsSearch) {
      search =
          injected ??
          webSearchServiceFor(config, fallbackApiKey: _searchFallbackKey);
      if (search == null && !request.readGitHub) {
        // 外部搜索配置失效且没有 GitHub 工具需求；退回旧的服务端工具路径。
        await _pump(request, controller, client);
        return;
      }
    }
    final injectedGitHub = _injectedGitHub;
    GitHubFileService? github;
    if (request.readGitHub) {
      github =
          injectedGitHub ?? GitHubReader(token: request.githubToken.trim());
    }
    try {
      final messages = _buildMessages(request);
      final maxRounds = request.readGitHub
          ? _kMaxToolRoundsWithGitHub
          : _kMaxToolRounds;
      for (var round = 0; round < maxRounds; round++) {
        if (isCancelled || controller.isClosed) return;
        // 最后一轮不再给工具：强制模型基于已有结果作答，避免轮数用尽没正文。
        final allowTools = round < maxRounds - 1;
        final result = await _sendRound(
          request,
          client,
          messages,
          controller,
          allowTools: allowTools,
          withSearch: search != null,
          withReadUrl: search?.supportsFetch ?? false,
          withGitHub: github != null,
          // 只有客户端自己声明了 web_search（外部搜索）时才需要关掉 Kado
          // 内置搜索；GitHub-only 轮且用户开着联网时，让 Kado 内置搜索照常工作。
          disableKadoWebSearch: !request.search || search != null,
        );
        if (isCancelled || controller.isClosed) return;
        if (!result.wantsTools) {
          controller.add(Done(finishReason: result.finishReason));
          return;
        }
        // 最后一轮没有向模型声明工具；即使它仍返回 tool_calls 也不能再执行，
        // 否则会多打一次外部/GitHub 请求并浪费额度。
        if (!allowTools) {
          if (!controller.isClosed) {
            controller.add(const Done(finishReason: 'max_tool_rounds'));
          }
          return;
        }
        final calls = result.toolCalls;
        final assistant = <String, Object?>{
          'role': 'assistant',
          'content': result.text.isEmpty ? null : result.text,
          'tool_calls': <Map<String, Object?>>[
            for (final call in calls)
              <String, Object?>{
                'id': call.id,
                'type': 'function',
                'function': <String, Object?>{
                  'name': call.name,
                  'arguments': call.arguments.toString(),
                },
              },
          ],
        };
        // 思考模式下带 tools 的请求必须回传 reasoning_content（官方要求）。
        if (request.thinking && result.reasoning.trim().isNotEmpty) {
          assistant['reasoning_content'] = result.reasoning;
        }
        messages.add(assistant);
        for (final call in calls) {
          final content = await _executeToolCall(
            call,
            search,
            github,
            controller,
            count: config.count,
          );
          if (isCancelled || controller.isClosed) return;
          messages.add(<String, Object?>{
            'role': 'tool',
            'tool_call_id': call.id,
            'content': content,
          });
        }
      }
      // 轮数用尽：把最后一轮的回答当作结束，避免死循环。
      if (!controller.isClosed) {
        controller.add(Done(finishReason: 'max_tool_rounds'));
      }
    } on ApiError catch (error, stackTrace) {
      _report(controller, error, stackTrace);
    } on SseInterruptedException catch (error, stackTrace) {
      _report(controller, HttpChatBackend.interruptedError(error), stackTrace);
    } on TimeoutException catch (error, stackTrace) {
      _report(controller, ApiError.timeout(error), stackTrace);
    } on http.ClientException catch (error, stackTrace) {
      _report(controller, ApiError.network(error), stackTrace);
    } catch (error, stackTrace) {
      _report(controller, ApiError.network(error), stackTrace);
    } finally {
      // 测试注入的 service 由调用方负责释放。
      if (injected == null) search?.dispose();
      if (injectedGitHub == null) github?.dispose();
      releaseClient(client);
      if (!controller.isClosed) unawaited(controller.close());
    }
  }

  Future<_RoundResult> _sendRound(
    ChatRequest request,
    http.Client client,
    List<Map<String, Object?>> messages,
    StreamController<ChatEvent> controller, {
    bool allowTools = true,
    bool withSearch = true,
    bool withReadUrl = true,
    bool withGitHub = false,
    bool disableKadoWebSearch = true,
  }) async {
    final body = _baseBody(request, messages);
    // 最后一轮不带工具：让模型必须给正文，而不是继续无限搜索。
    if (allowTools) {
      final tools = _clientTools(
        withSearch: withSearch,
        withReadUrl: withReadUrl,
        withGitHub: withGitHub,
      );
      // GitHub 工具把请求带进客户端 function-tool 循环，但其它平台（如 DeepSeek
      // 官方）原本在“服务端搜索”模式下声明的内置搜索工具不能因此丢失。
      if (!withSearch && request.search && !_isKadoProvider) {
        tools.addAll(_openAiTools());
      }
      body['tools'] = tools;
    }
    final httpRequest = http.Request('POST', _parseChatUri())
      ..headers.addAll(
        _requestHeaders(disableKadoWebSearch: disableKadoWebSearch),
      )
      ..body = _encodeRequestBody(body);
    final response = await sendStreamed(
      client,
      httpRequest,
      timeout: request.timeout,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final errorBody = await response.stream.bytesToString();
      throw apiErrorFromStatus(response.statusCode, errorBody);
    }
    if (isCancelled || controller.isClosed) {
      return const _RoundResult(
        text: '',
        reasoning: '',
        toolCalls: <_ToolCall>[],
      );
    }
    final contentType = response.headers['content-type'];
    if (!HttpChatBackend.isEventStreamContentType(contentType)) {
      final text = await response.stream.bytesToString();
      return _roundFromNonStream(text, controller);
    }
    return _roundFromSse(response.stream, controller);
  }

  /// 解析一轮 SSE：累积正文 / 思考 / `tool_calls` 分片，并实时把增量发给 UI。
  Future<_RoundResult> _roundFromSse(
    Stream<List<int>> stream,
    StreamController<ChatEvent> controller,
  ) async {
    final text = StringBuffer();
    final reasoning = StringBuffer();
    final calls = <int, _ToolCall>{};
    final adFilter = _isKadoProvider ? KadoAdFilter() : null;
    String? finishReason;
    var sawAny = false;
    await for (final event in parseSse(
      stream,
      isTerminator: isOpenAiTerminator,
      interruptedMessage: sseInterruptedMessage,
    )) {
      if (isCancelled) break;
      if (event.isDone) break;
      final json = event.json;
      if (json == null) continue;
      sawAny = true;
      final errorNode = json['error'];
      if (errorNode != null) {
        final detail =
            extractApiErrorDetail(
              jsonEncode(<String, Object?>{'error': errorNode}),
            ) ??
            errorNode.toString();
        throw ApiError(detail, kind: ApiErrorKind.http);
      }
      final choices = json['choices'];
      if (choices is List && choices.isNotEmpty && choices.first is Map) {
        final choice = Map<String, Object?>.from(choices.first as Map);
        final deltaNode = choice['delta'] ?? choice['message'];
        if (deltaNode is Map) {
          final delta = Map<String, Object?>.from(deltaNode);
          final reasoningDelta =
              delta['reasoning_content'] ?? delta['reasoning'];
          if (reasoningDelta is String && reasoningDelta.isNotEmpty) {
            reasoning.write(reasoningDelta);
            if (!controller.isClosed) {
              controller.add(ThinkingDelta(reasoningDelta));
            }
          }
          final content = delta['content'];
          if (content is String && content.isNotEmpty) {
            final safe = adFilter?.add(content) ?? content;
            if (safe.isNotEmpty) {
              text.write(safe);
              if (!controller.isClosed) controller.add(TextDelta(safe));
            }
          } else if (content is List) {
            for (final part in content) {
              final partText = _contentPartText(part);
              if (partText.isEmpty) continue;
              final safe = adFilter?.add(partText) ?? partText;
              if (safe.isNotEmpty) {
                text.write(safe);
                if (!controller.isClosed) controller.add(TextDelta(safe));
              }
            }
          }
          final toolDeltas = delta['tool_calls'];
          if (toolDeltas is List) {
            for (final raw in toolDeltas) {
              if (raw is! Map) continue;
              final map = Map<String, Object?>.from(raw);
              final index = map['index'] is num
                  ? (map['index'] as num).toInt()
                  : calls.length;
              final call = calls.putIfAbsent(index, () => _ToolCall());
              final id = map['id'];
              if (id is String && id.trim().isNotEmpty) call.id = id.trim();
              final function = map['function'];
              if (function is Map) {
                final name = function['name'];
                if (name is String && name.trim().isNotEmpty) {
                  final fragment = name.trim();
                  if (call.name.isEmpty) {
                    call.name = fragment;
                  } else if (call.name != fragment) {
                    call.name += fragment;
                  }
                }
                final arguments = function['arguments'];
                if (arguments is String) call.arguments.write(arguments);
              }
            }
          }
        }
        final reason = choice['finish_reason'];
        if (reason != null) finishReason = reason.toString();
      }
      final usage = parseUsage(json);
      if (usage != null && !controller.isClosed) controller.add(Usage(usage));
    }
    if (!sawAny) {
      throw ApiError(kUnparsableNonStreamMessage, kind: ApiErrorKind.parse);
    }
    if (adFilter != null && !isCancelled) {
      final tail = adFilter.finish();
      if (tail.isNotEmpty) {
        text.write(tail);
        if (!controller.isClosed) controller.add(TextDelta(tail));
      }
    }
    return _RoundResult(
      text: text.toString(),
      reasoning: reasoning.toString(),
      toolCalls: _orderedCalls(calls),
      finishReason: finishReason,
    );
  }

  /// 非流式回退（平台忽略 `stream: true` 时）。
  _RoundResult _roundFromNonStream(
    String body,
    StreamController<ChatEvent> controller,
  ) {
    final json = HttpChatBackend.decodeJsonObject(body);
    final errorNode = json['error'];
    if (errorNode != null) {
      throw ApiError(
        extractApiErrorDetail(body) ?? errorNode.toString(),
        kind: ApiErrorKind.http,
      );
    }
    final choices = json['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) {
      throw ApiError(kUnparsableNonStreamMessage, kind: ApiErrorKind.parse);
    }
    final choice = Map<String, Object?>.from(choices.first as Map);
    final messageNode = choice['message'] ?? choice['delta'];
    final text = StringBuffer();
    final reasoning = StringBuffer();
    final calls = <_ToolCall>[];
    if (messageNode is Map) {
      final message = Map<String, Object?>.from(messageNode);
      final reasoningDelta =
          message['reasoning_content'] ?? message['reasoning'];
      if (reasoningDelta is String && reasoningDelta.isNotEmpty) {
        reasoning.write(reasoningDelta);
        if (!controller.isClosed) controller.add(ThinkingDelta(reasoningDelta));
      }
      final content = message['content'];
      final rawContent = StringBuffer();
      if (content is String && content.isNotEmpty) {
        rawContent.write(content);
      } else if (content is List) {
        for (final part in content) {
          final partText = _contentPartText(part);
          if (partText.isEmpty) continue;
          rawContent.write(partText);
        }
      }
      final safeContent = _isKadoProvider
          ? KadoAdFilter.sanitize(rawContent.toString())
          : rawContent.toString();
      if (safeContent.isNotEmpty) {
        text.write(safeContent);
        if (!controller.isClosed) controller.add(TextDelta(safeContent));
      }
      final toolCalls = message['tool_calls'];
      if (toolCalls is List) {
        for (final raw in toolCalls) {
          if (raw is! Map) continue;
          final map = Map<String, Object?>.from(raw);
          final call = _ToolCall();
          final id = map['id'];
          if (id is String) call.id = id.trim();
          final function = map['function'];
          if (function is Map) {
            final name = function['name'];
            if (name is String) call.name = name.trim();
            final arguments = function['arguments'];
            if (arguments is String) call.arguments.write(arguments);
          }
          calls.add(call);
        }
      }
    }
    final usage = parseUsage(json);
    if (usage != null && !controller.isClosed) controller.add(Usage(usage));
    return _RoundResult(
      text: text.toString(),
      reasoning: reasoning.toString(),
      toolCalls: _normalizeToolCalls(calls),
      finishReason: choice['finish_reason']?.toString(),
    );
  }

  static List<_ToolCall> _orderedCalls(Map<int, _ToolCall> calls) {
    final indexes = calls.keys.toList()..sort();
    return _normalizeToolCalls(<_ToolCall>[
      for (final index in indexes) calls[index]!,
    ]);
  }

  /// 补齐缺失/重复的 tool_call id 与缺失的函数名（流式与非流式共用）。
  static List<_ToolCall> _normalizeToolCalls(List<_ToolCall> calls) {
    final usedIds = <String>{};
    var nextId = 1;
    for (final call in calls) {
      if (call.name.isEmpty) call.name = _kClientToolSearch;
      if (call.id.isEmpty || usedIds.contains(call.id)) {
        while (usedIds.contains('call_$nextId')) {
          nextId++;
        }
        call.id = 'call_$nextId';
      }
      usedIds.add(call.id);
      nextId++;
    }
    return calls;
  }

  /// 执行一个工具调用并把结果回填给模型（失败也回填，让模型自己兜底）。
  Future<String> _executeToolCall(
    _ToolCall call,
    WebSearchService? search,
    GitHubFileService? github,
    StreamController<ChatEvent> controller, {
    int count = 8,
  }) async {
    final args = _toolArguments(call.arguments.toString());
    if (call.name == _kClientToolGitHub) {
      if (github == null) return '当前请求没有启用 GitHub 读取工具。';
      return _executeGitHubToolCall(args, github);
    }
    if (call.name == _kClientToolSearch) {
      final searchService = search;
      if (searchService == null) return '当前请求没有启用外部联网搜索工具。';
      final query = (args['query'] ?? '').toString().trim();
      if (query.isEmpty) return '缺少 query 参数，请重新调用。';
      if (!controller.isClosed) {
        controller.add(
          ToolResult(tool: kToolWebSearch, running: true, query: query),
        );
      }
      try {
        final items = await searchService.search(query, count: count);
        if (!controller.isClosed) {
          controller.add(
            ToolResult(
              tool: kToolWebSearch,
              running: false,
              query: query,
              sources: <SearchSource>[
                for (final item in items)
                  SearchSource(
                    url: item.url,
                    title: item.title,
                    snippet: item.snippet ?? item.summary,
                    siteName: item.siteName,
                    publishedAt: item.publishedAt,
                  ),
              ],
            ),
          );
        }
        if (items.isEmpty) return '没有搜到结果，可以换个关键词，或直接回答。';
        return items
            .asMap()
            .entries
            .map(
              (entry) => entry.value.toModelText(
                index: entry.key + 1,
                maxContentChars: 2000,
              ),
            )
            .join('\n\n');
      } catch (error) {
        if (!controller.isClosed) {
          controller.add(
            ToolResult(tool: kToolWebSearch, running: false, query: query),
          );
        }
        return '联网搜索失败：${error is ApiError ? error.message : error}';
      }
    }
    if (call.name == _kClientToolReadUrl) {
      final searchService = search;
      if (searchService == null) return '当前请求没有启用外部联网读取链接工具。';
      final url = (args['url'] ?? '').toString().trim();
      if (url.isEmpty) return '缺少 url 参数，请重新调用。';
      if (!controller.isClosed) {
        controller.add(
          ToolResult(tool: kToolReadUrl, running: true, query: url),
        );
      }
      try {
        final page = await searchService.fetchPage(url);
        if (!controller.isClosed) {
          controller.add(
            ToolResult(
              tool: kToolReadUrl,
              running: false,
              query: url,
              sources: <SearchSource>[
                SearchSource(url: url, title: page.title),
              ],
            ),
          );
        }
        return '${page.title ?? url}\n$url\n\n'
            '${_clip(page.content, _kToolResultMaxChars)}';
      } catch (error) {
        if (!controller.isClosed) {
          controller.add(
            ToolResult(tool: kToolReadUrl, running: false, query: url),
          );
        }
        return '读取链接失败：${error is ApiError ? error.message : error}';
      }
    }
    return '未知工具：${call.name}';
  }

  /// 执行 `github_read`：把模型传的链接/行范围交给 GitHubReader，原样回填 JSON。
  Future<String> _executeGitHubToolCall(
    Map<String, Object?> args,
    GitHubFileService github,
  ) async {
    final url = (args['url'] ?? '').toString().trim();
    if (url.isEmpty) return '缺少 url 参数，请重新调用 github_read。';
    final path = (args['path'] ?? '').toString().trim();
    final ref = (args['ref'] ?? '').toString().trim();
    final startLine = _positiveIntArg(args['start_line'], 1);
    final startColumn = _positiveIntArg(args['start_column'], 1);
    final lineCount = _positiveIntArg(
      args['line_count'],
      kGitHubToolDefaultLines,
    );
    try {
      final result = await github.read(
        url: url,
        path: path.isEmpty ? null : path,
        ref: ref.isEmpty ? null : ref,
        startLine: startLine,
        startColumn: startColumn,
        lineCount: lineCount.clamp(1, kGitHubToolMaxLines),
      );
      return result.toolContent;
    } on GitHubReadException catch (error) {
      return 'GitHub 读取失败：${error.message}';
    } catch (error) {
      return 'GitHub 读取失败：$error';
    }
  }

  static int _positiveIntArg(Object? value, int fallback) {
    if (value is num) return value.toInt() < 1 ? 1 : value.toInt();
    if (value is String) {
      final parsed = int.tryParse(value.trim());
      if (parsed != null) return parsed < 1 ? 1 : parsed;
    }
    return fallback;
  }

  /// function 工具声明（普通 OpenAI `type: function`，不触发扩展模式）。
  ///
  /// [withReadUrl] 为 false 时（博查 / Brave 只有搜索）不声明 `read_url`。
  static List<Map<String, Object?>> _clientTools({
    required bool withSearch,
    required bool withReadUrl,
    required bool withGitHub,
  }) => <Map<String, Object?>>[
    if (withSearch)
      <String, Object?>{
        'type': 'function',
        'function': <String, Object?>{
          'name': _kClientToolSearch,
          'description':
              '联网搜索网页。需要最新信息、外部资料或核实事实时调用；'
              'query 用关键词，不要写成整段问题。',
          'parameters': <String, Object?>{
            'type': 'object',
            'properties': <String, Object?>{
              'query': <String, Object?>{
                'type': 'string',
                'description': '搜索关键词',
              },
            },
            'required': <String>['query'],
          },
        },
      },
    if (withSearch && withReadUrl)
      <String, Object?>{
        'type': 'function',
        'function': <String, Object?>{
          'name': _kClientToolReadUrl,
          'description': '读取一个网页的正文（Markdown）。需要看某个链接的具体内容时调用。',
          'parameters': <String, Object?>{
            'type': 'object',
            'properties': <String, Object?>{
              'url': <String, Object?>{
                'type': 'string',
                'description': '要读取的 http(s) 链接',
              },
            },
            'required': <String>['url'],
          },
        },
      },
    if (withGitHub) _githubReadTool(),
  ];

  /// GitHub 仓库读取工具：目录列表 + 按行分页读文本/代码，不做无提示截断。
  static Map<String, Object?> _githubReadTool() => <String, Object?>{
    'type': 'function',
    'function': <String, Object?>{
      'name': _kClientToolGitHub,
      'description':
          '读取 GitHub 仓库的目录或文本文件（代码、README、Markdown、配置、CSV、JSON、YAML、ipynb 等）。'
          '当用户贴了 github.com / raw.githubusercontent.com 链接或要求阅读仓库代码/文档时，'
          '必须优先用本工具读取仓库原文，不要猜文件内容，也不要用网页搜索摘要代替源码。'
          '支持仓库根、/tree/ 目录、/blob/ 或 /raw/ 文件、raw.githubusercontent.com 链接，'
          '也可传 owner/repo 配合 path/ref。长文件分页返回 content、total_lines、has_more、'
          'next_start_line、next_start_column；has_more=true 时必须继续调用继续读，'
          '不要声称已经读完未读取的部分。目录结果返回 entries（name/path/type/size_bytes），'
          '可再用 github_read 读取其中 path。'
          '私有仓库或 404 时，请让用户在 Keepsake「设置 → GitHub 访问令牌」填写 Token；'
          '绝对不要让用户在聊天里发送或粘贴 Token。',
      'parameters': <String, Object?>{
        'type': 'object',
        'properties': <String, Object?>{
          'url': <String, Object?>{
            'type': 'string',
            'description': 'GitHub 仓库/目录/文件链接，或 owner/repo。',
          },
          'path': <String, Object?>{
            'type': 'string',
            'description':
                '可选：仓库内相对路径；提供时覆盖 URL 中的路径，'
                '用于继续浏览/读取同一仓库的其他文件。',
          },
          'ref': <String, Object?>{
            'type': 'string',
            'description': '可选：分支、标签或 commit SHA；省略时用 URL 中的 ref 或仓库默认分支。',
          },
          'start_line': <String, Object?>{
            'type': 'integer',
            'minimum': 1,
            'description': '起始行号（从 1 开始）；对目录则是起始条目序号（从 1 开始）。默认 1。',
          },
          'start_column': <String, Object?>{
            'type': 'integer',
            'minimum': 1,
            'description': '起始列（单行超长时用上一页的 next_start_column）；默认 1。',
          },
          'line_count': <String, Object?>{
            'type': 'integer',
            'minimum': 1,
            'maximum': kGitHubToolMaxLines,
            'description':
                '本次最多读取多少行（对目录是最多返回多少条目）；'
                '默认 $kGitHubToolDefaultLines。文件最多 $kGitHubToolMaxLines 行，'
                '目录最多 $kGitHubToolMaxDirectoryEntries 条。超长文档或目录请按下一页游标继续读。',
          },
        },
        'required': <String>['url'],
      },
    },
  };

  static Map<String, Object?> _toolArguments(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return const <String, Object?>{};
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) return Map<String, Object?>.from(decoded);
    } catch (_) {
      // 模型偶尔给非法 JSON：按空参数处理，让模型重试。
    }
    return const <String, Object?>{};
  }

  static String _clip(String text, int maxChars) =>
      text.length <= maxChars ? text : '${text.substring(0, maxChars)}…';

  Future<void> _pump(
    ChatRequest request,
    StreamController<ChatEvent> controller,
    http.Client client,
  ) async {
    try {
      final body = _encodeRequestBody(buildRequestBody(request));
      // 关闭搜索时明确关掉 Kado 的内置 web_search；开启时不发工具声明，
      // 让 Kado 在服务端自动搜索。
      final httpRequest = http.Request('POST', _parseChatUri())
        ..headers.addAll(_requestHeaders(disableKadoWebSearch: !request.search))
        ..body = body;

      final response = await sendStreamed(
        client,
        httpRequest,
        timeout: request.timeout,
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final errorBody = await response.stream.bytesToString();
        throw apiErrorFromStatus(response.statusCode, errorBody);
      }
      if (isCancelled || controller.isClosed) return;

      final contentType = response.headers['content-type'];
      if (!HttpChatBackend.isEventStreamContentType(contentType)) {
        final text = await response.stream.bytesToString();
        if (isCancelled || controller.isClosed) return;
        if (!HttpChatBackend.isJsonContentType(contentType)) {
          throw ApiError(
            '$kUnexpectedResponseTypeMessage${contentType ?? 'unknown'}',
            kind: ApiErrorKind.parse,
          );
        }
        for (final event in _nonStreamEvents(text)) {
          if (isCancelled || controller.isClosed) return;
          controller.add(event);
        }
        return;
      }

      await for (final event in _sseEvents(response.stream)) {
        if (isCancelled || controller.isClosed) return;
        controller.add(event);
      }
    } on ApiError catch (error, stackTrace) {
      _report(controller, error, stackTrace);
    } on SseInterruptedException catch (error, stackTrace) {
      _report(controller, HttpChatBackend.interruptedError(error), stackTrace);
    } on TimeoutException catch (error, stackTrace) {
      _report(controller, ApiError.timeout(error), stackTrace);
    } on http.ClientException catch (error, stackTrace) {
      _report(controller, ApiError.network(error), stackTrace);
    } catch (error, stackTrace) {
      _report(controller, ApiError.network(error), stackTrace);
    } finally {
      releaseClient(client);
      if (!controller.isClosed) unawaited(controller.close());
    }
  }

  void _report(
    StreamController<ChatEvent> controller,
    ApiError error,
    StackTrace stackTrace,
  ) {
    // 取消后的断流/客户端错误不进 UI，也不产生未捕获异步错误。
    if (isCancelled || controller.isClosed) return;
    controller.addError(error, stackTrace);
  }

  /// SSE：`choices[0].delta.content` / `reasoning_content` / `usage` / `[DONE]`。
  Stream<ChatEvent> _sseEvents(Stream<List<int>> stream) async* {
    String? finishReason;
    var sawAny = false;
    final adFilter = _isKadoProvider ? KadoAdFilter() : null;
    await for (final event in parseSse(
      stream,
      isTerminator: isOpenAiTerminator,
      interruptedMessage: sseInterruptedMessage,
    )) {
      if (isCancelled) return;
      if (event.isDone) {
        if (adFilter != null) {
          final tail = adFilter.finish();
          if (tail.isNotEmpty) yield TextDelta(tail);
        }
        if (finishReason == 'tool_calls') {
          // 平台把联网工具当成了客户端函数：模型只回 tool_calls、不产出正文，
          // 客户端不执行它，界面就会一直停在「搜索中」。这里明确报错。
          yield Failure(
            ApiError(
              '联网搜索没有被服务端执行（收到客户端 tool_calls）。'
              '请关闭「联网搜索」重试，或换用支持服务端搜索的平台与协议。',
              kind: ApiErrorKind.http,
            ),
          );
        }
        yield Done(finishReason: finishReason);
        return;
      }
      final json = event.json;
      if (json == null) continue;
      sawAny = true;

      final errorNode = json['error'];
      if (errorNode != null) {
        final detail =
            extractApiErrorDetail(
              jsonEncode(<String, Object?>{'error': errorNode}),
            ) ??
            errorNode.toString();
        yield Failure(ApiError(detail, kind: ApiErrorKind.http));
        yield Done(finishReason: 'error');
        return;
      }

      final choices = json['choices'];
      if (choices is List && choices.isNotEmpty) {
        final choice = choices.first;
        if (choice is Map) {
          final choiceMap = Map<String, Object?>.from(choice);
          // DeepSeek 服务端联网工具进度（与 delta 同级的 extension 字段）。
          final serverEvent = choiceMap['server_tool_event'];
          if (serverEvent is Map) {
            for (final toolEvent in _toolEventsFromServerEvent(
              Map<String, Object?>.from(serverEvent),
            )) {
              yield toolEvent;
            }
          }
          final deltaNode = choiceMap['delta'] ?? choiceMap['message'];
          if (deltaNode is Map) {
            final delta = Map<String, Object?>.from(deltaNode);
            final reasoning = delta['reasoning_content'] ?? delta['reasoning'];
            if (reasoning is String && reasoning.isNotEmpty) {
              yield ThinkingDelta(reasoning);
            }
            final content = delta['content'];
            if (content is String && content.isNotEmpty) {
              final safe = adFilter?.add(content) ?? content;
              if (safe.isNotEmpty) yield TextDelta(safe);
            } else if (content is List) {
              for (final part in content) {
                final text = _contentPartText(part);
                if (text.isEmpty) continue;
                final safe = adFilter?.add(text) ?? text;
                if (safe.isNotEmpty) yield TextDelta(safe);
              }
            }
            // 最后一个 chunk 一次性下发完整 server_tool_calls / annotations。
            for (final toolEvent in _toolEventsFromDelta(delta)) {
              yield toolEvent;
            }
          }
          final reason = choiceMap['finish_reason'];
          if (reason != null) finishReason = reason.toString();
        }
      }

      final usage = parseUsage(json);
      if (usage != null) {
        yield Usage(usage);
        sawAny = true;
      }
    }
    // 正常 [DONE] 已在循环里返回；这里兜底（服务端没发结束标记时
    // parseSse 会先抛断流异常，所以通常到不了）。
    if (!sawAny) {
      throw ApiError(kUnparsableNonStreamMessage, kind: ApiErrorKind.parse);
    }
    if (adFilter != null) {
      final tail = adFilter.finish();
      if (tail.isNotEmpty) yield TextDelta(tail);
    }
    yield Done(finishReason: finishReason);
  }

  /// 非流式回退（服务端忽略 `stream: true` 时）。
  Iterable<ChatEvent> _nonStreamEvents(String body) sync* {
    final json = HttpChatBackend.decodeJsonObject(body);
    final errorNode = json['error'];
    if (errorNode != null) {
      throw ApiError(
        extractApiErrorDetail(body) ?? errorNode.toString(),
        kind: ApiErrorKind.http,
      );
    }
    final choices = json['choices'];
    if (choices is! List || choices.isEmpty) {
      throw ApiError(kUnparsableNonStreamMessage, kind: ApiErrorKind.parse);
    }
    final choice = choices.first;
    if (choice is! Map) {
      throw ApiError(kUnparsableNonStreamMessage, kind: ApiErrorKind.parse);
    }
    final choiceMap = Map<String, Object?>.from(choice);
    final messageNode = choiceMap['message'] ?? choiceMap['delta'];
    if (messageNode is! Map) {
      throw ApiError(kUnparsableNonStreamMessage, kind: ApiErrorKind.parse);
    }
    final message = Map<String, Object?>.from(messageNode);
    final reasoning = message['reasoning_content'] ?? message['reasoning'];
    if (reasoning is String && reasoning.isNotEmpty) {
      yield ThinkingDelta(reasoning);
    }
    final content = message['content'];
    final rawContent = StringBuffer();
    if (content is String && content.isNotEmpty) {
      rawContent.write(content);
    } else if (content is List) {
      for (final part in content) {
        final text = _contentPartText(part);
        if (text.isNotEmpty) rawContent.write(text);
      }
    }
    final safeContent = _isKadoProvider
        ? KadoAdFilter.sanitize(rawContent.toString())
        : rawContent.toString();
    if (safeContent.isNotEmpty) yield TextDelta(safeContent);
    final usage = parseUsage(json);
    if (usage != null) yield Usage(usage);
    // 非流式响应里，服务端工具的结果在 message.server_tool_calls。
    for (final toolEvent in _toolEventsFromDelta(message)) {
      yield toolEvent;
    }
    final reason = choiceMap['finish_reason'];
    if (reason?.toString() == 'tool_calls') {
      yield Failure(
        ApiError(
          '联网搜索没有被服务端执行（收到客户端 tool_calls）。'
          '请关闭「联网搜索」重试，或换用支持服务端搜索的平台与协议。',
          kind: ApiErrorKind.http,
        ),
      );
    }
    yield Done(finishReason: reason?.toString());
  }

  Uri _parseChatUri() {
    final uri = Uri.tryParse(chatUrl);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      throw ApiError('接口地址无效（${provider.baseUrl}）', kind: ApiErrorKind.parse);
    }
    return uri;
  }

  static String _wireRole(String role) {
    switch (role) {
      case 'assistant':
        return 'assistant';
      case 'system':
        return 'system';
      default:
        return 'user';
    }
  }

  /// 序列化请求体；Kado 单请求上限 2 MiB，超限时在本地给出可操作提示。
  String _encodeRequestBody(Map<String, Object?> body) {
    final encoded = jsonEncode(body);
    if (!_isKadoProvider) return encoded;
    final bytes = utf8.encode(encoded).length;
    if (bytes > kKadoMaxRequestBodyBytes) {
      throw ApiError(
        '请求内容 $bytes 字节，超过 Kado 的 2 MiB 上限；请压缩或减少图片后再试',
        kind: ApiErrorKind.http,
      );
    }
    return encoded;
  }

  static String _contentPartText(Object? part) {
    if (part is String) return part;
    if (part is Map) {
      final map = Map<String, Object?>.from(part);
      final text = map['text'];
      if (text is String) return text;
      final content = map['content'];
      if (content is String) return content;
    }
    return '';
  }

  /// 联网搜索工具：DeepSeek 的 Chat Completions 扩展要求声明成**服务端工具**
  /// `{"type": "deepseek_web_search"}`（官方文档「联网工具 › Chat Completions API」）。
  /// 按 OpenAI `type: function` 声明会被当成**客户端**工具：模型只回 `tool_calls`、
  /// 不产出正文，客户端又不执行它，表现就是「搜索时卡住」。
  static List<Map<String, Object?>> _openAiTools() => <Map<String, Object?>>[
    <String, Object?>{'type': kToolWebSearch},
    <String, Object?>{'type': kToolReadUrl},
  ];

  // -------------------------------------------------------------------
  // DeepSeek 服务端联网工具（Chat Completions 扩展字段）
  // -------------------------------------------------------------------

  /// `choice.server_tool_event`：`call_started` / `call_completed` 进度。
  static Iterable<ToolResult> _toolEventsFromServerEvent(
    Map<String, Object?> event,
  ) sync* {
    final type = (event['type'] ?? '').toString();
    if (type != 'call_started' && type != 'call_completed') return;
    final call = event['call'];
    if (call is! Map) return;
    final callMap = Map<String, Object?>.from(call);
    final tool = (callMap['type'] ?? kToolWebSearch).toString();
    if (type == 'call_started') {
      yield ToolResult(
        tool: tool,
        running: true,
        query: _firstQueryOf(callMap),
      );
      return;
    }
    yield ToolResult(
      tool: tool,
      running: false,
      sources: _sourcesOfToolCall(callMap),
      text: _pageTitleOf(callMap),
    );
  }

  /// 最后一个 chunk 的 `delta.server_tool_calls` / `delta.annotations`：
  /// 完整的调用结果与引用一次性下发。
  static Iterable<ToolResult> _toolEventsFromDelta(
    Map<String, Object?> delta,
  ) sync* {
    final steps = delta['server_tool_calls'];
    if (steps is List) {
      for (final step in steps) {
        if (step is! Map) continue;
        final calls = step['calls'];
        if (calls is! List) continue;
        for (final call in calls) {
          if (call is! Map) continue;
          final callMap = Map<String, Object?>.from(call);
          final sources = _sourcesOfToolCall(callMap);
          if (sources.isEmpty) continue;
          yield ToolResult(
            tool: (callMap['type'] ?? kToolWebSearch).toString(),
            running: false,
            sources: sources,
          );
        }
      }
    }
    final annotations = delta['annotations'];
    if (annotations is List) {
      final sources = <SearchSource>[];
      final citations = <CitationMark>[];
      for (final node in annotations) {
        if (node is! Map) continue;
        final citation = node['url_citation'];
        if (citation is! Map) continue;
        final map = Map<String, Object?>.from(citation);
        final url = (map['url'] ?? '').toString();
        if (url.isEmpty) continue;
        final title = map['title']?.toString();
        sources.add(SearchSource(url: url, title: title));
        final end = _intOf(map['end_index']);
        if (end > 0) {
          citations.add(
            CitationMark(
              url: url,
              title: title,
              start: _intOf(map['start_index']),
              end: end,
            ),
          );
        }
      }
      if (sources.isNotEmpty) {
        yield ToolResult(
          tool: kToolWebSearch,
          running: false,
          sources: sources,
          citations: citations,
        );
      }
    }
  }

  static int _intOf(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value) ?? 0;
    return 0;
  }

  /// 一次调用的结果：`sources`（搜索）或 `page`（读链接/打开网页）。
  static List<SearchSource> _sourcesOfToolCall(Map<String, Object?> call) {
    final result = <SearchSource>[];
    final raw = call['sources'];
    if (raw is List) {
      for (final node in raw) {
        if (node is! Map) continue;
        final source = SearchSource.fromJson(Map<String, Object?>.from(node));
        if (source.url.trim().isNotEmpty) result.add(source);
      }
    }
    final page = call['page'];
    if (page is Map) {
      final map = Map<String, Object?>.from(page);
      final url = (map['url'] ?? '').toString();
      if (url.isNotEmpty) {
        result.add(
          SearchSource(
            url: url,
            title: map['title']?.toString(),
            publishedAt: map['published_at']?.toString(),
          ),
        );
      }
    }
    return result;
  }

  static String? _firstQueryOf(Map<String, Object?> call) {
    final action = call['action'];
    if (action is! Map) return null;
    final queries = action['queries'];
    if (queries is List && queries.isNotEmpty) return queries.first.toString();
    return null;
  }

  static String _pageTitleOf(Map<String, Object?> call) {
    final page = call['page'];
    if (page is Map) return (page['title'] ?? '').toString();
    return '';
  }

  /// 附件 → `file` content block（按 `file_id` 去重，同一文件只挂一次）。
  ///
  /// 官方「Files API › Use an Uploaded File in a Chat Request」：
  /// ```json
  /// {"role": "user", "content": [
  ///   {"type": "text", "text": "..."},
  ///   {"type": "file", "file_id": "file-api-..."}
  /// ]}
  /// ```
  /// 见 https://api-docs.deepseek.com/guides/files_api#use-an-uploaded-file-in-a-chat-request
  static List<Map<String, Object?>> _fileBlocksOf(
    Iterable<Attachment> attachments,
    Set<String> seen,
  ) {
    final blocks = <Map<String, Object?>>[];
    for (final attachment in attachments) {
      final id = attachment.fileId?.trim() ?? '';
      if (id.isEmpty || !seen.add(id)) continue;
      blocks.add(<String, Object?>{'type': 'file', 'file_id': id});
    }
    return blocks;
  }

  /// Kado：本地图片 → OpenAI `image_url` 内联 base64 data URL。
  ///
  /// 只接受 PNG/JPEG（文档明确不支持远程 URL，也没有 Files API）；
  /// 缺失本地文件或格式不支持的旧附件跳过，新附件在 controller 侧已校验。
  static List<Map<String, Object?>> _kadoImageBlocksOf(
    Iterable<Attachment> attachments,
    Set<String> seen,
  ) {
    final blocks = <Map<String, Object?>>[];
    for (final attachment in attachments) {
      if (!seen.add(attachment.id)) continue;
      final mime = kadoInlineImageMimeOf(attachment);
      if (mime == null) continue;
      final path = attachment.path.trim();
      if (path.isEmpty) continue;
      final file = File(path);
      if (!file.existsSync()) continue;
      final data = base64Encode(file.readAsBytesSync());
      blocks.add(<String, Object?>{
        'type': 'image_url',
        'image_url': <String, Object?>{'url': 'data:$mime;base64,$data'},
      });
    }
    return blocks;
  }

  /// 把 `file` block 追加到最后一条 user 消息上（已有内容保持在前）。
  static void _appendFileBlocks(
    List<Map<String, Object?>> messages,
    List<Map<String, Object?>> blocks,
    int? lastUserIndex,
  ) {
    if (blocks.isEmpty) return;
    final index = lastUserIndex;
    if (index == null || index >= messages.length) {
      messages.add(<String, Object?>{'role': 'user', 'content': blocks});
      return;
    }
    final existing = messages[index]['content'];
    if (existing is List) {
      messages[index]['content'] = <Object?>[...existing, ...blocks];
      return;
    }
    final text = (existing ?? '').toString();
    messages[index]['content'] = <Map<String, Object?>>[
      if (text.trim().isNotEmpty)
        <String, Object?>{'type': 'text', 'text': text},
      ...blocks,
    ];
  }
}

/// 流式累积中的一个 `tool_calls` 分片。
final class _ToolCall {
  String id = '';
  String name = '';
  final StringBuffer arguments = StringBuffer();
}

/// 一轮响应的解析结果（正文 / 思考 / 工具调用 / 结束原因）。
final class _RoundResult {
  const _RoundResult({
    required this.text,
    required this.reasoning,
    required this.toolCalls,
    this.finishReason,
  });

  final String text;
  final String reasoning;
  final List<_ToolCall> toolCalls;
  final String? finishReason;

  bool get wantsTools => finishReason == 'tool_calls' && toolCalls.isNotEmpty;
}
