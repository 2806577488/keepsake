/// Keepsake（留声）— App 内「自带大脑」的共享类型与纯文本工具。
///
/// 设计原则（与 DSH 插件 `dsh-brain` 的**功能对齐**，不是搬代码）：
/// - **不依赖 DSH、不依赖电脑**：全部是纯 Dart + 本机 drift；
/// - 原文永远以 `messages.content` 为准，本模块只做「整理 / 召回 / 注入」，
///   不截断、不删除任何原文；
/// - 打分只用可解释的**中文 bigram + 关键词 + 时间衰减 + 使用次数**，
///   不引入向量库或新依赖；
/// - 任何一层失败都静默（降级成普通聊天），绝不阻塞主链路。
///
/// 本文件只放常量、数据模型和纯函数，方便单测直接调用（不碰 Flutter 绑定）。
library;

import 'brain_entities.dart' show kCaseSymptomTerms;

// ---------------------------------------------------------------------------
// 默认预算 / 阈值（设置页只暴露三个开关，细项用这里的默认值）
// ---------------------------------------------------------------------------

/// 「工作记忆」单次注入的字符预算（脱敏后约 400–600 汉字）。
const int kDefaultRecallMaxChars = 1200;

/// 每 N 轮做一次后台整理（摘要 episode + 事实合并）。
const int kDefaultConsolidateEveryTurns = 3;

/// system prompt 的总注入预算（默认提示词 + 人格/情绪 + 回忆）。
/// 超出时**优先砍回忆**，其次砍情绪/人格句，绝不改用户的系统提示词。
const int kDefaultSystemInjectMaxChars = 4000;

/// 单条原文召回片段的字符上限。
const int kRecallSnippetMaxChars = 120;

/// 一条 episode 摘要的字符上限（`≤160 字`）。
const int kEpisodeSummaryMaxChars = 160;

/// 一条事实文本的字符上限。
const int kFactTextMaxChars = 60;

/// 每侧事实的条数上限（超出按权重 × 新近度淘汰）。
const int kMaxFactsPerSide = 120;

/// 同一条记忆的注入冷却轮数（3 轮内不重复注入）。
const int kRecallCooldownTurns = 3;

/// 每次召回最多注入几条原文片段。
const int kRecallTurnLimit = 2;

/// 每次召回最多注入几条事实。
const int kRecallFactLimit = 4;

/// 每次召回最多注入几条 episode。
const int kRecallEpisodeLimit = 2;

// ---------------------------------------------------------------------------
// v2.3.2 事实作用域（对齐 dsh-brain）
// ---------------------------------------------------------------------------

/// 作用域种类：`global` / `session` / `entity` / `character`。
const List<String> kFactScopeKinds = <String>[
  'global',
  'session',
  'entity',
  'character',
];

/// **长期画像类**事实（跨会话成立）：这些一律写 `global`。
///
/// 其余类型（`event` / `other`）默认只属于**当场会话**：它们是"这场对话里发生的事"，
/// 没有理由在别的会话里被当成已知前提注入（医疗场景尤其要 fail-closed）。
const List<String> kGlobalFactKinds = <String>[
  'profile',
  'preference',
  'style',
  'promise',
  'project',
  'relation',
  'habit',
  'memory',
];

/// 归一化作用域：非法 kind 一律当 `global`（宁可全局可见，也不静默丢事实）。
({String scopeKind, String scopeId}) normalizeFactScope(
  String? scopeKind, [
  String? scopeId,
]) {
  final kind = (scopeKind ?? '').trim();
  final effective = kind.isEmpty ? 'global' : kind;
  if (effective == 'global') {
    return (scopeKind: 'global', scopeId: '');
  }
  return (scopeKind: effective, scopeId: (scopeId ?? '').trim());
}

// ---------------------------------------------------------------------------
// v2.3.4（心智回路 P0a）：事实来源 + 置信度 + 元认知措辞
// ---------------------------------------------------------------------------

