/// Keepsake（留声）— 文游 v2：**叙事态注入**（只读 brain 记忆 + 口吻约束）。
///
/// 边界（见 `docs/story-narrative-2026-12-10.md`）：
/// - 只有 `Settings.storyModeEnabled == true` **且本会话叙事态** 时才产出注入；
/// - 注入段**追加在既有 brain 注入之后**（不覆盖、不改写 brain 段）；
/// - 只通过 `StoryBrainPort` **只读**绑定演员卡（普通角色卡 id = 隔离域）的
///   facts / recent episodes，不写任何 brain 表；
/// - work 态 / 插件关闭：零注入、零 brain 读取（`StoryStore.enabled == false`
///   时连存储都不碰）；
/// - 每轮注入前对「上一轮文游回复」做 4 类**确定性**检查（词表外术语 / 自引重叠 /
///   信念冲突未标注 / 比喻抹平），结果只记文游自己的 `wy_events`，不改正文、不阻断。
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'story_brain_port.dart';
import 'story_session_meta.dart';
import 'story_store.dart';
import 'story_voice.dart';

/// 注入段标题（测试与文档共用）。
const String kStoryNarrativeTitle = '【文游·口吻（叙事态）】';

/// 只读记忆段标题；括号里的限制必须保留（防止模型把记忆当剧情事实编）。
const String kStoryNarrativeMemoryTitle =
    '【只读记忆（来自大脑；仅作连续性参考，不得当作剧情事实编造）】';

/// 口吻约束（四条，逐条对应设计 §5 的软约束）。
const List<String> kStoryNarrativeConstraints = <String>[
  '不写别人心里怎么想：只写她的动作、她的话、她看到/听到的东西。',
  '不自我复述：不复述旧回复原句，也不重复上一轮用过的比喻。',
  '信念只能写「她以为 / 她觉得 / 她相信」；不把她的看法说成事实。',
  '注入的记忆之外一律说不知道；不编造新事实、新对象、新关系。',
];

/// 四类观测的事件 kind（写 `wy_events`，与设计 §5 对齐）。
const String kStoryCheckOutOfVocab = 'voice-out-of-vocab';
const String kStoryCheckSelfQuote = 'voice-self-quote';
const String kStoryCheckBeliefConflict = 'belief-conflict-unaware';
const String kStoryCheckMetaphor = 'episode-metaphor-flattened';

/// 一轮文游 turn 的事件 kind。
const String kStoryEventNarrativeTurn = 'narrative-turn';

/// 注入段的自引重叠阈值（与 `story_voice.dart` 的小齿口径一致）。
const double kStorySelfQuoteThreshold = 0.6;

/// 比喻保留目标（设计 §5-6：≥80%）。
const double kStoryMetaphorPreservedTarget = 0.8;

/// 一条确定性观测（只写事件，不改正文）。
@immutable
class StoryVoiceCheck {
  const StoryVoiceCheck({
    required this.kind,
    required this.triggered,
    this.detail = const <String, Object?>{},
  });

  final String kind;
  final bool triggered;
  final Map<String, Object?> detail;

  Map<String, Object?> toEventPayload() => <String, Object?>{
    'triggered': triggered,
    ...detail,
  };

  @override
  String toString() => 'StoryVoiceCheck($kind, triggered=$triggered)';
}

/// 一次注入的组织结果（纯数据，chat 主链路只负责拼接/记事件）。
@immutable
class StoryNarrativeOffer {
  const StoryNarrativeOffer({
    required this.text,
    required this.narrative,
    this.storyId,
    this.castId,
    this.castLabel = '',
    this.checks = const <StoryVoiceCheck>[],
    this.factCount = 0,
    this.episodeCount = 0,
  });

  static const StoryNarrativeOffer empty = StoryNarrativeOffer(
    text: '',
    narrative: false,
  );

  /// 注入段；空串 = 不注入（work 态 / 未绑定演员卡 / 关闭）。
  final String text;

  /// 本会话是否叙事态（即使 `text` 为空也可能为 true，例如还没绑定演员卡）。
  final bool narrative;
  final String? storyId;
  final String? castId;
  final String castLabel;

  /// 4 类观测（叙事态才非空；chat 主链路把它们写 `wy_events`）。
  final List<StoryVoiceCheck> checks;
  final int factCount;
  final int episodeCount;

