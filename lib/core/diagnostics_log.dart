/// Keepsake（留声）— 进程内错误日志环形缓冲（v0.4.68）。
///
/// 只保留最近 [maxEntries] 条，内存态、不落盘；写诊断日志时一起导出。
/// **不记录聊天正文**，只记录错误事件 + 已脱敏的错误文本。
library;

/// 一条错误日志。
class DiagnosticsEntry {
  const DiagnosticsEntry({
    required this.at,
    required this.event,
    this.detail = '',
  });

  final DateTime at;
  final String event;

  /// 已脱敏、已截断的错误文本（不含堆栈全文）。
  final String detail;

  String get line {
    final time = at.toIso8601String().substring(11, 19);
    return detail.isEmpty ? '[$time] $event' : '[$time] $event · $detail';
  }
}

/// 最近错误日志（环形缓冲，最多 [maxEntries] 条）。
class DiagnosticsLog {
  DiagnosticsLog._();

  static const int maxEntries = 50;

  static final List<DiagnosticsEntry> _entries = <DiagnosticsEntry>[];

  /// 记录一条错误；[error] / [stack] 只留脱敏后的短文本。
  static void record(String event, {Object? error, StackTrace? stack}) {
    final detail = <String>[];
    if (error != null) {
      final text = redact('$error').trim();
      if (text.isNotEmpty) detail.add(_truncate(text, 500));
    }
    if (stack != null) {
      final first = stack.toString().split('\n').take(4).join(' | ');
      final text = redact(first).trim();
      if (text.isNotEmpty) detail.add(_truncate(text, 800));
    }
    _entries.add(
      DiagnosticsEntry(
        at: DateTime.now(),
        event: _truncate(redact(event).trim(), 120),
        detail: detail.join(' :: '),
      ),
    );
    if (_entries.length > maxEntries) {
      _entries.removeRange(0, _entries.length - maxEntries);
    }
  }

  /// 最近 [limit] 条（旧 → 新）。
  static List<DiagnosticsEntry> snapshot({int limit = maxEntries}) {
    if (limit <= 0) return const <DiagnosticsEntry>[];
    final start = _entries.length > limit ? _entries.length - limit : 0;
    return List<DiagnosticsEntry>.unmodifiable(_entries.sublist(start));
  }

  static bool get isEmpty => _entries.isEmpty;

  static void clear() => _entries.clear();

  /// 去掉常见的密钥形态，避免诊断包泄露。
  static String redact(String input) {
    var text = input;
    text = text.replaceAll(RegExp(r'sk-[A-Za-z0-9_\-]{8,}'), 'sk-***');
    // GitHub classic（ghp_/gho_/...）与 fine-grained（github_pat_）Token。
    text = text.replaceAll(
      RegExp(r'\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\b'),
      '***',
    );
    text = text.replaceAll(
      RegExp(r'Bearer\s+[A-Za-z0-9._\-]+', caseSensitive: false),
      'Bearer ***',
    );
    text = text.replaceAllMapped(
      RegExp(
        r'(api[_-]?key|token|password)\s*[=:]\s*[^\s,;]+',
        caseSensitive: false,
      ),
      (Match match) => '${match.group(1)}=***',
    );
    return text;
  }

  static String _truncate(String text, int max) =>
      text.length <= max ? text : '${text.substring(0, max)}…';
}