/// 事实的**来源种类**。
///
/// - `user_said`：对话里明确说过的（规则抽取、手工补写）——最可信；
/// - `inferred`：模型低频补充/推断出来的 —— 注入时标「（推测）」；
/// - `tool_result`：工具/检索结果确认（预留，本版不产生）；
/// - `consolidated`：旧数据 / 兜底（迁移前的事实，来源不可考）。
const List<String> kFactSourceKinds = <String>[
  'user_said',
  'inferred',
  'tool_result',
  'consolidated',
];

/// 归一化来源种类：未知值一律当 `consolidated`（来源不可考，不假装可信）。
String normalizeFactSource(String? kind) {
  final value = (kind ?? '').trim();
  return kFactSourceKinds.contains(value) ? value : 'consolidated';
}

/// 置信度低于该值时，注入的事实加「（没把握）」。
const double kLowConfidenceThreshold = 0.4;

/// 低置信/推测事实的元认知短约束（有这类事实真正注入时才追加）。
const String kUncertainFactHint = '（不确定的记忆要明说没把握/是猜的。）';

/// 置信度由**用户确认/否定计数**派生：`conf = (n+1)/(n+m+2)`（初值 0.5，保留 3 位）。
///
/// 注意：`used/ignored`（召回被用上/被忽略）只进召回学习，**不进 conf**。
double factConfidence(int nPlus, int nMinus) {
  final up = nPlus < 0 ? 0 : nPlus;
  final down = nMinus < 0 ? 0 : nMinus;
  return ((up + 1) / (up + down + 2) * 1000).round() / 1000;
}

/// 确认词（句首；后面必须紧跟标点或结束，避免「对不起」这类误伤）。
final RegExp _factConfirmPattern = RegExp(
  r'^(?:对|对的呢|对的|是的|没错|就是这样)(?:[，,。.!！?？~～、\s]|$)',
);

/// 否定/纠正词（句首；否定先判，避免「不对」被当成「对」）。
final RegExp _factDenyPattern = RegExp(
  r'^(?:不对|不是这样|不是|错了|你记错了)(?:[，,。.!！？~～、\s]|$)',
);

/// 从**下一轮**用户文本里识别「对上一轮记忆的确认/否定」（纯函数）。
///
/// 只认句首的短确认/否定语且后面紧跟标点或结束：
/// `对/是的/没错/就是这样/对的/对的呢` → `'confirm'`；
/// `不对/不是/不是这样/错了/你记错了` → `'deny'`；
/// 「对不起，我问别的」「对不对？」等返回 null。
String? detectFactFeedback(String? text) {
  final value = (text ?? '').trim();
  if (value.isEmpty) return null;
  if (_factDenyPattern.hasMatch(value)) return 'deny';
  if (_factConfirmPattern.hasMatch(value)) return 'confirm';
  return null;
}

/// 事实的置信/来源**措辞前缀**（只加前缀，不改行格式与预算）。
///
/// `conf < 0.4` →「（没把握）」；`inferred` →「（推测）」；两者都命中 →「（没把握，推测）」；
/// 高置信的 `user_said` / `consolidated` 不加前缀。
String factWording({double? conf, String? sourceKind}) {
  final value = conf;
  final low = value != null && value.isFinite && value < kLowConfidenceThreshold;
  final inferred = (sourceKind ?? '') == 'inferred';
  if (low && inferred) return '（没把握，推测）';
  if (low) return '（没把握）';
  if (inferred) return '（推测）';
  return '';
}

// ---------------------------------------------------------------------------
// v2.3.5（心智回路 P0.5）：U 层（设备级用户档案）
//
// 注意：**叙事态（narrative/narrativeLevel）不属于 brain**。文游（角色扮演/叙事）是
// App 里的独立可选插件，数据独立存储，不写入大脑记忆表；brain 这里只做 U 层。
// ---------------------------------------------------------------------------

/// U 层白名单字段：**只收身份 + 硬安全**（偏好/习惯/关系属于角色级，不进 U）。
const List<String> kUserProfileFields = <String>[
  'name',
  'language',
  'timezone',
  'allergy',
  'contraindication',
  'medical_warning',
  'emergency_contact',
];

/// 安全字段：强制 `safety=1`、`pinned=1`、`shareable=1`（不提供关闭开关）。
const List<String> kUserProfileSafetyFields = <String>[
  'allergy',
  'contraindication',
  'medical_warning',
  'emergency_contact',
];

