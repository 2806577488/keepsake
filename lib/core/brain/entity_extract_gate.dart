/// Keepsake（留声）— 实体字段抽取的**自适应门控**（纯函数，零 IO）。
///
/// 实体的「睡眠期结构化巩固」（主诉 / 辨证 / 处方）原来固定每 N 轮调一次模型，
/// 但每轮的新信息量并不一样：复述、确认、寒暄占多数时抽出来是空的。
///
/// 与文游（`story_extract_trigger.dart`）的区别：
/// - 实体更看**用户说了什么**（主诉/剂量/复诊），所以分数以 user 文本新颖度为主
///   （默认 `0.75 * userNovelty + 0.25 * assistantNovelty`）；
/// - 不提前：最短间隔就是 `entityExtractEveryRounds`（旧节奏），
///   最多延迟到 `2N`（[EntityExtractGateConfig.maxGapMultiplier]）兜底；
/// - 不看待批准（实体没有审批队列），但要求 user 文本至少
///   [EntityExtractGateConfig.minUserChars] 字（「好的 / 嗯」这类跳过）。
///
/// 阈值只是起点，应在真实日志上校准。
library;

import '../text/text_novelty.dart';

/// 没抽的原因（稳定短串，便于日志过滤）。
const String kEntityExtractReasonNovelty = 'novelty';
const String kEntityExtractReasonMaxGap = 'max-gap';
const String kEntityExtractReasonLowNovelty = 'low-novelty';
const String kEntityExtractReasonTooSoon = 'too-soon';
const String kEntityExtractReasonTooShort = 'too-short';
const String kEntityExtractReasonDisabled = 'disabled';

/// 实体抽取门控参数。
class EntityExtractGateConfig {
  const EntityExtractGateConfig({
    this.threshold = 0.30,
    this.minUserChars = 8,
    this.userWeight = 0.75,
    this.maxGapMultiplier = 2,
  });

  /// 分数达到该值才抽（0..1）。
  final double threshold;

  /// user 文本最少字数（按码点），太短不抽。
  final int minUserChars;

  /// user 新颖度在综合分里的权重（其余给 assistant）。
  final double userWeight;

  /// 兜底间隔倍数：`maxGap = everyNRounds * maxGapMultiplier`。
  final int maxGapMultiplier;

  /// 给定旧节奏 N，返回最长兜底间隔（N<=0 → 0）。
  int maxGapFor(int everyNRounds) {
    if (everyNRounds <= 0) return 0;
    return everyNRounds * (maxGapMultiplier < 1 ? 1 : maxGapMultiplier);
  }

  EntityExtractGateConfig copyWith({
    double? threshold,
    int? minUserChars,
    double? userWeight,
    int? maxGapMultiplier,
  }) => EntityExtractGateConfig(
    threshold: threshold ?? this.threshold,
    minUserChars: minUserChars ?? this.minUserChars,
    userWeight: userWeight ?? this.userWeight,
    maxGapMultiplier: maxGapMultiplier ?? this.maxGapMultiplier,
  );
}

/// 一次门控判定（只用于决策，不写任何东西）。
class EntityExtractGateDecision {
  const EntityExtractGateDecision({
    required this.extract,
    required this.score,
    required this.userNovelty,
    required this.assistantNovelty,
    required this.gap,
    required this.maxGap,
    required this.reason,
  });

  final bool extract;
  final double score;
  final double userNovelty;
  final double assistantNovelty;

  /// 自上次实体抽取以来的轮数。
  final int gap;

  /// 兜底间隔（`2N`）。
  final int maxGap;

  /// `novelty` / `max-gap` / `low-novelty` / `too-soon` / `too-short` / `disabled`。
  final String reason;

  @override
  String toString() =>
      'EntityExtractGateDecision(extract: $extract, score: $score, '
      'userNovelty: $userNovelty, assistantNovelty: $assistantNovelty, '
      'gap: $gap, maxGap: $maxGap, reason: $reason)';
}

/// 判断这一轮要不要跑实体字段抽取。
///
/// [recentUserTexts] / [recentAssistantTexts] 是**本轮之前**的历史（oldest → newest），
/// 用于算新颖度；[turnsSinceLastExtraction] 是本轮与上次实体抽取之间的轮数。
EntityExtractGateDecision decideEntityExtraction({
  required String userText,
  required String assistantText,
  required List<String> recentUserTexts,
  required List<String> recentAssistantTexts,
  required int turnsSinceLastExtraction,
  required int everyNRounds,
  EntityExtractGateConfig config = const EntityExtractGateConfig(),
}) {
  final gap = turnsSinceLastExtraction < 0 ? 0 : turnsSinceLastExtraction;
  final maxGap = config.maxGapFor(everyNRounds);

  EntityExtractGateDecision no(String reason) => EntityExtractGateDecision(
    extract: false,
    score: 0,
    userNovelty: 0,
    assistantNovelty: 0,
    gap: gap,
    maxGap: maxGap,
    reason: reason,
  );

  if (everyNRounds <= 0) return no(kEntityExtractReasonDisabled);

  final user = userText.trim();
  if (user.runes.length < config.minUserChars) {
    return no(kEntityExtractReasonTooShort);
  }
  if (gap < everyNRounds) return no(kEntityExtractReasonTooSoon);

  final userNovelty = textNovelty(user, recentUserTexts);
  final assistantNovelty = textNovelty(assistantText, recentAssistantTexts);
  final score =
      (config.userWeight * userNovelty) +
      ((1 - config.userWeight) * assistantNovelty);

  EntityExtractGateDecision yes(String reason) => EntityExtractGateDecision(
    extract: true,
    score: score,
    userNovelty: userNovelty,
    assistantNovelty: assistantNovelty,
    gap: gap,
    maxGap: maxGap,
    reason: reason,
  );

  if (gap >= maxGap) return yes(kEntityExtractReasonMaxGap);
  if (score >= config.threshold) return yes(kEntityExtractReasonNovelty);
  return EntityExtractGateDecision(
    extract: false,
    score: score,
    userNovelty: userNovelty,
    assistantNovelty: assistantNovelty,
    gap: gap,
    maxGap: maxGap,
    reason: kEntityExtractReasonLowNovelty,
  );
}
