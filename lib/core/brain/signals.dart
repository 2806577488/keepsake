/// Keepsake（留声）— 对话里的「信号」识别（纯规则、零模型、可解释）。
///
/// 情绪层和人格层都从同一套信号里读：情绪看「用户此刻怎么样」，
/// 人格看「用户习惯怎么表达」。这里只做识别，不做任何状态更新。
///
/// v0.4.55（对齐 dsh-brain v2.3.1）：关键词命中改为**逐次出现 + 否定前缀跳过**，
/// 所以「我不累 / 不困 / 今天不加班了」不算累、「不开心 / 没成功 / 并不爽」不算开心；
/// 英文词（`emo` / `thx` / `thanks`）要求词边界；问句不再把「吧」当疑问
///（「好吧」不是提问，「吗 / 呢 / 嘛 / ？ / 怎么 / 为什么」仍然是）。
library;

/// 一轮用户输入里识别出的信号。
class UserSignals {
  const UserSignals({
    required this.ids,
    this.tired = false,
    this.frustrated = false,
    this.sad = false,
    this.joy = false,
    this.thanks = false,
    this.question = false,
    this.work = false,
    this.longInput = false,
    this.shortInput = false,
    this.affection = false,
    this.directStyle = false,
    this.detailStyle = false,
    this.humor = false,
  });

  /// 命中的信号名（落库/调试用，稳定的小写英文）。
  final List<String> ids;

  final bool tired;
  final bool frustrated;
  final bool sad;
  final bool joy;
  final bool thanks;
  final bool question;
  final bool work;
  final bool longInput;
  final bool shortInput;

  /// 「喜欢你 / 谢谢你陪我」这类关系信号。
  final bool affection;

  /// 「直接说 / 简单点 / 别废话」。
  final bool directStyle;

  /// 「详细点 / 展开说说 / 为什么」。
  final bool detailStyle;

  /// 玩笑 / 表情。
  final bool humor;

  bool get isNeutral => ids.isEmpty;

  @override
  String toString() => 'UserSignals(${ids.join('+')})';
}

/// 情绪类关键词（用户状态）。
const List<String> kTiredWords = <String>[
  '累',
  '困',
  '熬夜',
  '加班',
  '没睡',
  '疲惫',
  '忙死',
  '好忙',
  '喘口气',
  '顶不住',
];

const List<String> kFrustratedWords = <String>[
  '烦',
  '气死',
  '崩溃',
  '无语',
  '郁闷',
  '难顶',
  '受不了',
  '又错了',
  '搞不定',
  '失败',
  '吐了',
  '服了',
];

const List<String> kSadWords = <String>[
  '难过',
  '难受',
  '想哭',
  '哭',
  '失落',
  '伤心',
  '焦虑',
  'emo',
  '孤单',
  '委屈',
];

const List<String> kJoyWords = <String>[
  '开心',
  '高兴',
  '太好了',
  '爽',
  '哈哈',
  '笑死',
  '棒',
  '不错',
  '舒服',
  '兴奋',
  '好耶',
];

const List<String> kThanksWords = <String>[
  '谢谢',
  '感谢',
  '辛苦',
  '多谢',
  'thx',
  'thanks',
];

const List<String> kWorkWords = <String>[
  '代码',
  '项目',
  '编译',
  '构建',
  '测试',
  '报错',
  '部署',
  '接口',
  '需求',
  '打包',
];

const List<String> kAffectionWords = <String>[
  '喜欢你',
  '爱你',
  '想你',
  '陪我',
  '你在真好',
  '舍不得',
];

const List<String> kDirectWords = <String>[
  '直接说',
  '简单点',
  '简短点',
  '别废话',
  '说重点',
  '就告诉我',
];

const List<String> kDetailWords = <String>[
  '详细点',
  '展开说说',
  '为什么',
  '怎么实现',
  '说说思路',
];

const List<String> kHumorWords = <String>[
  '哈哈',
  '😂',
  '笑死',
  '好玩',
  '有趣',
  '开玩笑',
];

/// 否定前缀：命中词前面紧挨着这些词时，视为被否定（「不累」不是累）。
///
/// v0.4.55（对齐 dsh-brain v2.3.1 的 `NEGATION_PREFIXES`）：长的放前面，先匹配
/// 「不怎么 / 并不 / 不太」这类多字组合。**不含「别」**——「别」更多是祈使
///（别烦我 / 别急），当否定会把真实情绪判反。
const List<String> _kNegationPrefixes = <String>[
  '不怎么',
  '毫不',
  '並不',
  '并不',
  '不太',
  '才不',
  '不',
  '没',
  '无',
  '未',
  '非',
];

