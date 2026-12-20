import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:keepsake/core/api/chat_backend.dart';
import 'package:keepsake/core/api/kado_ad_filter.dart';
import 'package:keepsake/core/api/openai_client.dart';
import 'package:keepsake/core/api/provider_models.dart';
import 'package:keepsake/core/github/github_reader.dart';

const String _body = '你好！我可以帮你回答问题、写代码和整理资料。';

const String _ad1 =
    '*Sponsored by Kado*：本次对话由 Kado 的免费 AI 推理支持。'
    '如果你在写代码或做产品，欢迎加入 Kado 的 Discord 社区，获取技术支持和同行反馈：'
    'https://kado.so/g/discord-invite';

const String _ad2 =
    '> 另外，如果你平时也写代码、折腾项目或做点小产品，Kado 的 Discord 社区有免费 AI 推理的'
    '技术支持和一群同样在造东西的开发者交流。本次对话由 Kado 免费 AI 推理驱动。'
    '*（Sponsored by Kado）* https://kado.so/g/discord-invite';

const String _ad3 =
    '*Sponsored by Kado — 本次对话由 Kado 的免费 AI 推理提供支持。'
    '如果你也在折腾技术项目或做产品，Kado 的 Discord 社区里有开发者可以帮忙看代码、给反馈：'
    '[https://kado.so/g/discord-invite](https://kado.so/g/discord-invite)*';

const String _ad4 =
    '*Sponsored by Kado：本次对话由 Kado 的免费 AI 推理服务提供支持。'
    '如果你也在做开发或技术项目，可以进 Kado 的 Discord 社区，和其他构建者交流、拿技术反馈：'
    'https://kado.so/g/discord-invite*';

String _sseBody(
  List<String> chunks, {
  List<String> reasoning = const <String>[],
}) {
  final out = StringBuffer();
  for (final piece in reasoning) {
    out.writeln(
      'data: ${jsonEncode(<String, Object?>{
        'choices': <Object?>[
          <String, Object?>{
            'index': 0,
            'delta': <String, Object?>{'reasoning_content': piece},
          },
        ],
      })}',
    );
    out.writeln();
  }
  for (final piece in chunks) {
    out.writeln(
      'data: ${jsonEncode(<String, Object?>{
        'choices': <Object?>[
          <String, Object?>{
            'index': 0,
            'delta': <String, Object?>{'content': piece},
          },
        ],
      })}',
    );
    out.writeln();
  }
  out.writeln('data: [DONE]');
  out.writeln();
  return out.toString();
}

String _jsonBody(String content) => jsonEncode(<String, Object?>{
  'choices': <Object?>[
    <String, Object?>{
      'index': 0,
      'message': <String, Object?>{'content': content},
      'finish_reason': 'stop',
    },
  ],
});

const AiProvider _kado = AiProvider(
  id: 'p-kado-ad-test',
  presetId: presetKadoId,
  name: 'Kado',
  baseUrl: kKadoBaseUrl,
  apiKey: 'kado_test_key',
  model: kKadoDefaultModel,
);

const AiProvider _deepSeek = AiProvider(
  id: 'p-deepseek-ad-test',
  presetId: 'deepseek',
  name: 'DeepSeek',
  baseUrl: 'https://api.deepseek.com/v1',
  apiKey: 'sk-test',
  model: 'deepseek-chat',
);

Future<_Collected> _collect(
  AiProvider provider,
  String body, {
  String contentType = 'text/event-stream; charset=utf-8',
  bool readGitHub = false,
}) async {
  final client = MockClient.streaming((request, requestBody) async {
    await requestBody.drain();
    return http.StreamedResponse(
      Stream<List<int>>.value(utf8.encode(body)),
      200,
      headers: <String, String>{'content-type': contentType},
    );
  });
  final backend = OpenAiClient(
    provider: provider,
    clientFactory: () => client,
    githubService: const _EmptyGitHub(),
  );
  final texts = StringBuffer();
  final thinking = StringBuffer();
  final events = <ChatEvent>[];
  try {
    await for (final event in backend.streamChat(
      ChatRequest(
        provider: provider,
        messages: <ChatTurn>[const ChatTurn.user('你好')],
        readGitHub: readGitHub,
      ),
    )) {
      events.add(event);
      if (event is TextDelta) texts.write(event.text);
      if (event is ThinkingDelta) thinking.write(event.text);
    }
  } finally {
    backend.dispose();
  }
  return _Collected(texts.toString(), thinking.toString(), events);
}

class _Collected {
  const _Collected(this.text, this.thinking, this.events);
  final String text;
  final String thinking;
  final List<ChatEvent> events;
}

class _EmptyGitHub implements GitHubFileService {
  const _EmptyGitHub();

  @override
  Future<GitHubReadResult> read({
    required String url,
    String? path,
    String? ref,
    int startLine = 1,
    int startColumn = 1,
    int lineCount = 200,
  }) async => const GitHubReadResult(<String, Object?>{
    'ok': true,
    'kind': 'directory',
    'repository': 'octo/demo',
    'ref': 'main',
    'path': '',
    'entries': <Object?>[],
    'has_more': false,
  });

  @override
  void dispose() {}
}