/// U 字段中文标签（注入用）。
const Map<String, String> kUserProfileLabels = <String, String>{
  'name': '称呼',
  'language': '语言',
  'timezone': '时区',
  'allergy': '过敏',
  'contraindication': '禁忌',
  'medical_warning': '医疗警告',
  'emergency_contact': '紧急联系人',
};

/// U 层一条字段（设备级用户档案；跨角色共享）。
class UserProfileEntry {
  const UserProfileEntry({
    required this.field,
    required this.value,
    this.shareable = 0,
    this.safety = 0,
    this.pinned = 0,
    this.confirmed = 0,
    this.source = 'user_declared',
    this.updatedAt,
  });

  final String field;
  final String value;
  final int shareable;
  final int safety;
  final int pinned;
  final int confirmed;
  final String source;
  final DateTime? updatedAt;

  /// 是否可以注入给角色：`shareable=1`，或安全/固定注入字段。
  bool get injectable => shareable == 1 || safety == 1 || pinned == 1;

  String get label => kUserProfileLabels[field] ?? field;
}

/// 渲染 U 层注入段（设备级用户档案）。
///
/// 只渲染 `shareable=1` 或 `safety/pinned` 的字段（调用方已传过滤后的列表）。
/// 调用方会把它的长度从总预算里**预留**，所以它不参与配额/冷却、不会被挤掉
/// （过敏/禁忌这类必须 100% 注入）。超长按整行裁（保留标题），不切半句。
String renderUserProfileSection(
  List<UserProfileEntry> rows, {
  int maxChars = 400,
}) {
  if (rows.isEmpty) return '';
  final lines = <String>['【用户档案（设备级）】'];
  for (final row in rows) {
    final flat = row.value.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (row.label.isEmpty || flat.isEmpty) continue;
    final value =
        flat.length <= 60 ? flat : '${flat.substring(0, 59)}…';
    lines.add('- ${row.label}：$value');
  }
  if (lines.length <= 1) return '';
  final text = lines.join('\n');
  if (text.length <= maxChars) return text;
  final kept = List<String>.of(lines);
  while (kept.length > 1 && kept.join('\n').length > maxChars) {
    kept.removeLast();
  }
  return kept.join('\n');
}

/// 当前角色 + 切换角标行（常驻可见；切角色必须显式）。
String renderCharacterLine(String characterId, String characterName) {
  final id = characterId.trim();
  if (id.isEmpty) return '';
  final name = characterName.trim();
  final display = name.isEmpty ? id : name;
  return '当前角色：$display';
}

/// 作用域键：同一侧只有 `scopeKind + scopeId` 相同的事实才参与相似度合并。
String factScopeKey(String scopeKind, String scopeId) =>
    '${scopeKind.isEmpty ? 'global' : scopeKind}|$scopeId';

/// 一条事实在给定上下文里是否可见（读取侧 **fail-closed**）。
///
/// - `global`：任何会话都可见；
/// - `session`：只有 `scope.sessionId` 相同才可见；
/// - `character`：只有 `scope.characterId` 相同才可见（App 多角色）；
/// - `entity`：只有该实体在**本轮焦点**里才可见；
/// - 未知 kind、或缺当前会话/角色/焦点：**不可见**（宁缺毋滥，绝不跨对象硬塞）。
bool factVisibleInScope(
  ({String scopeKind, String scopeId}) fact, {
  String? sessionId,
  String? characterId,
  List<String> entityIds = const <String>[],
}) {
  final kind = fact.scopeKind.isEmpty ? 'global' : fact.scopeKind;
  if (kind == 'global') return true;
  final id = fact.scopeId;
  if (kind == 'session') {
    final current = (sessionId ?? '').trim();
    return current.isNotEmpty && id == current;
  }
  if (kind == 'character') {
    final current = (characterId ?? '').trim();
    return current.isNotEmpty && id == current;
  }
  if (kind == 'entity') {
    return entityIds.contains(id);
  }
  return false;
}


