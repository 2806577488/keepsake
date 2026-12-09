import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/features/chat/chat_controller.dart';
import 'package:keepsake/features/chat/share_text.dart';

ChatMessage _msg({
  required String role,
  required String text,
  List<ChatAttachmentView> attachments = const <ChatAttachmentView>[],
}) =>
    ChatMessage(
      id: '$role-${text.hashCode}',
      role: role,
      createdAt: DateTime(2026, 12, 9, 22, 30),
      text: text,
      attachments: attachments,
    );

void main() {
  test('分享文本：标题、时间、双方正文都在，思考过程不进', () {
    final markdown = shareMarkdownOf(
      title: '那块扩大的是胃吗？',
      messages: <ChatMessage>[
        _msg(role: 'user', text: '那块扩大的是胃吗？'),
        _msg(role: 'assistant', text: '**就是胃（含气）**，医生说积气是准确的。'),
      ],
      at: DateTime(2026, 12, 9, 22, 30),
    );

    expect(markdown.startsWith('# 那块扩大的是胃吗？'), isTrue);
    expect(markdown.contains('2026-12-09 22:30'), isTrue);
    expect(markdown.contains('**我**'), isTrue);
    expect(markdown.contains('**助手**'), isTrue);
    expect(markdown.contains('就是胃（含气）'), isTrue);
  });

  test('空标题回退「未命名会话」', () {
    final markdown = shareMarkdownOf(
      title: '   ',
      messages: <ChatMessage>[_msg(role: 'user', text: '你好')],
      at: DateTime(2026, 12, 9),
    );
    expect(markdown.contains('# $kShareUntitledTitle'), isTrue);
  });

  test('只有图片的消息也会留下附件注记，空消息跳过', () {
    final markdown = shareMarkdownOf(
      title: 't',
      messages: <ChatMessage>[
        _msg(role: 'user', text: ''),
        _msg(
          role: 'user',
          text: '看这张',
          attachments: const <ChatAttachmentView>[
            ChatAttachmentView(id: 'a1', fileName: '腹部.jpg'),
            ChatAttachmentView(id: 'a2', fileName: 'CT.png'),
          ],
        ),
      ],
      at: DateTime(2026, 12, 9),
    );
    expect(markdown.contains('（附件 2 个：腹部.jpg、CT.png）'), isTrue);
    // 空消息不产生孤立的「我」行：全文只有一处。
    expect('**我**'.allMatches(markdown).length, 1);
  });
}
