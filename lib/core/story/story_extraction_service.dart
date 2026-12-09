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
  });

  final bool attempted;
  final int added;
  final int rejected;
  final String? error;
  final int turnCount;

  bool get ok => error == null;

  @override
  String toString() =>
      'StoryExtractionOutcome(attempted: $attempted, added: $added, '
      'rejected: $rejected, error: $error, turnCount: $turnCount)';
}

/// 叙事态每轮落库后调用：按「每 N 轮」节流，调一次抽取，把候选放进待批准列表。
///
/// 契约：
/// - 插件关 / 非叙事 / 存储关：直接返回，**零读取零写入**；
/// - 未到节流点：不调 `extract`（不花模型调用）；
/// - `extract` 抛错/超时：**失败静默**（只记 `story-extraction-failed` 事件，不进聊天 UI）；
/// - 候选一律 pending：未批准前不参与注入（批准走 [StoryStore.approvePending]）。
Future<StoryExtractionOutcome> maybeExtractStoryVoice({
  required StoryStore store,
  required String sessionId,
  required String storyId,
  required String assistantText,
  required String castName,
  int everyNRounds = kStoryExtractEveryNRounds,
  required Future<StoryExtraction> Function() extract,
}) async {
  if (!store.enabled) return const StoryExtractionOutcome();
  if (everyNRounds <= 0) return const StoryExtractionOutcome();
  if (assistantText.trim().isEmpty) return const StoryExtractionOutcome();

  final turnCount = await store.narrativeTurnCount(sessionId);
  if (turnCount == 0 || turnCount % everyNRounds != 0) {
    return StoryExtractionOutcome(turnCount: turnCount);
  }

  StoryExtraction extraction;
  try {
    extraction = await extract();
  } catch (error) {
    // 失败静默：只留痕，不影响聊天。
    await _safeEvent(store, sessionId, 'story-extraction-failed', <String, Object?>{
      'error': '$error',
    });
    return StoryExtractionOutcome(
      attempted: true,
      error: '$error',
      turnCount: turnCount,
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
    });
  } catch (error) {
    await _safeEvent(store, sessionId, 'story-extraction-failed', <String, Object?>{
      'error': '$error',
    });
    return StoryExtractionOutcome(
      attempted: true,
      error: '$error',
      turnCount: turnCount,
    );
  }

  return StoryExtractionOutcome(
    attempted: true,
    added: added,
    rejected: extraction.rejected.length,
    error: extraction.error,
    turnCount: turnCount,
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
