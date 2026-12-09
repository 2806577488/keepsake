/// Keepsake（留声）— 会话 → 可分享的 Markdown 文本（v0.4.49）。
///
/// 为什么单独一个文件：分享文本要能被测试固定（标题、时间、附件注记），
/// 不能把格式逻辑揉进 `chat_screen` 的私有方法里。
library;

import 'chat_controller.dart';

/// 分享文本的长度上限。
///
/// Android 的分享走 Intent，字符串经 Binder 传递有约 1MB 的硬限制；这里留一半
/// 余量，超过就改走「分享会话文件」（ZIP）——比偷偷截断用户内容诚实。
const int kShareTextLimit = 200000;

/// 标题为空时的兜底。
const String kShareUntitledTitle = '未命名会话';

/// 一段会话 → 分享用 Markdown。
///
/// - 只带正文与附件注记，**不带思考过程**（对话导出文件里也没有）；
/// - [at] 只用于页脚时间，测试可固定。
String shareMarkdownOf({
  required String title,
  required List<ChatMessage> messages,
  DateTime? at,
}) {
  final buffer = StringBuffer();
  final heading = title.trim().isEmpty ? kShareUntitledTitle : title.trim();
  buffer.writeln('# $heading');
  buffer.writeln();
  buffer.writeln('> 导出自 Keepsake（留声） · ${_formatTime(at ?? DateTime.now())}');
  buffer.writeln();

  for (final message in messages) {
    final text = message.text.trim();
    final attachments = message.attachments;
    // 思考/工具块没有正文也没有附件：跳过，不要留下空角色行。
    if (text.isEmpty && attachments.isEmpty) continue;
    buffer.writeln(message.role == 'user' ? '**我**' : '**助手**');
    buffer.writeln();
    if (text.isNotEmpty) {
      buffer.writeln(text);
      buffer.writeln();
    }
    if (attachments.isNotEmpty) {
      final names = <String>[
        for (final attachment in attachments)
          if (attachment.fileName.trim().isNotEmpty) attachment.fileName.trim(),
      ];
      buffer.writeln(
        '（附件 ${attachments.length} 个'
        '${names.isEmpty ? '' : '：${names.join('、')}'}）',
      );
      buffer.writeln();
    }
  }
  return buffer.toString();
}

String _formatTime(DateTime time) =>
    '${time.year}-${_pad(time.month)}-${_pad(time.day)} '
    '${_pad(time.hour)}:${_pad(time.minute)}';

String _pad(int value) => value.toString().padLeft(2, '0');