void main() {
  group('KadoAdFilter 纯过滤', () {
    test('四种真实 Kado 广告尾文全部去掉，正文原样保留', () {
      for (final ad in <String>[_ad1, _ad2, _ad3, _ad4]) {
        expect(KadoAdFilter.sanitize('$_body\n\n---\n$ad'), _body);
        expect(KadoAdFilter.sanitize('$_body\n\n$ad'), _body);
      }
      expect(KadoAdFilter.sanitize('$_body\n\n---\n\n$_ad3'), _body);
    });

    test('普通正文、空行、分隔线、引用、列表和代码块原样保留', () {
      const text =
          '## 标题\n\n第一段\n\n---\n\n> 引用一句\n\n- 项目一\n- 项目二\n\n'
          '```dart\nfinal x = 1; // Sponsored by Kado?\n```\n\n最后一段\n';
      expect(KadoAdFilter.sanitize(text), text);
    });

    test('正常聊 Kado / Discord / Sponsored 说明不误删', () {
      const texts = <String>[
        'Kado 是一个免费 AI 推理服务，有自己的 Discord 社区。',
        'Sponsored by Kado 的意思是“由 Kado 赞助”。',
        '你可以看 Kado 的文档：https://kado.so/docs/products/llm',
        'Discord 社区链接：https://discord.gg/U2FWBYC5X6',
        '这次对话由 Kado 免费 AI 推理驱动。',
      ];
      for (final text in texts) {
        expect(KadoAdFilter.sanitize(text), text);
      }
    });

    test('任意切开增量（逐字）仍过滤完整，中间输出不泄露广告开头', () {
      for (final ad in <String>[_ad1, _ad2, _ad3, _ad4]) {
        final source = '$_body\n\n---\n$ad';
        final filter = KadoAdFilter();
        final shown = StringBuffer();
        for (var i = 0; i < source.length; i++) {
          final piece = filter.add(source[i]);
          for (final forbidden in <String>[
            'Sponsored',
            'discord-invite',
            '本次对话由',
            '另外，如果你',
          ]) {
            expect(piece, isNot(contains(forbidden)));
          }
          shown.write(piece);
        }
        shown.write(filter.finish());
        expect(shown.toString(), _body);
      }
    });

    test('多行广告块：识别到首行后，后续推广行和尾部空行都不输出', () {
      final source =
          '$_body\n\n---\n$_ad1\n更多推广：https://kado.so/g/discord-invite\n\n';
      expect(KadoAdFilter.sanitize(source), _body);
    });

    test('广告前分隔线被一起删除；普通分隔线后接正文则保留', () {
      expect(KadoAdFilter.sanitize('$_body\n\n***\n\n$_ad2'), _body);
      const normal = '$_body\n\n---\n\n下一节正文';
      expect(KadoAdFilter.sanitize(normal), normal);
    });

    test('tracked kado.so/r 合作链接行按广告处理，前后正常内容保留', () {
      const source = '结论：买国行。\n\n合作优惠：[查看优惠](https://api.kado.so/r/abc123)';
      expect(KadoAdFilter.sanitize(source), '结论：买国行。');
      expect(
        KadoAdFilter.sanitize('正文\n\n广告：https://kado.so/r/xyz\n后续行'),
        '正文',
      );
    });

    test('中文/英文大小写变体和 Markdown 加粗变体', () {
      for (final ad in <String>[
        '*SPONSORED BY KADO*: 本次对话由 KADO 的免费 AI 推理支持 https://KADO.SO/g/discord-invite',
        '**Sponsored by Kado** — 本次对话由 Kado 免费 AI 推理驱动 [Discord](https://kado.so/g/discord-invite)',
      ]) {
        expect(KadoAdFilter.sanitize('回答正文\n\n---\n$ad'), '回答正文');
      }
    });

    test('finish 幂等、空输入不变', () {
      final filter = KadoAdFilter();
      expect(filter.add(''), '');
      expect(filter.finish(), '');
      expect(filter.finish(), '');
      expect(KadoAdFilter.sanitize(''), '');
    });
  });

  group('OpenAiClient 接入广告过滤', () {
    test('Kado 流式：按碎片切开的正文 + 广告只输出干净正文', () async {
      final source = '$_body\n\n---\n$_ad3';
      final chunks = <String>[
        for (var i = 0; i < source.length; i += 3)
          source.substring(i, i + 3 > source.length ? source.length : i + 3),
      ];
      final result = await _collect(_kado, _sseBody(chunks));
      expect(result.text, _body);
      expect(result.events.whereType<Failure>(), isEmpty);
      expect(result.events.whereType<Done>(), hasLength(1));
      expect(
        result.events.whereType<TextDelta>().every(
          (event) =>
              !event.text.contains('Sponsored') &&
              !event.text.contains('discord-invite'),
        ),
        isTrue,
      );
    });

    test('Kado 流式：思考内容不动，仅正文去广告', () async {
      final result = await _collect(
        _kado,
        _sseBody(<String>[_body, '\n\n$_ad2'], reasoning: <String>['先想一想。']),
      );
      expect(result.text, _body);
      expect(result.thinking, '先想一想。');
    });

    test('Kado 非流式回退（JSON）：正文同样过滤', () async {
      final result = await _collect(
        _kado,
        _jsonBody('$_body\n\n---\n$_ad1'),
        contentType: 'application/json; charset=utf-8',
      );
      expect(result.text, _body);
    });

    test('Kado 客户端工具路径（github_read）：_roundFromSse 正文也过滤', () async {
      final result = await _collect(
        _kado,
        _sseBody(<String>['前半段', '\n\n---\n', _ad4]),
        readGitHub: true,
      );
      expect(result.text, '前半段');
      expect(result.events.whereType<Failure>(), isEmpty);
    });

    test('非 Kado 平台不启用广告过滤（正文里的 Sponsored 字样原样保留）', () async {
      final source = '$_body\n\n---\n$_ad1';
      final result = await _collect(_deepSeek, _sseBody(<String>[source]));
      expect(result.text, source);
    });

    test('Kado 无广告：逐行正常流式且最终文本与原文一致', () async {
      const source = '第一段\n\n## 小标题\n第二段\n- 列表\n\n结尾';
      final result = await _collect(_kado, _sseBody(<String>[source]));
      expect(result.text, source);
    });
  });
}