/// 噪声 bigram：只表达「接着聊 / 泛泛而谈」，不足以证明相关。
///
/// 这些二元组在 [bigramsOf] 里直接**过滤掉**（查询侧与文档侧同时过滤），
/// 否则「继续 / 问题 / 时候」这类高频词会把无关旧事捞上来，也会让
/// `bigramRelevance` 虚高。列表只收「单独出现时没有信息量」的词。
const Set<String> kGenericBigrams = <String>{
  '继续',
  '然后',
  '还有',
  '好的',
  '嗯嗯',
  '这个',
  '那个',
  '怎么',
  '什么',
  '可以',
  '现在',
  '开始',
  '一下',
  '我们',
  '你们',
  '一个',
  '就是',
  '不是',
  '上下',
  '下文',
  '上面',
  '下面',
  '我的',
  '你的',
  '不会',
  '一轮',
  '一句',
  '两句',
  '说到',
  '看到',
  '想到',
  '时候',
  '东西',
  '问题',
};

// ---------------------------------------------------------------------------
// 纯文本工具（全模块共用；单测直接断言这些函数）
// ---------------------------------------------------------------------------

/// 0..1 夹取（NaN 用 [fallback]）。
double clamp01(double value, [double fallback = 0.5]) {
  if (value.isNaN) return fallback;
  if (value < 0) return 0;
  if (value > 1) return 1;
  return value;
}

final RegExp _nonWord = RegExp(r'[\s\p{P}\p{S}]', unicode: true);

/// 归一化（只用于相似度 / 召回比较）：小写 + 去掉空白与标点符号。
String normalizeForMatch(String? text) =>
    (text ?? '').toLowerCase().replaceAll(_nonWord, '');

/// 取字符二元组集合（中文短文本的轻量「词袋」）。
///
/// **噪声 bigram（[kGenericBigrams]）在这里统一剔除**：只表达「接着聊」的
/// 二元组没有区分度，留着只会把无关旧事捞上来。文档侧与查询侧口径一致，
/// 所以 `bigramRelevance` / `textSimilarity` 的分母也一起变小、更可信。
Set<String> bigramsOf(String? text) {
  final value = normalizeForMatch(text);
  final grams = <String>{};
  for (var i = 0; i + 1 < value.length; i++) {
    final gram = value.substring(i, i + 2);
    if (kGenericBigrams.contains(gram)) continue;
    grams.add(gram);
  }
  return grams;
}

// ---------------------------------------------------------------------------
// 召回自学习的特征权重（纯常量 + 纯函数；持久化在 recall_learning.dart）
// ---------------------------------------------------------------------------

/// 可学习的五个召回特征（顺序即 JSON 里的键顺序）。
const List<String> kRecallFeatures = <String>[
  'relevance',
  'salience',
  'recency',
  'topic',
  'affection',
];

/// 权重默认值（未学习过的特征）。
const double kRecallWeightDefault = 1.0;

/// 权重的地板 / 天花板：学坏也要留住最基本的判断力。
const double kRecallWeightFloor = 0.5;
const double kRecallWeightCeiling = 1.5;

/// 把权重夹到 `[0.5, 1.5]`（NaN 回落到默认值）。
double clampRecallWeight(double value) {
  if (value.isNaN) return kRecallWeightDefault;
  if (value < kRecallWeightFloor) return kRecallWeightFloor;
  if (value > kRecallWeightCeiling) return kRecallWeightCeiling;
  return value;
}

/// 把「可能缺项 / 可能越界」的外部权重表补全成五个特征的完整表，
/// 缺项用 [kRecallWeightDefault]，越界值夹取。
Map<String, double> resolveRecallFeatureWeights(Map<String, double>? raw) {
  final result = <String, double>{};
  for (final feature in kRecallFeatures) {
    final value = raw?[feature];
    result[feature] = clampRecallWeight(value ?? kRecallWeightDefault);
  }
  return result;
}

