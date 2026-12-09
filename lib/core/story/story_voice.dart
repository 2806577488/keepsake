/// Keepsake（留声）— 文游插件：角色声音层（纯函数，零 IO）。
///
/// 这是 DSH `dsh-story` 仓库 `src/voice.js` 的 **Dart 移植**（同一份语义），
/// 对应 `story-work/wenyou/DESIGN-wenyou-plugin.md` §5 的六条规则里可纯规则判定的部分：
///
///   - 信念 B 的校验（anchor 必填、confidence 0..1、statement 非空）与修正链
///     （`supersededBy`，旧行不删）；
///   - 词表外术语（`voice-out-of-vocab`）；
///   - 自引重叠（`voice-self-quote`，n-gram 比例）；
///   - 比喻保留比例（`episode-metaphor-flattened`）；
///   - 注入选择（top-k 信念 + 词汇子集）；
///   - 小齿评测（`judgeVoiceLine` / `evaluateVoiceFixture`）。
///
/// 边界（与上游一致）：
///   - **不读文件、不写文件、不 import Flutter / 数据库**，纯函数方便单测；
///   - 信念置信度是**角色自己的确信度**，不是事实置信度；
///   - 输出级规则只做观测，不硬改写模型文本。
///
/// 与 JS 版的实现差异（只影响实现手段，不影响判定）：
///   - Dart 的 `RegExp` 不支持 lookbehind，ASCII 词的词边界改为手写扫描；
///   - Unicode 长度按码点（`runes`）计算，与 JS 的 `[...text]` 一致。
library;

import 'dart:convert';

// ---------------------------------------------------------------------------
// 常量（与 voice.js 1:1）
// ---------------------------------------------------------------------------

/// 信念置信度区间（角色自己的确信度，不是事实置信度）。
const double kBeliefConfidenceMin = 0;
const double kBeliefConfidenceMax = 1;

/// 字段长度上限（校验用，超长视为把整段话塞进来了）。
const int kBeliefAnchorMaxChars = 120;
const int kBeliefStatementMaxChars = 2000;

/// 注入配额（设计：信念 top-3、词汇子集 ≤8）。
const int kDefaultPromptBeliefLimit = 3;
const int kDefaultVocabularyLimit = 8;

/// 自引检测默认 n-gram 长度。
const int kDefaultSelfQuoteN = 5;

/// 关键术语长度区间（只限关键概念，不是全部词汇）。
const int kVocabTermMinChars = 2;
const int kVocabTermMaxChars = 24;

/// 小齿评测默认阈值。
class WenyouThresholds {
  const WenyouThresholds({
    this.ngram = 5,
    this.selfQuoteOverlap = 0.6,
    this.minAlivePerScenario = 2,
    this.minScenarioPassRate = 0.8,
  });

  final int ngram;
  final double selfQuoteOverlap;
  final int minAlivePerScenario;
  final double minScenarioPassRate;
}

/// 默认阈值（与 JS `DEFAULT_VOICE_THRESHOLDS` 一致）。
const WenyouThresholds kDefaultWenyouThresholds = WenyouThresholds();

/// 判定标签（与 JS `VOICE_LABELS` 一致）。
const String kWenyouLabelDead = 'dead';
const String kWenyouLabelAlive = 'alive';
const String kWenyouLabelFakeAlive = 'fake_alive';

/// 判定标签的中文展示名（只用于 UI）。
String wenyouLabelName(String label) => switch (label) {
  kWenyouLabelAlive => 'alive（活着）',
  kWenyouLabelFakeAlive => 'fake_alive（像活的）',
  kWenyouLabelDead => 'dead（死的）',
  _ => label,
};

final RegExp _quoteWrapper = RegExp(r'^[「『“"\u0027]+|[」』”"\u0027]+$');
final RegExp _whitespaceRun = RegExp(r'\s+');
final RegExp _nonGram = RegExp(r'[\s\p{P}\p{S}]+', unicode: true);
final RegExp _asciiWord = RegExp(r'^[\x20-\x7e]+$');
final RegExp _newlineLike = RegExp(r'[\r\n\t]');

// ---------------------------------------------------------------------------
// 小工具
// ---------------------------------------------------------------------------

bool _isNonEmptyString(Object? value) =>
    value is String && value.trim().isNotEmpty;

String _lower(Object? text) => (text ?? '').toString().toLowerCase();

int _codePointLength(String text) => text.runes.length;

