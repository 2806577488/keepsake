/// Keepsake（留声）— Kado 回复正文的客户端广告过滤。
///
/// Kado Managed Free 会把赞助/自推广文案直接追加进 `choices[].message.content`
/// （流式则是 `delta.content`）：例如结尾的 `---` + `*Sponsored by Kado*：本次对话由
/// Kado 的免费 AI 推理... https://kado.so/g/discord-invite`，或 `> 另外，...` 推广段。
/// 这些不是用户要的正文；这里在展示/落库前过滤掉，不改其它平台。
///
/// 采用**按行缓冲**：完整行到达后再判断，避免把 `> 另外，...（Sponsored by Kado）`
/// 这类广告前半句先流给 UI；同时只扣住尾部空行/分隔线，正文仍然逐行流式显示。
/// 一旦识别为广告，因 Kado 的推广总在回答末尾，后续内容一并丢弃。
library;

/// Kado 正文广告过滤器（纯 Dart，可单独测试）。
class KadoAdFilter {
  String _partial = '';
  String _pendingSeparators = '';
  bool _suppressing = false;
  bool _finished = false;

  /// 喂入一段增量内容，返回**当前可以安全展示**的文本（可能为空）。
  String add(String chunk) {
    if (chunk.isEmpty || _finished || _suppressing) return '';
    _partial += chunk;
    final out = StringBuffer();
    while (true) {
      final newline = _partial.indexOf('\n');
      if (newline < 0) break;
      final line = _partial.substring(0, newline + 1);
      _partial = _partial.substring(newline + 1);
      out.write(_handleLine(line));
      if (_suppressing) break;
    }
    // 普通正文未换行时也立即流给 UI；只有可能长成广告的行（引用/强调开头、
    // 含 Kado/Sponsor/推广链接等）才扣到整行完成再判断。
    if (!_suppressing && _partial.isNotEmpty && !_mayBecomeAd(_partial)) {
      out.write(_pendingSeparators);
      _pendingSeparators = '';
      out.write(_partial);
      _partial = '';
    }
    return out.toString();
  }

  /// 结束一轮回复：返回尚未吐出的安全尾文；若尾部是广告则丢弃它和之前暂存的分隔线。
  String finish() {
    if (_finished) return '';
    _finished = true;
    if (_suppressing) {
      _partial = '';
      _pendingSeparators = '';
      return '';
    }
    final out = StringBuffer();
    final rest = _partial;
    _partial = '';
    if (rest.isNotEmpty) {
      final trimmed = rest.trim();
      if (trimmed.isEmpty || _isSeparatorOnly(trimmed)) {
        _pendingSeparators += rest;
      } else if (_looksLikeAdLine(trimmed)) {
        _pendingSeparators = '';
        _suppressing = true;
        return '';
      } else {
        out.write(_pendingSeparators);
        _pendingSeparators = '';
        out.write(rest);
      }
    }
    if (!_suppressing) {
      out.write(_pendingSeparators);
      _pendingSeparators = '';
    }
    return out.toString();
  }

  /// 一次性过滤整段文本（非流式回退/测试便捷入口）。
  static String sanitize(String text) {
    if (text.isEmpty) return text;
    final filter = KadoAdFilter();
    return filter.add(text) + filter.finish();
  }

  String _handleLine(String line) {
    if (_suppressing) return '';
    final trimmed = line.trim();
    if (trimmed.isEmpty || _isSeparatorOnly(trimmed)) {
      _pendingSeparators += line;
      return '';
    }
    if (_looksLikeAdLine(trimmed)) {
      _pendingSeparators = '';
      _suppressing = true;
      return '';
    }
    // 普通行的行尾换行也先扣住：若下一行就是广告，不把正文后的空行残留下来。
    final ending = line.endsWith('\r\n')
        ? '\r\n'
        : (line.endsWith('\n') ? '\n' : '');
    final content = ending.isEmpty
        ? line
        : line.substring(0, line.length - ending.length);
    final out = '$_pendingSeparators$content';
    _pendingSeparators = ending;
    return out;
  }

  static bool _isSeparatorOnly(String trimmed) =>
      RegExp(r'^(?:[-*_]\s*){3,}$').hasMatch(trimmed);

  static bool _mayBecomeAd(String partial) {
    final lower = partial.trimLeft().toLowerCase();
    if (lower.isEmpty) return true;
    if (lower.startsWith(RegExp(r'[>*_+\-]'))) return true;
    final riskyPrefixes = <String>[
      'sponsored',
      '赞助',
      '推广',
      '广告',
      '本次对话',
      '另外',
      '顺带',
      '顺便',
      '合作',
      '优惠',
    ];
    for (final prefix in riskyPrefixes) {
      if (lower.startsWith(prefix)) return true;
    }
    final riskyFragments = <String>[
      'kado',
      'discord',
      'sponsored',
      '赞助',
      '推广',
      '本次对话',
      'http',
      'www.',
    ];
    for (final fragment in riskyFragments) {
      if (lower.contains(fragment)) return true;
    }
    return false;
  }

  static bool _looksLikeAdLine(String line) {
    final s = line.toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    final kadoTrackedLink = RegExp(
      r'(?:https?://)?(?:www\.)?(?:api\.)?kado\.so/(?:r/|g/)',
    ).hasMatch(s);
    final promoHost =
        s.contains('kado.so/g/discord') ||
        s.contains('kado.so/r/') ||
        s.contains('api.kado.so/r/') ||
        s.contains('discord.gg/');
    final sponsorDisclosure =
        s.contains('sponsored by kado') ||
        s.contains('赞助') ||
        s.contains('推广') ||
        (s.contains('广告') && s.contains('kado'));
    final houseAdCopy =
        s.contains('本次对话由 kado') ||
        s.contains('本次对话由kado') ||
        s.contains('本次对话由 kado 免费') ||
        s.contains('kado 的免费 ai') ||
        s.contains('kado的免费ai') ||
        s.contains('kado 免费 ai') ||
        s.contains('kado免费ai') ||
        (s.contains('kado') &&
            (s.contains('discord 社区') ||
                s.contains('discord社区') ||
                s.contains('discord-invite')));
    if (kadoTrackedLink && (sponsorDisclosure || houseAdCopy)) return true;
    if (promoHost && (sponsorDisclosure || houseAdCopy)) return true;
    if (sponsorDisclosure && houseAdCopy && s.contains('kado')) return true;
    // 带 tracked 链接的合作伙伴优惠行：Kado 会附赞助披露；这里即便文案被改写也按广告处理。
    if (RegExp(r'(?:https?://)?(?:api\.)?kado\.so/r/').hasMatch(s)) return true;
    // 单独的 Kado 自推广邀请链接：只删除作为尾行的链接所在行。
    if (s.contains('kado.so/g/discord')) return true;
    return false;
  }
}
