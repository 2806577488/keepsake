/// Keepsake（留声）— 文游插件：**抽取触发**（自适应新颖度，纯函数，零 IO）。
///
/// 背景：v0.4.57 的抽取按「每 N 轮」固定节流（`Settings.storyExtractEveryNRounds`）。
/// 固定轮数不看内容：高信息密度的一轮可能被跳过，复述自己的几轮却照样调模型。
///
/// 本模块把触发改成确定性的「自上次抽取以来的新增信息量」：
/// - `novelty`：本轮去标点字符 bigram 相对「已批准词表 ∪ 既有信念 ∪ 最近回复 ∪
///   本轮之前的抽取值」的未覆盖率（0..1）；
/// - `repetition`：复用 [selfQuoteOverlap]（与最近回复的 5-gram 最大重叠，0..1）；
/// - `score = 0.7 * novelty + 0.3 * (1 - repetition)`。
///
/// 门槛（都可配）：
/// - `pendingSoftLimit`：待批准已经堆着没人审时不再抽（再抽也是白花钱）；
/// - `minGap`：两次抽取之间至少隔几轮，防止连续触发；
/// - `maxGap`：兜底，最长隔几轮必抽一次（长静场不丢锚点）；
/// - `minChars`：太短的一轮不抽（不足一句，抽不出 anchor/词）；
/// - `threshold`：高于该分数才抽。
///
/// 本文件不 import Flutter / 数据库 / 网络库；阈值只是起点，应在真机日志上校准。
library;

import '../text/text_novelty.dart';
import 'story_voice.dart';

export '../text/text_novelty.dart' show textBigrams, textNovelty;

/// 一次送给模型的材料字数上限（与抽取模块的 4000 字截断保持一致）。
const int kStoryExtractMaxMaterialChars = 4000;

/// 抽取节流策略（持久化在 `Settings.storyExtractPolicy`）。
enum StoryExtractPolicy {
  /// 固定每 N 轮（旧行为，保留兼容）。
  fixed('fixed', '固定轮数'),

  /// 按信息新颖度自适应（推荐）。
  adaptive('adaptive', '自适应（信息新颖度）');

  const StoryExtractPolicy(this.wireName, this.label);

  /// 持久化字符串。
  final String wireName;

  /// UI 标签。
  final String label;

  /// 容错解析：未知值回退 [fallback]（默认自适应）。
  static StoryExtractPolicy parse(
    Object? raw, {
    StoryExtractPolicy fallback = StoryExtractPolicy.adaptive,
  }) {
    if (raw is StoryExtractPolicy) return raw;
    final value = raw?.toString().trim().toLowerCase() ?? '';
    return switch (value) {
      'fixed' || 'n' || 'rounds' || '固定' => StoryExtractPolicy.fixed,
      'adaptive' || 'auto' || '新颖' || '自适应' => StoryExtractPolicy.adaptive,
      _ => fallback,
    };
  }
}

/// 自适应触发的参数（默认值只是起点，按日志校准）。
class StoryExtractTriggerConfig {
  const StoryExtractTriggerConfig({
    this.minGap = 2,
    this.maxGap = 5,
    this.threshold = 0.35,
    this.minChars = 60,
    this.recentWindow = 8,
    this.pendingSoftLimit = 20,
    this.batchMaxTurns = 3,
    this.batchMaxChars = kStoryExtractMaxMaterialChars,
  });

  /// 两次抽取之间至少隔几轮（`>= 1`）。
  final int minGap;

  /// 兜底间隔：隔到这么多轮必抽一次。
  final int maxGap;

  /// 触发阈值（0..1）。
  final double threshold;

  /// 本轮最少字数（按码点），太短不抽。
  final int minChars;

  /// 计算重复度时看最近多少条助手回复。
  final int recentWindow;

  /// 待批准达到该数量时暂停抽取（防止「堆着不批还一直烧模型」）。
  final int pendingSoftLimit;

  /// 一次批量抽取最多合并几轮。
  final int batchMaxTurns;

  /// 批量材料总字数上限（与抽取模块的 4000 字上限一致）。
  final int batchMaxChars;