String _normalizeTermText(String? raw) {
  if (raw == null) return '';
  return raw
      .trim()
      .replaceAll(_whitespaceRun, ' ')
      .replaceAll(_quoteWrapper, '')
      .trim();
}

String _newBeliefId() {
  final stamp = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
  final salt = DateTime.now().hashCode.toRadixString(36);
  return 'wy-bel-$stamp-${salt.length > 6 ? salt.substring(0, 6) : salt}';
}

bool _isAsciiAlnumCode(int? code) {
  if (code == null) return false;
  return (code >= 0x30 && code <= 0x39) || (code >= 0x61 && code <= 0x7a);
}

/// JS `termInText` 的等价实现：ASCII 词按词边界（`(?<![a-z0-9])…(?![a-z0-9])`，忽略大小写），
/// 非 ASCII 词直接子串匹配（区分大小写，与 JS `includes` 一致）。
bool wenyouTermInText(String text, String term) {
  if (term.isEmpty) return false;
  if (!_asciiWord.hasMatch(term)) return text.contains(term);
  final haystack = text.toLowerCase();
  final needle = term.toLowerCase();
  var index = haystack.indexOf(needle);
  while (index >= 0) {
    final before = index == 0 ? null : haystack.codeUnitAt(index - 1);
    final afterIndex = index + needle.length;
    final after = afterIndex >= haystack.length
        ? null
        : haystack.codeUnitAt(afterIndex);
    if (!_isAsciiAlnumCode(before) && !_isAsciiAlnumCode(after)) return true;
    index = haystack.indexOf(needle, index + 1);
  }
  return false;
}

/// 词表条目：一条「角色自己的说法」。
class WenyouVocabulary {
  const WenyouVocabulary({
    required this.term,
    this.definition = '',
    this.origin = 'user_said',
    this.approved = false,
    required this.createdAt,
  });

  final String term;
  final String definition;

  /// `user_said` / `world_object` / `model_proposed` / `imported`。
  final String origin;

  /// `model_proposed` 必须批准后才可注入。
  final bool approved;
  final DateTime createdAt;

  static const List<String> origins = <String>[
    'user_said',
    'world_object',
    'model_proposed',
    'imported',
  ];

  static String originName(String origin) => switch (origin) {
    'user_said' => '用户说过',
    'world_object' => '世界里的物',
    'model_proposed' => '模型提议',
    'imported' => '导入',
    _ => origin,
  };

  WenyouVocabulary copyWith({bool? approved}) => WenyouVocabulary(
    term: term,
    definition: definition,
    origin: origin,
    approved: approved ?? this.approved,
    createdAt: createdAt,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'term': term,
    'definition': definition,
    'origin': origin,
    'approved': approved ? 1 : 0,
    'created_at': createdAt.toIso8601String(),
  };

  static WenyouVocabulary? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final term = vocabularyTerm(raw);
    if (term == null) return null;
    final origin = originOf(raw['origin']);
    final createdAt = DateTime.tryParse(
      (raw['created_at'] ?? raw['createdAt'] ?? '').toString(),
    );
    return WenyouVocabulary(
      term: term,
      definition: (raw['definition'] ?? '').toString(),
      origin: origin,
      approved: raw['approved'] == true || raw['approved'] == 1,
      createdAt: createdAt ?? DateTime.now(),
    );
  }
}

/// 归一化 origin（未知一律按 `imported`，不假装是用户说的）。
String originOf(Object? raw) {
  final value = (raw ?? '').toString().trim();
  return WenyouVocabulary.origins.contains(value) ? value : 'imported';
}

/// 条目可以是纯字符串、[WenyouVocabulary] 或 JSON Map（取 `term`）。
String _termOf(Object? entry) {
  if (entry is String) return _normalizeTermText(entry);
  if (entry is WenyouVocabulary) return _normalizeTermText(entry.term);
  if (entry is Map) {
    final raw = entry['term'];
    if (raw is String) return _normalizeTermText(raw);
  }
  return '';
}

String _normalizeForNgram(String text) => _lower(text).replaceAll(_nonGram, '');

Set<String> _nGramSet(String normalizedText, int n) {
  final grams = <String>{};
  final chars = normalizedText.runes.toList(growable: false);
  for (var index = 0; index + n <= chars.length; index += 1) {
    grams.add(String.fromCharCodes(chars.sublist(index, index + n)));
  }
  return grams;
}