/// 以否定字结尾但其实不是否定的常见词（「特别累」「个别烦」）。
const List<String> _kNonNegationWords = <String>['特别', '个别', '分别'];

bool _isAsciiWord(String word) => RegExp(r'^[a-z]+$').hasMatch(word);

bool _isAsciiAlnum(String char) =>
    char.length == 1 && RegExp(r'[a-z0-9]').hasMatch(char);

/// 命中位置 [index] 前紧挨的 1–3 个字是否是「不 / 没 / 不太 / 并不 …」。
bool _negatedAt(String lowerText, int index) {
  for (final word in _kNonNegationWords) {
    final start = index - word.length;
    if (start >= 0 && lowerText.startsWith(word, start)) return false;
  }
  for (final prefix in _kNegationPrefixes) {
    final start = index - prefix.length;
    if (start >= 0 && lowerText.startsWith(prefix, start)) return true;
  }
  return false;
}

/// 某个词是否**真的**命中：逐次出现检查，被否定前缀否掉的那次跳过；
/// 英文词（`emo` / `thx` / `thanks`）要求左右不是字母数字，避免 `emoji` 命中 `emo`。
bool _hitsWord(String lowerText, String word) {
  final needle = word.toLowerCase();
  if (needle.isEmpty) return false;
  final asciiWord = _isAsciiWord(needle);
  var from = 0;
  while (from <= lowerText.length) {
    final index = lowerText.indexOf(needle, from);
    if (index < 0) return false;
    final before = index > 0 ? lowerText[index - 1] : '';
    final after = index + needle.length < lowerText.length
        ? lowerText[index + needle.length]
        : '';
    if (asciiWord && (_isAsciiAlnum(before) || _isAsciiAlnum(after))) {
      from = index + 1;
      continue;
    }
    if (!_negatedAt(lowerText, index)) return true;
    from = index + 1;
  }
  return false;
}

bool _containsAny(String text, List<String> words) {
  final lower = text.toLowerCase();
  for (final word in words) {
    if (_hitsWord(lower, word)) return true;
  }
  return false;
}

/// 识别一轮用户输入（纯函数；同一文本多次调用结果一致）。
UserSignals analyzeUserText(String text) {
  final value = text.trim();
  final lower = value.toLowerCase();
  final ids = <String>[];

  final tired = _containsAny(value, kTiredWords);
  if (tired) ids.add('tired');
  final frustrated = _containsAny(value, kFrustratedWords);
  if (frustrated) ids.add('frustrated');
  final sad = _containsAny(value, kSadWords);
  if (sad) ids.add('sad');
  final joy = _containsAny(value, kJoyWords);
  if (joy) ids.add('joy');
  final thanks = _containsAny(lower, kThanksWords);
  if (thanks) ids.add('thanks');
  final work = _containsAny(value, kWorkWords);
  if (work) ids.add('work');
  final affection = _containsAny(value, kAffectionWords);
  if (affection) ids.add('affection');
  final humor = _containsAny(lower, kHumorWords);
  if (humor) ids.add('humor');
  final directStyle = _containsAny(value, kDirectWords);
  if (directStyle) ids.add('direct');
  final detailStyle = _containsAny(value, kDetailWords);
  if (detailStyle) ids.add('detail');

  // 问句：问号结尾，或以「吗 / 呢 / 嘛」收尾，或含疑问词。
  // v2.3.1：「吧」不算疑问（「好吧」不是提问），所以这里**没有**「吧」分支。
  final question = RegExp(r'[?？]\s*$').hasMatch(value) ||
      RegExp(r'(?:吗|呢|嘛|么)\s*$').hasMatch(value) ||
      value.contains('怎么') ||
      value.contains('为什么') ||
      value.contains('如何') ||
      value.contains('是不是');
  if (question) ids.add('question');

  final longInput = value.length >= 120;
  if (longInput) ids.add('long');
  final shortInput = value.isNotEmpty && value.length <= 12;
  if (shortInput) ids.add('short');

  return UserSignals(
    ids: List<String>.unmodifiable(ids),
    tired: tired,
    frustrated: frustrated,
    sad: sad,
    joy: joy,
    thanks: thanks,
    question: question,
    work: work,
    longInput: longInput,
    shortInput: shortInput,
    affection: affection,
    directStyle: directStyle,
    detailStyle: detailStyle,
    humor: humor,
  );
}
