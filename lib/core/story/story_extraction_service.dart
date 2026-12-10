/// Keepsake（留声）— 文游插件：抽取服务（节流 + 落库 + 事件）。
///
/// 两种节流策略（`Settings.storyExtractPolicy`）：
/// - [StoryExtractPolicy.fixed]：每 N 轮固定抽一次（旧行为，保留兼容）；
/// - [StoryExtractPolicy.adaptive]：按「自上次抽取以来的新增信息量」触发
///   （见 `story_extract_trigger.dart`），带最小间隔、最长兜底、待批准积压上限。
library;

import 'story_extract_trigger.dart';
import 'story_extractor.dart';
import 'story_store.dart';

/// 默认每 N 轮叙事落库后跑一次抽取（0 = 关闭；由 Settings.storyExtractEveryNRounds 覆盖）。
const int kStoryExtractEveryNRounds = 5;

/// 每次抽取最多进待批准列表的候选数（防上下文炸弹）。
const int kStoryExtractPendingLimit = 30;

/// 一次「抽取 → 进待批准列表」的结果（失败不抛，只带 error）。
class StoryExtractionOutcome {
  const StoryExtractionOutcome({
    this.attempted = false,
    this.added = 0,
    this.rejected = 0,
    this.error,
    this.turnCount = 0,
    this.policy = StoryExtractPolicy.fixed,
    this.skippedReason,
    this.score,
    this.materialTurns = 0,
  });

  final bool attempted;
  final int added;
  final int rejected;
  final String? error;
  final int turnCount;
  final StoryExtractPolicy policy;

  /// 自适应策略下「没抽」的稳定短串（`low-novelty` / `too-soon` / …）；
  /// 固定策略或真的抽了时为 null。
  final String? skippedReason;

  /// 自适应策略下本轮的触发分（0..1，用于调阈值）。
  final double? score;

  /// 送进模型的材料包含几轮（固定策略 = 1）。
  final int materialTurns;

  bool get ok => error == null;

  @override
  String toString() =>
      'StoryExtractionOutcome(attempted: $attempted, added: $added, '
      'rejected: $rejected, error: $error, turnCount: $turnCount, '
      'policy: ${policy.wireName}, skipped: $skippedReason, score: $score, '
      'turns: $materialTurns)';
}