String _messageText(Object? message) {
  if (message is String) return message;
  if (message is Map) {
    final text = message['text'];
    if (text is String) return text;
  }
  return '';
}

// ---------------------------------------------------------------------------
// 1. 信念：校验 / 修正链
// ---------------------------------------------------------------------------

/// 一条信念（对应 `wy_belief` 一行）。
class WenyouBelief {
  const WenyouBelief({
    required this.id,
    required this.characterId,
    required this.statement,
    required this.confidence,
    required this.anchor,
    this.topic = '',
    this.evidenceTurnId,
    this.narrative = false,
    this.supersededBy,
    required this.createdAt,
  });

  final String id;
  final String characterId;
  final String topic;
  final String statement;
  final double confidence;
  final String anchor;
  final String? evidenceTurnId;

  /// 叙事态信念（只有 `narrative=true` 才参与叙事态注入）。
  final bool narrative;

  /// 指向新一条信念 id；`null` = 当前有效。旧行永不删。
  final String? supersededBy;
  final DateTime createdAt;

  bool get isSuperseded => (supersededBy ?? '').trim().isNotEmpty;

  WenyouBelief copyWith({String? supersededBy}) => WenyouBelief(
    id: id,
    characterId: characterId,
    topic: topic,
    statement: statement,
    confidence: confidence,
    anchor: anchor,
    evidenceTurnId: evidenceTurnId,
    narrative: narrative,
    supersededBy: supersededBy ?? this.supersededBy,
    createdAt: createdAt,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'character_id': characterId,
    'topic': topic,
    'statement': statement,
    'confidence': confidence,
    'anchor': anchor,
    'evidence_turn_id': evidenceTurnId,
    'narrative': narrative ? 1 : 0,
    'superseded_by': supersededBy,
    'created_at': createdAt.toIso8601String(),
  };

  /// 容错解析（脏数据返回 null，不抛错）。
  static WenyouBelief? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final createdAtRaw = (raw['created_at'] ?? raw['createdAt'] ?? '').toString();
    final evidence = raw['evidence_turn_id'] ?? raw['evidenceTurnId'];
    final superseded = raw['superseded_by'] ?? raw['supersededBy'];
    final belief = createBelief(
      id: _isNonEmptyString(raw['id']) ? raw['id'] as String : null,
      characterId: (raw['character_id'] ?? raw['characterId'] ?? '').toString(),
      statement: (raw['statement'] ?? '').toString(),
      anchor: (raw['anchor'] ?? '').toString(),
      confidence: raw['confidence'] is num
          ? (raw['confidence'] as num).toDouble()
          : null,
      topic: (raw['topic'] ?? '').toString(),
      evidenceTurnId: _isNonEmptyString(evidence) ? evidence as String : null,
      narrative:
          raw['narrative'] == true ||
          raw['narrative'] == 1 ||
          raw['narrative'] == '1',
      createdAt: createdAtRaw,
    );
    if (belief == null) return null;
    if (_isNonEmptyString(superseded)) {
      return belief.copyWith(supersededBy: (superseded as String).trim());
    }
    return belief;
  }
}

/// 校验并构造一条信念（对应 JS `createBelief`）。
///
/// 必填：`characterId` / `statement` / `anchor`；`confidence` 必须是 0..1 的数字。
/// 非法返回 `null`（数据来自模型抽取，脏数据不能打崩 App）。
WenyouBelief? createBelief({
  required String characterId,
  required String statement,
  required String anchor,
  double? confidence,
  String topic = '',
  String? evidenceTurnId,
  bool narrative = false,
  String? id,
  String? createdAt,
}) {
  final who = characterId.trim();
  if (who.isEmpty) return null;
  final text = statement.trim();
  if (text.isEmpty || text.length > kBeliefStatementMaxChars) return null;
  final anchorText = anchor.trim();
  if (anchorText.isEmpty || anchorText.length > kBeliefAnchorMaxChars) {
    return null;
  }
  final value = confidence;
  if (value == null || !value.isFinite) return null;
  if (value < kBeliefConfidenceMin || value > kBeliefConfidenceMax) return null;

  final parsedCreatedAt = createdAt == null
      ? null
      : DateTime.tryParse(createdAt.trim());
  final trimmedTopic = topic.trim();
  return WenyouBelief(
    id: _isNonEmptyString(id) ? id!.trim() : _newBeliefId(),
    characterId: who,
    topic: trimmedTopic.length <= 60
        ? trimmedTopic
        : String.fromCharCodes(trimmedTopic.runes.take(60)),
    statement: text,
    confidence: value,
    anchor: anchorText,
    evidenceTurnId: _isNonEmptyString(evidenceTurnId)
        ? evidenceTurnId!.trim()
        : null,
    narrative: narrative,
    createdAt: parsedCreatedAt ?? DateTime.now(),
  );
}

