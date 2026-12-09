/// Keepsake（留声）— 全局搜索的「可见正文」与命中片段（v0.4.52）。
///
/// 为什么需要：搜索 SQL 直接 `LIKE` 的是 `messages.content`（blocks JSON），
/// 里面既有正文也有**思考过程**。含思考的匹配会让结果看起来完全不相关——
/// 用户搜「混淆」，命中的却是模型内心独白里的「别搞混 / 混淆」，
/// 列表中展示的片段也全是思考原文。
///
/// 这里统一只认用户看得见的正文：`text` / `code` / `mermaid`。
library;

import '../../core/chat/blocks.dart';

/// 消息内容（blocks JSON）→ 用户可见正文（不含思考、联网结果、附件占位）。
String visibleSearchText(String content) {
  final buffer = StringBuffer();
  for (final block in decodeBlocks(content)) {
    final String? text = switch (block.type) {
      BlockType.text || BlockType.code || BlockType.mermaid => block.text,
      BlockType.thinking ||
      BlockType.webSearchResult ||
      BlockType.webSearchToolResult ||
      BlockType.image ||
      BlockType.file ||
      BlockType.unknown =>
        null,
    };
    if (text == null || text.trim().isEmpty) continue;
    if (buffer.isNotEmpty) buffer.write(' ');
    buffer.write(text);
  }
  // 压平空白：搜索结果只有两行，换行会在列表里变成空洞。
  return buffer.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
}

/// 这条消息的可见正文是否包含 [query]（大小写不敏感）。
bool contentMatchesQuery(String content, String query) {
  final needle = query.trim().toLowerCase();
  if (needle.isEmpty) return false;
  return visibleSearchText(content).toLowerCase().contains(needle);
}

/// 命中片段：取 [query] 前后各 [radius] 个字符，两端补 `…`。
///
/// 正文里找不到（例如只命中标题）时返回开头 [radius] 个字符。
String snippetAroundMatch(String text, String query, {int radius = 60}) {
  final flat = text.trim();
  if (flat.isEmpty) return '';
  final needle = query.trim().toLowerCase();
  final int index = needle.isEmpty ? -1 : flat.toLowerCase().indexOf(needle);
  if (index < 0) {
    return flat.length <= radius * 2 ? flat : '${flat.substring(0, radius * 2)}…';
  }
  final int start = (index - radius).clamp(0, flat.length);
  final int end = (index + needle.length + radius).clamp(0, flat.length);
  final buffer = StringBuffer();
  if (start > 0) buffer.write('…');
  buffer.write(flat.substring(start, end));
  if (end < flat.length) buffer.write('…');
  return buffer.toString();
}