/// 两条文本的相似度（Dice 系数，0..1）。`≥ 0.8` 视为同一条事实。
double textSimilarity(String a, String b) {
  final left = normalizeForMatch(a);
  final right = normalizeForMatch(b);
  if (left.isEmpty || right.isEmpty) return 0;
  if (left == right) return 1;
  if (left.length >= 4 &&
      right.length >= 4 &&
      (left.contains(right) || right.contains(left))) {
    return 0.85;
  }
  final leftGrams = bigramsOf(left);
  final rightGrams = bigramsOf(right);
  if (leftGrams.isEmpty || rightGrams.isEmpty) return 0;
  var overlap = 0;
  for (final gram in leftGrams) {
    if (rightGrams.contains(gram)) overlap += 1;
  }
  return 2 * overlap / (leftGrams.length + rightGrams.length);
}

/// 压成一行并限长（超长用 `…` 收尾）。
String oneLine(String text, int maxChars) {
  final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (flat.length <= maxChars) return flat;
  return '${flat.substring(0, maxChars - 1)}…';
}

/// 召回来源的时间标签：`11-21 14:30`（只到分钟，不暴露秒/时区）。
String timeLabel(DateTime at) {
  String two(int value) => value.toString().padLeft(2, '0');
  return '${two(at.month)}-${two(at.day)} ${two(at.hour)}:${two(at.minute)}';
}

/// 召回来源的消息 id 标签：`#a1b2c3d4`。
String messageLabel(String messageId) {
  final id = messageId.trim();
  if (id.isEmpty) return '#???';
  return '#${id.length <= 8 ? id : id.substring(0, 8)}';
}

/// 启动时的默认大脑配置（设置页三个开关会覆盖 enabled 位）。
class BrainConfig {
  const BrainConfig({
    this.memoryEnabled = true,
    this.moodEnabled = true,
    this.personaEnabled = true,
    this.consolidateEveryTurns = kDefaultConsolidateEveryTurns,
    this.recallMaxChars = kDefaultRecallMaxChars,
    this.systemInjectMaxChars = kDefaultSystemInjectMaxChars,
    this.recallSnippetChars = kRecallSnippetMaxChars,
    this.recallTurnLimit = kRecallTurnLimit,
    this.recallFactLimit = kRecallFactLimit,
    this.recallEpisodeLimit = kRecallEpisodeLimit,
    this.caseAnchorEnabled = true,
    this.caseSymptomTerms = kCaseSymptomTerms,
    this.factScopeFilter = true,
  });

  /// 记忆与回忆（关掉后退化成普通聊天，也不做后台整理）。
  final bool memoryEnabled;

  /// 情绪（关掉后不注入心情、也不更新情绪表）。
  final bool moodEnabled;

  /// 人格（关掉后不注入表达倾向、也不收集倾向）。
  final bool personaEnabled;

  /// 每 N 轮整理一次。
  final int consolidateEveryTurns;

  /// 回忆注入预算（字符）。
  final int recallMaxChars;

  /// system prompt 总注入预算（字符）。
  final int systemInjectMaxChars;

  /// 单条原文片段上限（字符）。
  final int recallSnippetChars;

  final int recallTurnLimit;
  final int recallFactLimit;
  final int recallEpisodeLimit;

  /// v2.3.3 匿名病例开关：`false` 时行为与 v2.3.2 完全一致（不建病例、不注入）。
  final bool caseAnchorEnabled;

  /// 病例症状锚词表（默认 [kCaseSymptomTerms]，设置页可改）。
  final List<String> caseSymptomTerms;

  /// v2.3.2 事实作用域过滤开关：默认 `true`（fail-closed）。
  /// `false` = 退回"全池"行为（排障/滚动升级用，不推荐长期关）。
  final bool factScopeFilter;

  bool get anyEnabled => memoryEnabled || moodEnabled || personaEnabled;