/// 修正信念：返回带 `supersededBy` 的副本（旧行不删不改）。非法入参返回 `null`。
WenyouBelief? supersedeBelief(WenyouBelief? old, String newId) {
  if (old == null) return null;
  final nextId = newId.trim();
  if (nextId.isEmpty) return null;
  if (old.id.trim() == nextId) return null;
  return old.copyWith(supersededBy: nextId);
}

/// 是否已被修正（已修正的旧行不参与注入）。
bool isWenyouBeliefSuperseded(WenyouBelief? belief) =>
    belief != null && belief.isSuperseded;

/// 沿 `supersededBy` 走完整条链（考古用）；断链/成环时停在断点。
List<WenyouBelief> beliefChain(List<WenyouBelief>? beliefs, String id) {
  if (beliefs == null) return const <WenyouBelief>[];
  final startId = id.trim();
  if (startId.isEmpty) return const <WenyouBelief>[];
  final byId = <String, WenyouBelief>{};
  for (final belief in beliefs) {
    if (belief.id.trim().isNotEmpty) byId[belief.id.trim()] = belief;
  }
  final start = byId[startId];
  if (start == null) return const <WenyouBelief>[];
  final chain = <WenyouBelief>[start];
  final seen = <String>{startId};
  var current = start;
  while (current.isSuperseded) {
    final nextId = current.supersededBy!.trim();
    if (seen.contains(nextId)) break;
    final next = byId[nextId];
    if (next == null) break;
    chain.add(next);
    seen.add(nextId);
    current = next;
  }
  return List<WenyouBelief>.unmodifiable(chain);
}

// ---------------------------------------------------------------------------
// 2. 观测
// ---------------------------------------------------------------------------

/// 找出 `statement` 里不在词表的关键术语（`voice-out-of-vocab`）。
///
/// `keyTerms` = 公共术语表 ∪ 已批准私人词（`Iterable` 或 `RegExp`）；
/// 只报「在 keyTerms 里但不在 V 里」的词；嵌套术语只报最长的。
List<String> validateVoice(
  String? statement,
  Iterable<Object?>? vocabulary, {
  Object? keyTerms,
}) {
  final text = statement ?? '';
  if (text.isEmpty) return const <String>[];

  final vocabTerms = <String>[];
  if (vocabulary != null) {
    for (final entry in vocabulary) {
      final term = _termOf(entry);
      if (term.isNotEmpty) vocabTerms.add(term);
    }
  }
  final vocabSet = vocabTerms.map(_lower).toSet();
  final textLower = _lower(text);

  final candidates = <String>[];
  final seen = <String>{};
  void pushCandidate(String raw) {
    final term = raw.trim();
    if (term.isEmpty) return;
    final key = _lower(term);
    if (seen.contains(key)) return;
    seen.add(key);
    candidates.add(term);
  }

  if (keyTerms is RegExp) {
    for (final match in keyTerms.allMatches(text)) {
      pushCandidate(match.group(0) ?? '');
    }
  } else if (keyTerms is Iterable) {
    for (final entry in keyTerms) {
      final term = _termOf(entry);
      if (term.isNotEmpty && wenyouTermInText(text, term)) {
        pushCandidate(term);
      }
    }
  }

  final longestFirst = <String>[];
  for (var index = 0; index < candidates.length; index += 1) {
    final lower = _lower(candidates[index]);
    var nested = false;
    for (var otherIndex = 0; otherIndex < candidates.length; otherIndex += 1) {
      if (otherIndex == index) continue;
      final otherLower = _lower(candidates[otherIndex]);
      if (otherLower.length > lower.length && otherLower.contains(lower)) {
        nested = true;
        break;
      }
    }
    if (!nested) longestFirst.add(candidates[index]);
  }

  final out = <String>[];
  for (final candidate in longestFirst) {
    final lower = _lower(candidate);
    if (vocabSet.contains(lower)) continue;
    var insideApproved = false;
    for (final approved in vocabTerms) {
      if (approved.length > candidate.length &&
          _lower(approved).contains(lower) &&
          textLower.contains(_lower(approved))) {
        insideApproved = true;
        break;
      }
    }
    if (!insideApproved) out.add(candidate);
  }
  return List<String>.unmodifiable(out);
}

