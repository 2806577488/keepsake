import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/api/anthropic_client.dart';
import 'package:keepsake/core/api/chat_backend.dart';
import 'package:keepsake/core/api/openai_client.dart';
import 'package:keepsake/core/chat/attachments.dart';
import 'package:keepsake/core/chat/history_guard.dart';

/// v0.4.47：附件跟着各自那条 user 消息进请求。
///
/// 之前的实现只把附件挂到「本轮最后一条 user」，历史轮的图片下一轮就从
/// 请求里消失了——用户看到的是「上一条发的图，下一条就不记得了」。
const _provider = AiProvider(
  id: 'p1',
  presetId: 'deepseek',
  name: 'DeepSeek',
  baseUrl: 'https://api.deepseek.com',
  apiKey: 'sk-test',
  model: 'deepseek-chat',
);

Attachment _image(String id, String fileId) => Attachment(
      id: id,
      fileName: 'shot-$id.jpg',
      mime: 'image/jpeg',
      fileId: fileId,
    );

void main() {
  final img1 = _image('a1', 'file-aaa');
  final img2 = _image('a2', 'file-bbb');

  test('连续 user 合并时附件一起保留', () {
    final merged = normalizeHistoryAlternation(<ChatTurn>[
      ChatTurn.user('第一条', attachments: <Attachment>[img1]),
      ChatTurn.user('第二条', attachments: <Attachment>[img2]),
    ]);
    expect(merged.length, 1);
    expect(
      merged.first.attachments.map((a) => a.fileId).toList(),
      <String>['file-aaa', 'file-bbb'],
    );
    expect(merged.first.content, contains('第一条'));
  });

  test('OpenAI：历史 user 轮的图片照样发 file block', () {
    final request = ChatRequest(
      provider: _provider,
      systemPrompt: 'sys',
      messages: <ChatTurn>[
        ChatTurn.user('第一张图', attachments: <Attachment>[img1]),
        const ChatTurn.assistant('看到了'),
        ChatTurn.user('第二张图', attachments: <Attachment>[img2]),
      ],
    );
    final body = OpenAiClient(provider: _provider).buildRequestBody(request);
    final messages = (body['messages'] as List).cast<Map<String, Object?>>();

    // system + user(第一张图) + assistant + user(第二张图)
    expect(messages.length, 4);
    final first = (messages[1]['content'] as List).cast<Map<String, Object?>>();
    expect(first.first['type'], 'text');
    expect(first.first['text'], contains('第一张图'));
    expect(first.last['type'], 'file');
    expect(first.last['file_id'], 'file-aaa');

    final last = (messages[3]['content'] as List).cast<Map<String, Object?>>();
    expect(last.last['file_id'], 'file-bbb');
  });

  test('OpenAI：本轮附件与历史轮重复时只挂一次', () {
    final request = ChatRequest(
      provider: _provider,
      attachments: <Attachment>[img2],
      messages: <ChatTurn>[
        ChatTurn.user('第二张图', attachments: <Attachment>[img2]),
      ],
    );
    final body = OpenAiClient(provider: _provider).buildRequestBody(request);
    final messages = (body['messages'] as List).cast<Map<String, Object?>>();
    final content = (messages.first['content'] as List).cast<Map<String, Object?>>();
    final files = content.where((b) => b['type'] == 'file').toList();
    expect(files.length, 1);
    expect(files.single['file_id'], 'file-bbb');
  });

  test('OpenAI：没有附件时正文仍是纯字符串（不破坏老请求形状）', () {
    final request = ChatRequest(
      provider: _provider,
      messages: <ChatTurn>[const ChatTurn.user('只有文字')],
    );
    final body = OpenAiClient(provider: _provider).buildRequestBody(request);
    final messages = (body['messages'] as List).cast<Map<String, Object?>>();
    expect(messages.single['content'], '只有文字');
  });

  test('Anthropic：历史 user 轮的图片照样发 image block', () {
    final request = ChatRequest(
      provider: _provider,
      systemPrompt: 'sys',
      messages: <ChatTurn>[
        ChatTurn.user('第一张图', attachments: <Attachment>[img1]),
        const ChatTurn.assistant('看到了'),
        ChatTurn.user('第二张图', attachments: <Attachment>[img2]),
      ],
    );
    final body = AnthropicClient(provider: _provider).buildRequestBody(request);
    final messages = (body['messages'] as List).cast<Map<String, Object?>>();
    expect(messages.length, 3);

    final first = (messages.first['content'] as List).cast<Map<String, Object?>>();
    final firstImage = first.firstWhere((b) => b['type'] == 'image');
    final source = (firstImage['source'] as Map).cast<String, Object?>();
    expect(source['file_id'], 'file-aaa');

    final last = (messages.last['content'] as List).cast<Map<String, Object?>>();
    final lastImage = last.firstWhere((b) => b['type'] == 'image');
    final lastSource = (lastImage['source'] as Map).cast<String, Object?>();
    expect(lastSource['file_id'], 'file-bbb');
  });
}
