/// Keepsake（留声）— 通用文本新颖度（纯函数，零 IO）。
///
/// 后台「从对话里抽东西」的任务（文游信念/词汇、实体字段）都需要判断：
/// **这段文本相对已知内容/最近几轮，有多少是新的**。这里只放与领域无关的
/// 计算，阈值与调度留给各自的调用方。
///
/// 口径：去掉空白/标点后按字符 bigram 取集合，计算未覆盖率。
/// 中文按字、英文按小写字母；对短句（<2 字符）返回空集。
library;

/// 去标点/空白后的字符 bigram 集合。
///
/// 少于 2 个字符返回空集（此时 [textNovelty] 记 0）。
Set<String> textBigrams(String? text) {
  final normalized = _normalize(text);
  final runes = normalized.runes.toList(growable: false);
  if (runes.length < 2) return const <String>{};
  final grams = <String>{};
  for (var index = 0; index + 1 < runes.length; index += 1) {
    grams.add(String.fromCharCodes(runes, index, index + 2));
  }
  return grams;
}

/// [text] 的 bigram 中，没有出现在 [history] 里的比例（0..1）。
///
/// [history] 的条目可以是 `String`、带 `text` / `statement` / `term` /
/// `description` 字段的 `Map`，或任意实现了 `toString()` 的对象
/// （文游的 `WenyouBelief` / `WenyouVocabulary` 会在 `toString` 里带上正文）。
double textNovelty(String? text, Iterable<Object?> history) {
  final grams = textBigrams(text);
  if (grams.isEmpty) return 0;
  final known = <String>{};
  for (final entry in history) {
    known.addAll(textBigrams(textOf(entry)));
  }
  if (known.isEmpty) return 1;
  var hit = 0;
  for (final gram in grams) {
    if (!known.contains(gram)) hit += 1;
  }
  return hit / grams.length;
}

/// 从一条历史记录里取正文（String / Map / 其它对象的兜底）。
String textOf(Object? entry) {
  if (entry == null) return '';
  if (entry is String) return entry;
  if (entry is Map) {
    for (final key in <String>['text', 'statement', 'term', 'description']) {
      final value = entry[key];
      if (value is String && value.trim().isNotEmpty) return value;
    }
  }
  return entry.toString();
}

String _normalize(String? text) {
  final lower = (text ?? '').toLowerCase();
  return lower.replaceAll(RegExp(r'[^a-z0-9\u4e00-\u9fff]+'), '');
}