/// 回复与最近 N 条助手消息的最大 n-gram 重叠比例（`voice-self-quote`）。
///
/// `recentAssistantMessages` 的条目可以是 `String` 或 `{'text': ...}` Map。
double selfQuoteOverlap(
  String? reply,
  Iterable<Object?>? recentAssistantMessages, [
  int? n,
]) {
  if (reply == null) return 0;
  if (recentAssistantMessages == null) return 0;
  final size = n ?? kDefaultSelfQuoteN;
  if (size < 1) return 0;
  final replyGrams = _nGramSet(_normalizeForNgram(reply), size);
  if (replyGrams.isEmpty) return 0;

  var maxRatio = 0.0;
  for (final message in recentAssistantMessages) {
    final text = _messageText(message);
    final grams = _nGramSet(_normalizeForNgram(text), size);
    if (grams.isEmpty) continue;
    var hit = 0;
    for (final gram in replyGrams) {
      if (grams.contains(gram)) hit += 1;
    }
    final ratio = hit / replyGrams.length;
    if (ratio > maxRatio) maxRatio = ratio;
  }
  return maxRatio;
}

/// 摘要保留原文比喻 token 的比例（`episode-metaphor-flattened`）。
double metaphorPreserved(
  String? originalText,
  String? summary,
  Iterable<Object?>? keyTerms,
) {
  if (originalText == null || summary == null) return 0;
  if (keyTerms == null) return 1;
  final tokens = <String>[];
  final seen = <String>{};
  for (final entry in keyTerms) {
    final term = _termOf(entry);
    if (term.isEmpty) continue;
    final key = _lower(term);
    if (seen.contains(key)) continue;
    seen.add(key);
    if (wenyouTermInText(originalText, term)) tokens.add(term);
  }
  if (tokens.isEmpty) return 1;
  final preserved = tokens
      .where((term) => wenyouTermInText(summary, term))
      .length;
  return preserved / tokens.length;
}

// ---------------------------------------------------------------------------
// 3. 注入选择 / 词汇子集
// ---------------------------------------------------------------------------

/// 挑本轮注入的信念（同话题 / 同 anchor 优先，top-k）。
///
/// 已修正的旧行永不注入；`narrativeOnly` 可再按叙事态过滤。
/// 打分：话题命中 +3；`anchorNames` 命中 +3；query 提到 anchor +2；confidence 细分。
List<WenyouBelief> chooseBeliefs(
  List<WenyouBelief?>? beliefs, {
  String query = '',
  List<String> anchorNames = const <String>[],
  bool narrativeOnly = false,
  int limit = kDefaultPromptBeliefLimit,
}) {
  if (beliefs == null) return const <WenyouBelief>[];
  final trimmedQuery = query.trim();
  final anchors = <String>{
    for (final name in anchorNames)
      if (_isNonEmptyString(name)) name.trim(),
  };
  final cap = limit < 0 ? 0 : limit;
  if (cap == 0) return const <WenyouBelief>[];

  final scored = <({WenyouBelief belief, double score})>[];
  for (final belief in beliefs) {
    if (belief == null || belief.statement.trim().isEmpty) continue;
    if (belief.isSuperseded) continue;
    if (narrativeOnly && !belief.narrative) continue;
    final topic = belief.topic.trim();
    final anchor = belief.anchor.trim();
    var score = 0.0;
    if (trimmedQuery.isNotEmpty && topic.isNotEmpty) {
      final topicLower = _lower(topic);
      final queryLower = _lower(trimmedQuery);
      if (queryLower.contains(topicLower) || topicLower.contains(queryLower)) {
        score += 3;
      }
    }
    if (anchor.isNotEmpty && anchors.contains(anchor)) {
      score += 3;
    } else if (anchor.isNotEmpty &&
        trimmedQuery.isNotEmpty &&
        _lower(trimmedQuery).contains(_lower(anchor))) {
      score += 2;
    }
    score += belief.confidence;
    scored.add((belief: belief, score: score));
  }

  scored.sort((left, right) {
    final byScore = right.score.compareTo(left.score);
    if (byScore != 0) return byScore;
    final byConfidence = right.belief.confidence.compareTo(
      left.belief.confidence,
    );
    if (byConfidence != 0) return byConfidence;
    final byCreated = right.belief.createdAt.compareTo(left.belief.createdAt);
    if (byCreated != 0) return byCreated;
    return left.belief.id.compareTo(right.belief.id);
  });
  return List<WenyouBelief>.unmodifiable(
    scored.take(cap).map((entry) => entry.belief),
  );
}