  StoryExtractTriggerConfig copyWith({
    int? minGap,
    int? maxGap,
    double? threshold,
    int? minChars,
    int? recentWindow,
    int? pendingSoftLimit,
    int? batchMaxTurns,
    int? batchMaxChars,
  }) => StoryExtractTriggerConfig(
    minGap: minGap ?? this.minGap,
    maxGap: maxGap ?? this.maxGap,
    threshold: threshold ?? this.threshold,
    minChars: minChars ?? this.minChars,
    recentWindow: recentWindow ?? this.recentWindow,
    pendingSoftLimit: pendingSoftLimit ?? this.pendingSoftLimit,
    batchMaxTurns: batchMaxTurns ?? this.batchMaxTurns,
    batchMaxChars: batchMaxChars ?? this.batchMaxChars,
  );
}

/// 一次触发判定（供 UI/事件观测；不参与业务写入）。
class StoryExtractDecision {
  const StoryExtractDecision({
    required this.extract,
    required this.score,
    required this.novelty,
    required this.repetition,
    required this.gap,
    required this.reason,
    this.material = '',
    this.selectedTurns = const <String>[],
  });

  /// 是否调模型。
  final bool extract;

  /// 综合分（0..1）。
  final double score;

  /// 本轮 bigram 新颖率（0..1）。
  final double novelty;

  /// 与最近回复的最大 5-gram 重叠（0..1，越高越像复述自己）。
  final double repetition;

  /// 自上次抽取以来的轮数（含本轮）。
  final int gap;

  /// 稳定短串：`max-gap` / `novelty` / `low-novelty` / `too-soon` /
  /// `too-short` / `pending-full` / `no-material`。
  final String reason;

  /// 送给抽取模块的材料（多轮用 `\n\n` 连接）。
  final String material;

  /// 实际选中的轮（按时间顺序）。
  final List<String> selectedTurns;
}

/// 命中但原因固定串（事件里可稳定过滤）。
const String kStoryExtractReasonNovelty = 'novelty';
const String kStoryExtractReasonMaxGap = 'max-gap';
const String kStoryExtractReasonLowNovelty = 'low-novelty';
const String kStoryExtractReasonTooSoon = 'too-soon';
const String kStoryExtractReasonTooShort = 'too-short';
const String kStoryExtractReasonPendingFull = 'pending-full';
const String kStoryExtractReasonNoMaterial = 'no-material';

/// 选材料：从「自上次抽取以来的轮次」里挑最值得抽的若干轮。
///
/// - 每轮按相对「词表 ∪ 信念 ∪ 更早上下文 ∪ 本轮之前的轮次」算新颖度；
/// - 取分数最高的 [StoryExtractTriggerConfig.batchMaxTurns] 轮，
///   总字数不超过 [StoryExtractTriggerConfig.batchMaxChars]；
/// - 保持时间顺序（模型读起来像一段连续对话）；
/// - 一轮都选不上时退回最后一轮（若它本身超长则截到上限）。
StoryExtractDecision chooseStoryExtractionMaterial(
  List<String> turns, {
  List<String> knownTerms = const <String>[],
  List<String> existingBeliefs = const <String>[],
  List<String> earlierContext = const <String>[],
  StoryExtractTriggerConfig config = const StoryExtractTriggerConfig(),
}) {
  final clean = <String>[
    for (final turn in turns)
      if (turn.trim().isNotEmpty) turn.trim(),
  ];
  if (clean.isEmpty) {
    return const StoryExtractDecision(
      extract: false,
      score: 0,
      novelty: 0,
      repetition: 0,
      gap: 0,
      reason: kStoryExtractReasonNoMaterial,
    );
  }

  final clipped = clean.length > config.maxGap
      ? clean.sublist(clean.length - config.maxGap)
      : clean;
  final scored =
      <({int index, double score, double novelty, double repetition})>[];
  for (var index = 0; index < clipped.length; index += 1) {
    final before = <Object?>[
      ...knownTerms,
      ...existingBeliefs,
      ...earlierContext,
      ...clipped.take(index),
    ];
    final novelty = textNovelty(clipped[index], before);
    final repetition = selfQuoteOverlap(clipped[index], <Object?>[
      ...earlierContext,
      ...clipped.take(index),
    ], 5);
    final score = (0.7 * novelty) + (0.3 * (1 - repetition));
    scored.add((
      index: index,
      score: score,
      novelty: novelty,
      repetition: repetition,
    ));
  }
  scored.sort((left, right) => right.score.compareTo(left.score));

  final picked = <int>{};
  var usedChars = 0;
  for (final row in scored) {
    if (picked.length >= config.batchMaxTurns) break;
    final length = clipped[row.index].runes.length;
    if (usedChars + length > config.batchMaxChars && picked.isNotEmpty) {
      continue;
    }
    picked.add(row.index);
    usedChars += length;
  }
  if (picked.isEmpty) picked.add(clipped.length - 1);

  final ordered = picked.toList()..sort();
  final selected = <String>[for (final index in ordered) clipped[index]];
  return StoryExtractDecision(
    extract: true,
    score: scored.first.score,
    novelty: scored.first.novelty,
    repetition: scored.first.repetition,
    gap: clipped.length,
    reason: kStoryExtractReasonNovelty,
    material: _joinMaterial(selected, config.batchMaxChars),
    selectedTurns: List<String>.unmodifiable(selected),
  );
}