  BrainConfig copyWith({
    bool? memoryEnabled,
    bool? moodEnabled,
    bool? personaEnabled,
    int? consolidateEveryTurns,
    int? recallMaxChars,
    int? systemInjectMaxChars,
    int? recallSnippetChars,
    int? recallTurnLimit,
    int? recallFactLimit,
    int? recallEpisodeLimit,
    bool? caseAnchorEnabled,
    List<String>? caseSymptomTerms,
    bool? factScopeFilter,
  }) =>
      BrainConfig(
        memoryEnabled: memoryEnabled ?? this.memoryEnabled,
        moodEnabled: moodEnabled ?? this.moodEnabled,
        personaEnabled: personaEnabled ?? this.personaEnabled,
        consolidateEveryTurns:
            consolidateEveryTurns ?? this.consolidateEveryTurns,
        recallMaxChars: recallMaxChars ?? this.recallMaxChars,
        systemInjectMaxChars: systemInjectMaxChars ?? this.systemInjectMaxChars,
        recallSnippetChars: recallSnippetChars ?? this.recallSnippetChars,
        recallTurnLimit: recallTurnLimit ?? this.recallTurnLimit,
        recallFactLimit: recallFactLimit ?? this.recallFactLimit,
        recallEpisodeLimit: recallEpisodeLimit ?? this.recallEpisodeLimit,
        caseAnchorEnabled: caseAnchorEnabled ?? this.caseAnchorEnabled,
        caseSymptomTerms: caseSymptomTerms ?? this.caseSymptomTerms,
        factScopeFilter: factScopeFilter ?? this.factScopeFilter,
      );

  @override
  String toString() =>
      'BrainConfig(memory=$memoryEnabled, mood=$moodEnabled, '
      'persona=$personaEnabled, every=$consolidateEveryTurns, '
      'recall=$recallMaxChars, case=$caseAnchorEnabled)';
}

// ---------------------------------------------------------------------------
// 数据模型（与 drift 表一一对应；store 层负责搬运）
// ---------------------------------------------------------------------------

/// 一条结构化事实（`memory_facts` 一行）。
class MemoryFact {
  const MemoryFact({
    required this.id,
    required this.side,
    required this.text,
    required this.weight,
    this.createdAt,
    this.updatedAt,
    this.lastUsedAt,
    this.useCount = 0,
    this.scopeKind = 'global',
    this.scopeId = '',
    this.sourceSession,
    this.sourceKind = 'consolidated',
    this.nPlus = 0,
    this.nMinus = 0,
  });

  final String id;

  /// `user`（关于用户）/ `self`（关于助手自己）。
  final String side;

  final String text;

  /// 0..1，越大越可信 / 越重要。
  final double weight;

  final DateTime? createdAt;
  final DateTime? updatedAt;
  final DateTime? lastUsedAt;
  final int useCount;

  /// v2.3.2 事实作用域（`global` / `session` / `entity` / `character`）。
  final String scopeKind;

  /// 作用域 id（会话 id / 实体 id / characterId；`global` 为空串）。
  final String scopeId;

  /// 写入时的来源会话（只做溯源，不参与可见性）。
  final String? sourceSession;

  /// v2.3.4：来源种类（`user_said` / `inferred` / `tool_result` / `consolidated`）。
  final String sourceKind;

  /// v2.3.4：用户确认 / 否定计数。
  final int nPlus;
  final int nMinus;

  /// 派生置信度（不落库）：`(nPlus+1)/(nPlus+nMinus+2)`。
  double get conf => factConfidence(nPlus, nMinus);

  /// 作用域键（合并去重用）。
  String get scopeKey => factScopeKey(scopeKind, scopeId);

  /// 在给定上下文里是否可见（见 [factVisibleInScope]）。
  bool visibleIn({
    String? sessionId,
    String? characterId,
    List<String> entityIds = const <String>[],
  }) =>
      factVisibleInScope(
        (scopeKind: scopeKind, scopeId: scopeId),
        sessionId: sessionId,
        characterId: characterId,
        entityIds: entityIds,
      );

  @override
  String toString() =>
      'MemoryFact($side, $text, w=$weight, scope=$scopeKind:$scopeId)';
}

/// 抽取出来的候选事实（还没落库）。
class FactCandidate {
  const FactCandidate({
    required this.text,
    required this.kind,
    required this.weight,
    this.scopeKind,
    this.scopeId,
    this.sourceSession,
    this.sourceKind,
  });

  final String text;
  final String kind;
  final double weight;

  /// v2.3.2：逐条作用域（LLM 补充事实/手工写入用；不传则按 kind 归因）。
  final String? scopeKind;
  final String? scopeId;
  final String? sourceSession;