  bool get hasInjection => text.trim().isNotEmpty;
}

/// 构造只读 brain 端口的工厂（chat 主链路传 `BrainStoreStoryPort`；测试传假实现）。
typedef StoryPortFactory = StoryBrainPort? Function(String castId);

// ---------------------------------------------------------------------------
// 1. 渲染（纯函数）
// ---------------------------------------------------------------------------

/// 渲染 `【文游·口吻】` 段（纯函数；`maxChars` 内按整行裁剪）。
///
/// 内容顺序：标题/演员 → 她以为（≤3）→ 她的说法（≤8）→ 此刻感受（≤2）→
/// 只读记忆（facts/episodes）→ 四条约束（**永远保留**）。
String renderStoryNarrativeSection({
  required String castLabel,
  List<WenyouBelief> beliefs = const <WenyouBelief>[],
  List<WenyouVocabulary> vocabulary = const <WenyouVocabulary>[],
  List<StoryFelt> felt = const <StoryFelt>[],
  List<StoryFactRef> facts = const <StoryFactRef>[],
  List<StoryEpisodeRef> episodes = const <StoryEpisodeRef>[],
  int maxChars = 900,
  int beliefLimit = 3,
  int vocabularyLimit = 8,
  int feltLimit = 2,
}) {
  final head = <String>[
    kStoryNarrativeTitle,
    '- 本场演员：${castLabel.trim().isEmpty ? '未命名演员' : castLabel.trim()}'
        '（普通角色卡 = 隔离域；以下只是她的看法，不是事实）',
  ];

  final beliefLines = <String>[
    for (final belief in beliefs.take(beliefLimit))
      '- 她以为：${belief.statement}'
          '（确信 ${(belief.confidence * 100).round()}%，锚：${belief.anchor}）',
  ];
  final vocabLines = <String>[
    for (final entry in vocabulary.take(vocabularyLimit)) entry.term,
  ];
  final vocabularyBlock = vocabLines.isEmpty
      ? const <String>[]
      : <String>['- 她的说法（解释只用这些词）：${vocabLines.join(' · ')}'];
  final feltLines = <String>[
    for (final row in felt.take(feltLimit))
      '- 此刻感受（只影响措辞，不写成事实）：'
          '${_feltText(row)}',
  ];
  final memoryLines = <String>[
    if (facts.isNotEmpty || episodes.isNotEmpty) kStoryNarrativeMemoryTitle,
    for (final fact in facts.take(4))
      '- 事实（只读）：${_clip(fact.text, 60)}',
    for (final episode in episodes.take(2))
      '- 回忆（只读）：${_clip(episode.summary, 80)}',
  ];
  final constraintLines = <String>[
    '【约束（违反就算出戏）】',
    for (var i = 0; i < kStoryNarrativeConstraints.length; i += 1)
      '${i + 1}) ${kStoryNarrativeConstraints[i]}',
  ];

  final fixedLength =
      head.join('\n').length + 1 + constraintLines.join('\n').length;
  var budget = math.max(0, maxChars - fixedLength);
  final keptBlocks = <String>[];
  for (final block in <List<String>>[
    beliefLines,
    vocabularyBlock,
    feltLines,
    memoryLines,
  ]) {
    if (block.isEmpty) continue;
    final text = block.join('\n');
    if (text.length <= budget) {
      keptBlocks.add(text);
      budget -= text.length + 1;
      continue;
    }
    // 放不下整块：按整行塞（标题行优先；标题塞不下连块一起丢）。
    final trimmed = <String>[];
    for (final line in block) {
      if (line.length > budget) break;
      trimmed.add(line);
      budget -= line.length + 1;
    }
    if (trimmed.isNotEmpty && trimmed.length < block.length) {
      // 只保留到能放下的整行；避免只留一个孤儿标题。
      if (block == memoryLines && trimmed.length == 1) continue;
      keptBlocks.add(trimmed.join('\n'));
    } else if (trimmed.isNotEmpty) {
      keptBlocks.add(trimmed.join('\n'));
    }
  }

  final lines = <String>[...head, ...keptBlocks, ...constraintLines];
  final text = lines.join('\n');
  if (text.length <= maxChars) return text;
  // 仍超（标题/约束本身就超）：硬截断也保证约束内容语义完整是做不到的，
  // 这里退化为在预算内整行拼——至少不超上限。
  final clipped = <String>[];
  var used = 0;
  for (final line in lines) {
    if (used + line.length + 1 > maxChars) break;
    clipped.add(line);
    used += line.length + 1;
  }
  return clipped.join('\n');
}