/// 触发判定（自适应策略）：只看「要不要抽」，不写任何东西。
///
/// [turns] 是自上次抽取以来已落库的助手回复（oldest → newest，含本轮）；
/// [recentAssistantTexts] 是更早的上下文（只用于重复度与新颖度基线）。
StoryExtractDecision decideStoryExtraction({
  required List<String> turns,
  List<String> knownTerms = const <String>[],
  List<String> existingBeliefs = const <String>[],
  List<String> recentAssistantTexts = const <String>[],
  int pendingCount = 0,
  StoryExtractTriggerConfig config = const StoryExtractTriggerConfig(),
}) {
  final clean = <String>[
    for (final turn in turns)
      if (turn.trim().isNotEmpty) turn.trim(),
  ];
  if (clean.isEmpty) {
    return const StoryExtractDecision(
      extract: false,
      score: 0,
      novelty: 0,
      repetition: 0,
      gap: 0,
      reason: kStoryExtractReasonNoMaterial,
    );
  }

  final latest = clean.last;
  final gap = clean.length;
  final baseline = <Object?>[
    ...knownTerms,
    ...existingBeliefs,
    ...recentAssistantTexts,
    ...clean.take(clean.length - 1),
  ];
  final novelty = textNovelty(latest, baseline);
  final repetition = selfQuoteOverlap(latest, <Object?>[
    ...recentAssistantTexts,
    ...clean.take(clean.length - 1),
  ], 5);
  final score = (0.7 * novelty) + (0.3 * (1 - repetition));

  StoryExtractDecision no(String reason) => StoryExtractDecision(
    extract: false,
    score: score,
    novelty: novelty,
    repetition: repetition,
    gap: gap,
    reason: reason,
  );

  if (pendingCount >= config.pendingSoftLimit) {
    return no(kStoryExtractReasonPendingFull);
  }
  if (gap < config.minGap) {
    return no(kStoryExtractReasonTooSoon);
  }
  if (latest.runes.length < config.minChars) {
    return no(kStoryExtractReasonTooShort);
  }

  final material = chooseStoryExtractionMaterial(
    clean,
    knownTerms: knownTerms,
    existingBeliefs: existingBeliefs,
    earlierContext: recentAssistantTexts,
    config: config,
  );

  if (gap >= config.maxGap) {
    return StoryExtractDecision(
      extract: true,
      score: score,
      novelty: novelty,
      repetition: repetition,
      gap: gap,
      reason: kStoryExtractReasonMaxGap,
      material: material.material,
      selectedTurns: material.selectedTurns,
    );
  }
  if (score >= config.threshold) {
    return StoryExtractDecision(
      extract: true,
      score: score,
      novelty: novelty,
      repetition: repetition,
      gap: gap,
      reason: kStoryExtractReasonNovelty,
      material: material.material,
      selectedTurns: material.selectedTurns,
    );
  }
  return no(kStoryExtractReasonLowNovelty);
}

// ---------------------------------------------------------------------------
// 内部
// ---------------------------------------------------------------------------

String _joinMaterial(List<String> turns, int maxChars) {
  final buffer = <String>[];
  var used = 0;
  for (final turn in turns) {
    final extra = buffer.isEmpty ? 0 : 2; // "\n\n"
    final length = turn.runes.length;
    if (used + extra + length > maxChars) {
      if (buffer.isEmpty) {
        buffer.add(_clipRunes(turn, maxChars));
      }
      break;
    }
    buffer.add(turn);
    used += extra + length;
  }
  return buffer.join('\n\n');
}

String _clipRunes(String text, int maxChars) {
  final runes = text.runes.toList(growable: false);
  if (runes.length <= maxChars) return text;
  if (maxChars <= 1) return String.fromCharCodes(runes.take(maxChars));
  return '${String.fromCharCodes(runes.take(maxChars - 1))}…';
}