  /// v2.3.4：逐条来源种类（不传时按调用方默认，规则抽取 = user_said）。
  final String? sourceKind;
}

/// 一条情节记忆（`memory_episodes` 一行）。
class MemoryEpisode {
  const MemoryEpisode({
    required this.id,
    required this.sessionId,
    required this.summary,
    required this.salience,
    this.turnIds = const <String>[],
    this.valence,
    this.createdAt,
    this.lastUsedAt,
  });

  final String id;
  final String sessionId;

  /// `≤160 字`的中文小摘要。
  final String summary;

  /// 0..1 重要度。
  final double salience;

  /// 涉及的原文消息 id（指针，原文仍在 `messages` 里）。
  final List<String> turnIds;

  /// 当时的用户心情值（`mood_history` 的 valence，可空）。
  final double? valence;

  final DateTime? createdAt;
  final DateTime? lastUsedAt;

  @override
  String toString() => 'MemoryEpisode($id, ${summary.length} chars)';
}

/// 从旧消息里召回到的一条原文片段。
class RecalledTurn {
  const RecalledTurn({
    required this.messageId,
    required this.role,
    required this.snippet,
    required this.createdAt,
    required this.score,
    this.terms = const <String>[],
    this.relevance = 0,
    this.components = const <String, double>{},
  });

  final String messageId;

  /// `user` / `assistant`。
  final String role;

  /// `≤120 字`的原文片段（不是摘要）。
  final String snippet;

  final DateTime createdAt;

  /// 综合分（相关度 + 时间衰减 + 使用次数）。
  final double score;

  /// 命中的 bigram / 关键词（脱敏渲染用）。
  final List<String> terms;

  final double relevance;

  /// 五个特征的归一化值（`relevance/salience/recency/topic/affection`），
  /// 只用于「召回自学习」的归因，不参与渲染。
  final Map<String, double> components;

  @override
  String toString() => 'RecalledTurn($messageId, ${score.toStringAsFixed(2)})';
}

/// 注入到 system prompt 的一条「相关回忆」。
class RecallItem {
  const RecallItem({
    required this.kind,
    required this.id,
    required this.line,
    this.terms = const <String>[],
  });

  /// `turn` / `fact` / `episode`（也是 `memory_recall_stats.kind`）。
  final String kind;

  final String id;

  /// 渲染好的一行（不含 `- ` 前缀）。
  final String line;

  final List<String> terms;

  int get chars => line.length;

  @override
  String toString() => 'RecallItem($kind, $id)';
}

/// 一次「准备注入」的结果。
class BrainInjection {
  const BrainInjection({
    this.text = '',
    this.items = const <RecallItem>[],
    this.moodLine = '',
    this.personaLine = '',
    this.recallChars = 0,
    this.dropped = 0,
    this.injectedFactIds = const <String>[],
    this.explain = const <Map<String, Object?>>[],
    this.competenceExplain,
  });

  /// 要追加到 system prompt 末尾的整段文本（空串表示不注入）。
  final String text;

  /// 回忆条目（用于统计 injected / used）。
  final List<RecallItem> items;

  /// 「当前心情」那一句（关掉情绪层时为空）。
  final String moodLine;

  /// 「表达倾向」那一句（关掉人格层时为空）。
  final String personaLine;

  /// 回忆部分实际占用字符数。
  final int recallChars;

  /// 因预算被砍掉的条目数。
  final int dropped;

  /// v2.3.4（P0a）：本轮**真正注入**的事实 id（供下一轮确认/否定计数）。
  final List<String> injectedFactIds;

  /// v2.3.4：`recall-explain` 明细：每条注入项 `{id, kind, score, components,
  /// conf, sourceKind}`（facts 的 score/components 为 null；召回原文的 conf/sourceKind 为 null）。
  final List<Map<String, Object?>> explain;

  /// v2.3.6（P0.6）：本轮护栏评估摘要（`debug` 时并入 `recall-explain`）。
  final Map<String, Object?>? competenceExplain;

  bool get isEmpty => text.trim().isEmpty;

  @override
  String toString() =>
      'BrainInjection(${items.length} items, $recallChars chars)';
}