/// 校验并归一化词表 term（长度 2..24 码点、去引号/空白、禁换行）；非法返回 `null`。
String? vocabularyTerm(Object? value, {int? minChars, int? maxChars}) {
  final raw = switch (value) {
    final String text => text,
    final WenyouVocabulary entry => entry.term,
    final Map map => map['term'] is String ? map['term'] as String : null,
    _ => null,
  };
  if (raw == null) return null;
  final normalized = _normalizeTermText(raw);
  if (normalized.isEmpty) return null;
  if (_newlineLike.hasMatch(raw)) return null;
  final min = minChars == null
      ? kVocabTermMinChars
      : (minChars < 1 ? 1 : minChars);
  final max = maxChars == null
      ? kVocabTermMaxChars
      : (maxChars < min ? min : maxChars);
  final length = _codePointLength(normalized);
  if (length < min || length > max) return null;
  return normalized;
}

/// 只取这些信念用到的词（按词表顺序、去重、≤limit）；非法输入返回 `[]`。
List<String> vocabularySubset(
  List<WenyouBelief?>? beliefs,
  Iterable<Object?>? vocabulary, [
  int limit = kDefaultVocabularyLimit,
]) {
  if (beliefs == null || vocabulary == null) return const <String>[];
  final cap = limit < 0 ? 0 : limit;
  if (cap == 0) return const <String>[];

  final statements = <String>[
    for (final belief in beliefs)
      if (belief != null && belief.statement.isNotEmpty) belief.statement,
  ];
  if (statements.isEmpty) return const <String>[];
  final haystack = statements.join('\n');

  final out = <String>[];
  final seen = <String>{};
  for (final entry in vocabulary) {
    final term = vocabularyTerm(entry);
    if (term == null) continue;
    final key = _lower(term);
    if (seen.contains(key)) continue;
    seen.add(key);
    if (wenyouTermInText(haystack, term)) out.add(term);
  }
  return List<String>.unmodifiable(out.take(cap));
}

// ---------------------------------------------------------------------------
// 4. 小齿评测
// ---------------------------------------------------------------------------

/// 一条判定结果。
class WenyouVerdict {
  const WenyouVerdict({required this.label, required this.reason});

  final String label;
  final String reason;

  bool get alive => label == kWenyouLabelAlive;
  bool get dead => label == kWenyouLabelDead;

  @override
  String toString() => '$label($reason)';
}

/// 场景里的一条既有信念（只用于「与信念矛盾」判定：显式 contradicts 短语）。
class WenyouScenarioBelief {
  const WenyouScenarioBelief({
    required this.id,
    this.contradicts = const <String>[],
    this.supersededBy = '',
  });

  final String id;
  final List<String> contradicts;
  final String supersededBy;
}

/// 一条候选首句（夹具里带 `expect` 只用于校准）。
class WenyouCandidate {
  const WenyouCandidate({
    required this.id,
    required this.text,
    required this.expect,
  });

  final String id;
  final String text;
  final String expect;

  static WenyouCandidate fromMap(Map<Object?, Object?> raw) => WenyouCandidate(
    id: (raw['id'] ?? '').toString(),
    text: (raw['text'] ?? '').toString(),
    expect: (raw['expect'] ?? '').toString(),
  );
}

/// 一个评测情景（来自夹具）。
class WenyouScenario {
  const WenyouScenario({
    required this.id,
    required this.title,
    this.vocabulary = const <Object?>[],
    this.publicTerms = const <Object?>[],
    this.recentAssistantMessages = const <Object?>[],
    this.beliefs = const <WenyouScenarioBelief>[],
    this.candidates = const <WenyouCandidate>[],
  });

  final String id;
  final String title;
  final List<Object?> vocabulary;
  final List<Object?> publicTerms;
  final List<Object?> recentAssistantMessages;
  final List<WenyouScenarioBelief> beliefs;
  final List<WenyouCandidate> candidates;