/// 叙事态每轮落库后调用：按策略决定是否抽一次，把候选放进待批准列表。
///
/// 契约：
/// - 插件关 / 非叙事 / 存储关：直接返回，**零读取零写入**；
/// - 固定策略：未到节流点不调 `extract`（不花模型调用）；
/// - 自适应策略：`pendingCount` 到上限、间隔太短、分数不够都不调；
///   触发时把「自上次抽取以来的几轮」合并成材料（最多 3 轮 / 4000 字）；
/// - `extract` 抛错/超时：**失败静默**（只记 `story-extraction-failed` 事件，
///   不进聊天 UI）；
/// - 候选一律 pending：未批准前不参与注入（批准走 [StoryStore.approvePending]）。
Future<StoryExtractionOutcome> maybeExtractStoryVoice({
  required StoryStore store,
  required String sessionId,
  required String storyId,
  required String assistantText,
  required String castName,
  int everyNRounds = kStoryExtractEveryNRounds,
  StoryExtractPolicy policy = StoryExtractPolicy.fixed,
  StoryExtractTriggerConfig trigger = const StoryExtractTriggerConfig(),
  List<String> turnsSinceLastExtraction = const <String>[],
  List<String> recentAssistantTexts = const <String>[],
  List<String> knownTerms = const <String>[],
  List<String> existingBeliefs = const <String>[],
  int pendingCount = 0,
  bool recordSkipped = false,
  required Future<StoryExtraction> Function(String material) extract,
}) async {
  if (!store.enabled) return StoryExtractionOutcome(policy: policy);
  if (everyNRounds <= 0) return StoryExtractionOutcome(policy: policy);
  if (assistantText.trim().isEmpty) {
    return StoryExtractionOutcome(policy: policy);
  }

  final turnCount = await store.narrativeTurnCount(sessionId);

  String material;
  StoryExtractDecision? decision;
  if (policy == StoryExtractPolicy.fixed) {
    if (turnCount == 0 || turnCount % everyNRounds != 0) {
      return StoryExtractionOutcome(turnCount: turnCount, policy: policy);
    }
    material = assistantText;
  } else {
    decision = decideStoryExtraction(
      turns: turnsSinceLastExtraction.isEmpty
          ? <String>[assistantText]
          : turnsSinceLastExtraction,
      knownTerms: knownTerms,
      existingBeliefs: existingBeliefs,
      recentAssistantTexts: recentAssistantTexts,
      pendingCount: pendingCount,
      // 固定轮数 N 在自适应模式下退化成「最长兜底间隔」。
      config: trigger.copyWith(maxGap: everyNRounds),
    );
    if (!decision.extract) {
      if (recordSkipped) {
        await _safeEvent(
          store,
          sessionId,
          'story-extraction-skipped',
          <String, Object?>{
            'storyId': storyId,
            'castName': castName,
            'reason': decision.reason,
            'score': decision.score,
            'novelty': decision.novelty,
            'repetition': decision.repetition,
            'gap': decision.gap,
            'pending': pendingCount,
          },
        );
      }
      return StoryExtractionOutcome(
        turnCount: turnCount,
        policy: policy,
        skippedReason: decision.reason,
        score: decision.score,
        materialTurns: decision.gap,
      );
    }
    material = decision.material;
  }

  StoryExtraction extraction;
  try {
    extraction = await extract(material);
  } catch (error) {
    // 失败静默：只留痕，不影响聊天。
    await _safeEvent(
      store,
      sessionId,
      'story-extraction-failed',
      <String, Object?>{
        'error': '$error',
        'policy': policy.wireName,
        'reason': decision?.reason,
      },
    );
    return StoryExtractionOutcome(
      attempted: true,
      error: '$error',
      turnCount: turnCount,
      policy: policy,
      score: decision?.score,
      materialTurns: decision?.selectedTurns.length ?? 1,
    );
  }

  final candidates = <StoryPendingCandidate>[];
  for (final belief in extraction.beliefs) {
    candidates.add(
      StoryPendingCandidate(
        id: '',
        storyId: storyId,
        characterId: '',
        kind: 'belief',
        topic: belief.topic,
        statement: belief.statement,
        anchor: belief.anchor,
        confidence: belief.confidence,
        createdAt: DateTime.now(),
      ),
    );
  }
  for (final vocabulary in extraction.vocabulary) {
    candidates.add(
      StoryPendingCandidate(
        id: '',
        storyId: storyId,
        characterId: '',
        kind: 'vocabulary',
        term: vocabulary.term,
        definition: vocabulary.definition,
        origin: vocabulary.origin,
        createdAt: DateTime.now(),
      ),
    );
  }

  var added = 0;
  try {
    if (candidates.isNotEmpty) {
      added = await store.addPendingCandidates(
        storyId,
        candidates,
        limit: kStoryExtractPendingLimit,
      );
    }
    await _safeEvent(store, sessionId, 'story-extraction', <String, Object?>{
      'storyId': storyId,
      'castName': castName,
      'added': added,
      'rejected': extraction.rejected.length,
      'error': extraction.error,
      'policy': policy.wireName,
      'reason': decision?.reason,
      'score': decision?.score,
      'turns': decision?.selectedTurns.length ?? 1,
    });
  } catch (error) {
    await _safeEvent(
      store,
      sessionId,
      'story-extraction-failed',
      <String, Object?>{'error': '$error', 'policy': policy.wireName},
    );
    return StoryExtractionOutcome(
      attempted: true,
      error: '$error',
      turnCount: turnCount,
      policy: policy,
      score: decision?.score,
      materialTurns: decision?.selectedTurns.length ?? 1,
    );
  }

  return StoryExtractionOutcome(
    attempted: true,
    added: added,
    rejected: extraction.rejected.length,
    error: extraction.error,
    turnCount: turnCount,
    policy: policy,
    score: decision?.score,
    materialTurns: decision?.selectedTurns.length ?? 1,
  );
}

Future<void> _safeEvent(
  StoryStore store,
  String sessionId,
  String kind,
  Map<String, Object?> payload,
) async {
  try {
    await store.appendEvent(kind: kind, sessionId: sessionId, payload: payload);
  } catch (_) {
    // 连事件都写不进去时保持静默（不阻断聊天）。
  }
}