/// 把文游段**追加**到 brain 注入之后（brain 原文一字不改）。
String composeInjectionWithNarrative(
  String brainInjection,
  String narrativeSection,
) {
  final brain = brainInjection.trim();
  final story = narrativeSection.trim();
  if (story.isEmpty) return brainInjection;
  if (brain.isEmpty) return story;
  return '$brain\n\n$story';
}

// ---------------------------------------------------------------------------
// 2. 四类在线检查（纯函数）
// ---------------------------------------------------------------------------

/// 对「上一轮文游回复」做 4 类确定性检查。
///
/// 判定口径（与设计 §5 对齐，详见文档）：
///   ① 词表外术语：回复里出现「世界对象 / 信念锚」这类关键术语，但不在已批准词表；
///   ② 自引重叠：与更早的助手回复 n-gram 重叠 ≥ 0.6；
///   ③ 信念冲突未标注：回复提到信念的 anchor/topic，却没有任何「她以为/好像…」标记；
///   ④ 比喻抹平：上一轮用户原文里的私人比喻词，在回复里保留比例 < 0.8。
List<StoryVoiceCheck> runNarrativeChecks({
  required String previousReply,
  required String previousUserText,
  List<Object?> previousAssistantReplies = const <Object?>[],
  List<WenyouBelief> beliefs = const <WenyouBelief>[],
  List<WenyouVocabulary> vocabulary = const <WenyouVocabulary>[],
  List<String> objects = const <String>[],
}) {
  final reply = previousReply.trim();
  final approvedTerms = <String>[
    for (final entry in vocabulary)
      if (entry.approved) entry.term,
  ];
  // ① 词表外术语：keyTerms = 世界里的物 + 信念锚（回复里出现但没进 V 的词）。
  final keyTerms = <String>[
    for (final name in objects)
      if (name.trim().isNotEmpty) name.trim(),
    for (final belief in beliefs)
      if (belief.anchor.trim().isNotEmpty) belief.anchor.trim(),
  ];
  final outOfVocab = reply.isEmpty
      ? const <String>[]
      : validateVoice(reply, approvedTerms, keyTerms: keyTerms);

  // ② 自引重叠：与更早的助手回复比（不跟本轮自己比）。
  final selfQuote = selfQuoteOverlap(
    reply,
    previousAssistantReplies,
    kDefaultSelfQuoteN,
  );

  // ③ 信念冲突未标注：提到 anchor/topic 但没有任何「她以为」类标记。
  var unlabeledBelief = false;
  var unlabeledId = '';
  const hedgeMarkers = <String>[
    '她以为',
    '她觉得',
    '她相信',
    '她记得',
    '好像',
    '大概',
    '也许',
    '似乎',
    '可能',
    '不确定',
  ];
  final hedged = hedgeMarkers.any(reply.contains);
  for (final belief in beliefs) {
    if (belief.isSuperseded) continue;
    final topic = belief.topic.trim();
    final anchor = belief.anchor.trim();
    final mentioned =
        (anchor.isNotEmpty && reply.contains(anchor)) ||
        (topic.isNotEmpty && reply.contains(topic));
    if (mentioned && !hedged) {
      unlabeledBelief = true;
      unlabeledId = belief.id;
      break;
    }
  }

  // ④ 比喻抹平：用户原文里的私人词（已批准 V）在回复里的保留比例。
  final metaphorTokens = <String>[];
  for (final term in approvedTerms) {
    if (wenyouTermInText(previousUserText, term)) metaphorTokens.add(term);
  }
  final metaphorRatio = previousUserText.trim().isEmpty
      ? 1.0
      : metaphorPreserved(previousUserText, reply, metaphorTokens);

  return <StoryVoiceCheck>[
    StoryVoiceCheck(
      kind: kStoryCheckOutOfVocab,
      triggered: outOfVocab.isNotEmpty,
      detail: <String, Object?>{'terms': outOfVocab},
    ),
    StoryVoiceCheck(
      kind: kStoryCheckSelfQuote,
      triggered: selfQuote >= kStorySelfQuoteThreshold,
      detail: <String, Object?>{'overlap': selfQuote},
    ),
    StoryVoiceCheck(
      kind: kStoryCheckBeliefConflict,
      triggered: unlabeledBelief,
      detail: <String, Object?>{'beliefId': unlabeledId},
    ),
    StoryVoiceCheck(
      kind: kStoryCheckMetaphor,
      triggered:
          metaphorTokens.isNotEmpty &&
          metaphorRatio < kStoryMetaphorPreservedTarget,
      detail: <String, Object?>{
        'ratio': metaphorRatio,
        'tokens': metaphorTokens,
      },
    ),
  ];
}