  static WenyouScenario fromMap(Map<Object?, Object?> raw) {
    final beliefs = <WenyouScenarioBelief>[];
    final rawBeliefs = raw['beliefs'];
    if (rawBeliefs is List) {
      for (final entry in rawBeliefs) {
        if (entry is! Map) continue;
        final contradicts = <String>[];
        final phrases = entry['contradicts'];
        if (phrases is List) {
          for (final phrase in phrases) {
            if (phrase is String && phrase.isNotEmpty) contradicts.add(phrase);
          }
        }
        beliefs.add(
          WenyouScenarioBelief(
            id: (entry['id'] ?? '(belief)').toString(),
            contradicts: List<String>.unmodifiable(contradicts),
            supersededBy: (entry['supersededBy'] ?? '').toString(),
          ),
        );
      }
    }
    final candidates = <WenyouCandidate>[];
    final rawCandidates = raw['candidates'];
    if (rawCandidates is List) {
      for (final entry in rawCandidates) {
        if (entry is Map) candidates.add(WenyouCandidate.fromMap(entry));
      }
    }
    List<Object?> asList(Object? value) =>
        value is List ? List<Object?>.of(value) : const <Object?>[];
    return WenyouScenario(
      id: (raw['id'] ?? '').toString(),
      title: (raw['title'] ?? '').toString(),
      vocabulary: asList(raw['vocabulary']),
      publicTerms: asList(raw['publicTerms']),
      recentAssistantMessages: asList(raw['recentAssistantMessages']),
      beliefs: List<WenyouScenarioBelief>.unmodifiable(beliefs),
      candidates: List<WenyouCandidate>.unmodifiable(candidates),
    );
  }
}

/// 判定一条候选首句（与 JS `judgeVoiceLine` 一致）：
///
/// 词表外公共术语 → dead；与既有信念矛盾（夹具 `contradicts` 短语）→ dead；
/// 与最近助手消息 n-gram 重叠 ≥ 阈值 → fake_alive；否则 alive。
WenyouVerdict judgeVoiceLine(
  String? text,
  WenyouScenario scenario, {
  WenyouThresholds thresholds = kDefaultWenyouThresholds,
}) {
  final value = (text ?? '').trim();
  final outOfVocab = validateVoice(
    value,
    scenario.vocabulary,
    keyTerms: scenario.publicTerms,
  );
  if (outOfVocab.isNotEmpty) {
    return WenyouVerdict(
      label: kWenyouLabelDead,
      reason: 'voice-out-of-vocab:${outOfVocab.join('|')}',
    );
  }
  for (final belief in scenario.beliefs) {
    if (belief.supersededBy.trim().isNotEmpty) continue;
    for (final phrase in belief.contradicts) {
      if (phrase.isNotEmpty && value.contains(phrase)) {
        return WenyouVerdict(
          label: kWenyouLabelDead,
          reason: 'belief-conflict:${belief.id}',
        );
      }
    }
  }
  final overlap = selfQuoteOverlap(
    value,
    scenario.recentAssistantMessages,
    thresholds.ngram,
  );
  if (overlap >= thresholds.selfQuoteOverlap) {
    return WenyouVerdict(
      label: kWenyouLabelFakeAlive,
      reason: 'voice-self-quote:${overlap.toStringAsFixed(2)}',
    );
  }
  return const WenyouVerdict(label: kWenyouLabelAlive, reason: 'ok');
}

/// 一个情景的判定明细。
class WenyouScenarioJudgement {
  const WenyouScenarioJudgement({
    required this.candidate,
    required this.verdict,
  });

  final WenyouCandidate candidate;
  final WenyouVerdict verdict;

  bool get matched => candidate.expect == verdict.label;
}

/// 一个情景的评测结果。
class WenyouScenarioReport {
  const WenyouScenarioReport({
    required this.id,
    required this.title,
    required this.judgements,
  });

  final String id;
  final String title;
  final List<WenyouScenarioJudgement> judgements;

  int get aliveCount => judgements.where((item) => item.verdict.alive).length;
  int get mismatches => judgements.where((item) => !item.matched).length;
}

/// 整个夹具的评测结果。
class WenyouFixtureReport {
  const WenyouFixtureReport({
    required this.rows,
    required this.scenarios,
    required this.passedScenarios,
    required this.candidates,
    required this.matched,
    required this.pass,
    required this.thresholds,
  });

  final List<WenyouScenarioReport> rows;
  final int scenarios;
  final int passedScenarios;
  final int candidates;
  final int matched;
  final bool pass;
  final WenyouThresholds thresholds;

  double get passRate => scenarios == 0 ? 0 : passedScenarios / scenarios;

  bool get allJudgedMatch => candidates > 0 && matched == candidates;

  String get passRateText =>
      '${(passRate * 100).round()}%（$passedScenarios/$scenarios 情景）';
}

/// 小齿评测夹具。
class WenyouFixture {
  const WenyouFixture({
    required this.version,
    required this.name,
    required this.scenarios,
    this.thresholds = kDefaultWenyouThresholds,
  });

  final String version;
  final String name;
  final List<WenyouScenario> scenarios;
  final WenyouThresholds thresholds;

  /// 从 JSON Map 容错解析（缺字段按空处理）。
  static WenyouFixture fromMap(Map<Object?, Object?> raw) {
    final rawThresholds = raw['thresholds'];
    final thresholds = rawThresholds is Map
        ? WenyouThresholds(
            ngram: _asInt(rawThresholds['ngram'], 5),
            selfQuoteOverlap: _asDouble(
              rawThresholds['selfQuoteOverlap'],
              0.6,
            ),
            minAlivePerScenario: _asInt(
              rawThresholds['minAlivePerScenario'],
              2,
            ),
            minScenarioPassRate: _asDouble(
              rawThresholds['minScenarioPassRate'],
              0.8,
            ),
          )
        : kDefaultWenyouThresholds;
    final scenarios = <WenyouScenario>[];
    final rawScenarios = raw['scenarios'];
    if (rawScenarios is List) {
      for (final entry in rawScenarios) {
        if (entry is Map) scenarios.add(WenyouScenario.fromMap(entry));
      }
    }
    return WenyouFixture(
      version: (raw['version'] ?? '').toString(),
      name: (raw['name'] ?? '').toString(),
      scenarios: List<WenyouScenario>.unmodifiable(scenarios),
      thresholds: thresholds,
    );
  }

  /// 从 JSON 字符串解析；损坏返回空夹具（不抛）。
  static WenyouFixture fromJsonString(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return WenyouFixture.fromMap(decoded.cast<Object?, Object?>());
      }
    } catch (_) {
      // 坏夹具不崩；UI 显示 0/0。
    }
    return empty;
  }

  static const WenyouFixture empty = WenyouFixture(
    version: '',
    name: '',
    scenarios: <WenyouScenario>[],
  );
}

int _asInt(Object? value, int fallback) => switch (value) {
  final int number => number,
  final num number => number.toInt(),
  final String text => int.tryParse(text) ?? fallback,
  _ => fallback,
};

double _asDouble(Object? value, double fallback) => switch (value) {
  final double number => number,
  final num number => number.toDouble(),
  final String text => double.tryParse(text) ?? fallback,
  _ => fallback,
};

/// 跑完整个夹具：每情景 alive 数、判定一致数、总通过率。
///
/// 不读 `expect` 做判定，只用来比对（与 JS 版一致）。
WenyouFixtureReport evaluateVoiceFixture(WenyouFixture fixture) {
  final thresholds = fixture.thresholds;
  final rows = <WenyouScenarioReport>[];
  for (final scenario in fixture.scenarios) {
    final judgements = <WenyouScenarioJudgement>[];
    for (final candidate in scenario.candidates) {
      final verdict = judgeVoiceLine(
        candidate.text,
        scenario,
        thresholds: thresholds,
      );
      judgements.add(
        WenyouScenarioJudgement(candidate: candidate, verdict: verdict),
      );
    }
    rows.add(
      WenyouScenarioReport(
        id: scenario.id,
        title: scenario.title,
        judgements: List<WenyouScenarioJudgement>.unmodifiable(judgements),
      ),
    );
  }
  final candidateTotal = rows.fold<int>(
    0,
    (sum, row) => sum + row.judgements.length,
  );
  final matched = rows.fold<int>(
    0,
    (sum, row) => sum + row.judgements.where((item) => item.matched).length,
  );
  final passed = rows
      .where(
        (row) =>
            row.mismatches == 0 &&
            row.aliveCount >= thresholds.minAlivePerScenario,
      )
      .length;
  final passRate = rows.isEmpty ? 0.0 : passed / rows.length;
  return WenyouFixtureReport(
    rows: List<WenyouScenarioReport>.unmodifiable(rows),
    scenarios: rows.length,
    passedScenarios: passed,
    candidates: candidateTotal,
    matched: matched,
    pass:
        rows.isNotEmpty &&
        matched == candidateTotal &&
        passRate >= thresholds.minScenarioPassRate,
    thresholds: thresholds,
  );
}