// ---------------------------------------------------------------------------
// 3. 读存储 / 读只读 brain，组织一轮注入
// ---------------------------------------------------------------------------

/// 组织本轮文游注入段（不写任何东西；写事件由 [recordStoryNarrativeChecks] /
/// [recordStoryNarrativeTurn] 显式做，方便测试与"只记事件、不改正文"）。
///
/// - `storyEnabled == false` 或 `store.enabled == false` → `empty`，**不碰磁盘/端口**；
/// - 非叙事态 → `empty`，**不调用 `portFactory`**（零 brain 读取）；
/// - 叙事态 → 读 store（beliefs/vocabulary/felt）+ 端口（facts/episodes）后渲染。
Future<StoryNarrativeOffer> buildStoryNarrativeOffer({
  required StoryStore store,
  required bool storyEnabled,
  required String sessionId,
  required String previousAssistantText,
  required String previousUserText,
  List<Object?> previousAssistantReplies = const <Object?>[],
  StoryPortFactory? portFactory,
  int beliefLimit = 3,
  int vocabularyLimit = 8,
  int feltLimit = 2,
  int memoryFactLimit = 4,
  int memoryEpisodeLimit = 2,
  int maxChars = 900,
}) async {
  if (!storyEnabled || !store.enabled) return StoryNarrativeOffer.empty;
  final id = sessionId.trim();
  if (id.isEmpty) return StoryNarrativeOffer.empty;

  final meta = StorySessionMeta(store: store);
  final mark = await meta.markOf(id);
  if (mark == null || !mark.narrative) return StoryNarrativeOffer.empty;

  final snapshot = await store.load();
  final castId = mark.castId.trim();
  if (castId.isEmpty) {
    return StoryNarrativeOffer(
      text: '',
      narrative: true,
      storyId: mark.storyId,
      castId: '',
      checks: _checksOrEmpty(
        previousAssistantText: previousAssistantText,
        previousUserText: previousUserText,
        previousAssistantReplies: previousAssistantReplies,
        beliefs: const <WenyouBelief>[],
        vocabulary: const <WenyouVocabulary>[],
      ),
    );
  }

  final beliefs = chooseBeliefs(
    snapshot.activeBeliefs(castId),
    query: previousUserText,
    limit: beliefLimit,
  );
  final approved = snapshot.approvedVocabularyOf(castId);
  var vocabularyTerms = vocabularySubset(
    beliefs,
    approved.map((entry) => entry.term).toList(growable: false),
    vocabularyLimit,
  );
  if (vocabularyTerms.isEmpty) {
    vocabularyTerms = approved
        .take(vocabularyLimit)
        .map((entry) => entry.term)
        .toList(growable: false);
  }
  final vocabularyByTerm = <String, WenyouVocabulary>{
    for (final entry in approved) entry.term: entry,
  };
  final vocabulary = <WenyouVocabulary>[
    for (final term in vocabularyTerms)
      if (vocabularyByTerm[term] != null) vocabularyByTerm[term]!,
  ];
  final felt = _feltOf(snapshot, id, feltLimit);

  var facts = const <StoryFactRef>[];
  var episodes = const <StoryEpisodeRef>[];
  final port = portFactory?.call(castId);
  if (port != null) {
    try {
      final allFacts = await port.facts(limit: memoryFactLimit);
      facts = List<StoryFactRef>.unmodifiable(
        allFacts.take(memoryFactLimit),
      );
    } catch (_) {
      facts = const <StoryFactRef>[];
    }
    try {
      final allEpisodes = await port.recentEpisodes(limit: memoryEpisodeLimit);
      episodes = List<StoryEpisodeRef>.unmodifiable(
        allEpisodes.take(memoryEpisodeLimit),
      );
    } catch (_) {
      episodes = const <StoryEpisodeRef>[];
    }
  }

  final castBinding = snapshot.castOf(mark.storyId);
  final castLabel = (castBinding?.roleName.trim().isNotEmpty ?? false)
      ? castBinding!.roleName.trim()
      : castId;
  final text = renderStoryNarrativeSection(
    castLabel: castLabel,
    beliefs: beliefs,
    vocabulary: vocabulary,
    felt: felt,
    facts: facts,
    episodes: episodes,
    maxChars: maxChars,
    beliefLimit: beliefLimit,
    vocabularyLimit: vocabularyLimit,
    feltLimit: feltLimit,
  );
  return StoryNarrativeOffer(
    text: text,
    narrative: true,
    storyId: mark.storyId,
    castId: castId,
    castLabel: castLabel,
    checks: runNarrativeChecks(
      previousReply: previousAssistantText,
      previousUserText: previousUserText,
      previousAssistantReplies: previousAssistantReplies,
      beliefs: beliefs,
      vocabulary: vocabulary,
      objects: <String>[
        for (final object in snapshot.objectsOf(castId)) object.name,
      ],
    ),
    factCount: facts.length,
    episodeCount: episodes.length,
  );
}

// ---------------------------------------------------------------------------
// 4. 事件写入（只写 story.json，不写 brain）
// ---------------------------------------------------------------------------

/// 把 4 类检查结果写 `wy_events`（关闭时零副作用）。
Future<void> recordStoryNarrativeChecks({
  required StoryStore store,
  required String sessionId,
  required List<StoryVoiceCheck> checks,
}) async {
  if (!store.enabled || checks.isEmpty) return;
  for (final check in checks) {
    await store.appendEvent(
      kind: check.kind,
      sessionId: sessionId,
      payload: check.toEventPayload(),
    );
  }
}

/// 一轮文游对话完成后追加 `narrative-turn` 事件（只写文游自己的存储）。
///
/// 非叙事态 / 插件关闭 → no-op（叙事态结束/关闭后恢复原样）。
Future<void> recordStoryNarrativeTurn({
  required StoryStore store,
  required String sessionId,
  required String userMessageId,
  required String assistantMessageId,
  bool hadError = false,
}) async {
  if (!store.enabled) return;
  final meta = StorySessionMeta(store: store);
  if (!await meta.isNarrative(sessionId)) return;
  await store.appendEvent(
    kind: kStoryEventNarrativeTurn,
    sessionId: sessionId,
    payload: <String, Object?>{
      'userMessageId': userMessageId,
      'assistantMessageId': assistantMessageId,
      'hadError': hadError,
      'at': DateTime.now().toIso8601String(),
    },
  );
  // store 写事件会整包重写 story.json（丢未知键），把 sessions 镜像补回来。
  await meta.ensureMirror(sessionId);
}

// ---------------------------------------------------------------------------
// 内部小工具
// ---------------------------------------------------------------------------

List<StoryVoiceCheck> _checksOrEmpty({
  required String previousAssistantText,
  required String previousUserText,
  required List<Object?> previousAssistantReplies,
  required List<WenyouBelief> beliefs,
  required List<WenyouVocabulary> vocabulary,
}) => runNarrativeChecks(
  previousReply: previousAssistantText,
  previousUserText: previousUserText,
  previousAssistantReplies: previousAssistantReplies,
  beliefs: beliefs,
  vocabulary: vocabulary,
);

List<StoryFelt> _feltOf(StorySnapshot snapshot, String sessionId, int limit) {
  final rows = <StoryFelt>[
    for (final row in snapshot.felt)
      if (row.sessionId == sessionId) row,
  ];
  if (rows.isEmpty) return const <StoryFelt>[];
  return List<StoryFelt>.unmodifiable(rows.reversed.take(limit));
}

String _feltText(StoryFelt row) {
  final parts = <String>[
    if (row.focus.trim().isNotEmpty) row.focus.trim(),
    if (row.valence != null) '心情 ${(row.valence! * 100).round()}',
    if (row.arousal != null) '唤醒 ${(row.arousal! * 100).round()}',
  ];
  return parts.isEmpty ? '（未记录）' : parts.join(' · ');
}

String _clip(String text, int maxChars) {
  final flat = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (flat.length <= maxChars) return flat;
  return '${flat.substring(0, maxChars - 1)}…';
}
