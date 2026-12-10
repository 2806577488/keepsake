import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/story/story_extract_trigger.dart';
import 'package:keepsake/core/story/story_extraction_service.dart';
import 'package:keepsake/core/story/story_extractor.dart';
import 'package:keepsake/core/story/story_store.dart';
import 'package:keepsake/core/story/story_voice.dart';

/// 文游「LLM 抽取 → 待批准列表」服务单测。
///
/// 覆盖：节流（每 N 轮）、关闭零副作用、失败静默、候选只进 pending、
/// 去重、批准/丢弃、持久化、不碰 brain（本文件不建 brain 库）。
void main() {
  late Directory tempDir;
  late StoryStore store;
  late String storyId;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('story-extract-test-');
    store = StoryStore(
      enabled: true,
      directory: () async => tempDir,
      clock: () => DateTime.utc(2026, 12, 10, 12),
    );
    final StoryDoc? story = await store.createStory(title: '符箓宗门');
    storyId = story!.id;
    await store.bindCast(
      storyId: storyId,
      characterId: 'char-moon',
      roleName: '小齿',
    );
  });

  tearDown(() async {
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  Future<void> addNarrativeTurns(String sessionId, int count) async {
    for (var i = 0; i < count; i++) {
      await store.appendEvent(
        kind: 'narrative-turn',
        sessionId: sessionId,
        payload: <String, Object?>{'index': i},
      );
    }
  }

  StoryExtraction sampleExtraction() => const StoryExtraction(
    beliefs: <StoryBeliefCandidate>[
      StoryBeliefCandidate(
        topic: '山坡',
        statement: '石头往下滚，是它想回到地面',
        anchor: '山坡',
        confidence: 0.7,
      ),
    ],
    vocabulary: <StoryVocabularyCandidate>[
      StoryVocabularyCandidate(
        term: '山坡上的石头',
        definition: '会自己找路的圆家伙',
        origin: 'model_proposed',
      ),
    ],
  );

  test('存储关闭：不解析目录、不调模型、不写事件', () async {
    var resolverCalls = 0;
    var extractCalls = 0;
    final StoryStore off = StoryStore(
      enabled: false,
      directory: () async {
        resolverCalls += 1;
        return tempDir;
      },
    );
    final StoryExtractionOutcome outcome = await maybeExtractStoryVoice(
      store: off,
      sessionId: 's1',
      storyId: storyId,
      assistantText: '正文',
      castName: '小齿',
      extract: (String material) async {
        extractCalls += 1;
        return sampleExtraction();
      },
    );
    expect(outcome.attempted, isFalse);
    expect(extractCalls, 0);
    expect(resolverCalls, 0);
  });

  test('每 N 轮 = 0（关闭）：不调模型', () async {
    await addNarrativeTurns('s1', 5);
    var extractCalls = 0;
    final StoryExtractionOutcome outcome = await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: '正文',
      castName: '小齿',
      everyNRounds: 0,
      extract: (String material) async {
        extractCalls += 1;
        return sampleExtraction();
      },
    );
    expect(outcome.attempted, isFalse);
    expect(extractCalls, 0);
    expect(await store.pendingOf(storyId), isEmpty);
  });

  test('没到节流点：不调模型、不写待批准', () async {
    await addNarrativeTurns('s1', 4);
    var extractCalls = 0;
    final StoryExtractionOutcome outcome = await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: '正文',
      castName: '小齿',
      everyNRounds: 5,
      extract: (String material) async {
        extractCalls += 1;
        return sampleExtraction();
      },
    );
    expect(outcome.attempted, isFalse);
    expect(outcome.turnCount, 4);
    expect(extractCalls, 0);
    expect(await store.pendingOf(storyId), isEmpty);
  });

  test('其他会话的轮数不参与节流', () async {
    await addNarrativeTurns('other', 5);
    var extractCalls = 0;
    await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: '正文',
      castName: '小齿',
      everyNRounds: 5,
      extract: (String material) async {
        extractCalls += 1;
        return sampleExtraction();
      },
    );
    expect(extractCalls, 0);
  });

  test('到点：调一次模型，候选进待批准，不直接进正式信念/词表', () async {
    await addNarrativeTurns('s1', 5);
    var extractCalls = 0;
    final StoryExtractionOutcome outcome = await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: '正文',
      castName: '小齿',
      everyNRounds: 5,
      extract: (String material) async {
        extractCalls += 1;
        return sampleExtraction();
      },
    );
    expect(extractCalls, 1);
    expect(outcome.attempted, isTrue);
    expect(outcome.added, 2);
    expect(await store.pendingOf(storyId), hasLength(2));

    final StorySnapshot snapshot = await store.load();
    expect(snapshot.activeBeliefs('char-moon'), isEmpty);
    expect(snapshot.approvedVocabularyOf('char-moon'), isEmpty);
  });

  test('抽取抛错：失败静默（不向上抛），只记 story-extraction-failed', () async {
    await addNarrativeTurns('s1', 5);
    final StoryExtractionOutcome outcome = await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: '正文',
      castName: '小齿',
      everyNRounds: 5,
      extract: (String material) async => throw StateError('network down'),
    );
    expect(outcome.attempted, isTrue);
    expect(outcome.error, contains('network down'));
    expect(await store.pendingOf(storyId), isEmpty);
    final List<StoryEvent> events = await store.events(limit: 10);
    expect(
      events.any((StoryEvent event) => event.kind == 'story-extraction-failed'),
      isTrue,
    );
  });

  test('抽取返回 error（超时/空响应）：落事件、不加候选', () async {
    await addNarrativeTurns('s1', 5);
    final StoryExtractionOutcome outcome = await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: '正文',
      castName: '小齿',
      everyNRounds: 5,
      extract: (String material) async =>
          const StoryExtraction(error: 'timeout'),
    );
    expect(outcome.attempted, isTrue);
    expect(outcome.added, 0);
    expect(await store.pendingOf(storyId), isEmpty);
    final List<StoryEvent> events = await store.events(limit: 10);
    expect(
      events.any((StoryEvent event) => event.kind == 'story-extraction'),
      isTrue,
    );
  });

  test('重复抽取：同内容候选去重，不重复进待批准', () async {
    await addNarrativeTurns('s1', 5);
    for (var round = 0; round < 2; round++) {
      await maybeExtractStoryVoice(
        store: store,
        sessionId: 's1',
        storyId: storyId,
        assistantText: '正文',
        castName: '小齿',
        everyNRounds: 5,
        extract: (String material) async => sampleExtraction(),
      );
      await addNarrativeTurns('s1', 5);
    }
    expect(await store.pendingOf(storyId), hasLength(2));
  });

  test('批准信念候选：转成正式信念、候选删除、参与注入', () async {
    await addNarrativeTurns('s1', 5);
    await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: '正文',
      castName: '小齿',
      everyNRounds: 5,
      extract: (String material) async => sampleExtraction(),
    );
    final List<StoryPendingCandidate> pending = await store.pendingOf(storyId);
    final StoryPendingCandidate belief = pending.firstWhere(
      (StoryPendingCandidate row) => row.isBelief,
    );
    expect(await store.approvePending(belief.id), isTrue);

    final StorySnapshot snapshot = await store.load();
    expect(
      snapshot.activeBeliefs('char-moon').map((WenyouBelief b) => b.statement),
      contains('石头往下滚，是它想回到地面'),
    );
    expect(await store.pendingOf(storyId), hasLength(1));
  });

  test('批准词汇候选：转成已批准词条', () async {
    await addNarrativeTurns('s1', 5);
    await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: '正文',
      castName: '小齿',
      everyNRounds: 5,
      extract: (String material) async => sampleExtraction(),
    );
    final StoryPendingCandidate vocab = (await store.pendingOf(storyId))
        .firstWhere((StoryPendingCandidate row) => !row.isBelief);
    expect(await store.approvePending(vocab.id), isTrue);
    final StorySnapshot snapshot = await store.load();
    expect(
      snapshot
          .approvedVocabularyOf('char-moon')
          .map((WenyouVocabulary entry) => entry.term),
      contains('山坡上的石头'),
    );
  });

  test('丢弃候选：只删候选，不留正式数据', () async {
    await addNarrativeTurns('s1', 5);
    await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: '正文',
      castName: '小齿',
      everyNRounds: 5,
      extract: (String material) async => sampleExtraction(),
    );
    final List<StoryPendingCandidate> pending = await store.pendingOf(storyId);
    expect(await store.rejectPending(pending.first.id), isTrue);
    expect(await store.pendingOf(storyId), hasLength(1));
    final StorySnapshot snapshot = await store.load();
    expect(snapshot.activeBeliefs('char-moon'), isEmpty);
    expect(snapshot.approvedVocabularyOf('char-moon'), isEmpty);
  });

  test('待批准候选持久化：新 store 实例能读回', () async {
    await addNarrativeTurns('s1', 5);
    await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: '正文',
      castName: '小齿',
      everyNRounds: 5,
      extract: (String material) async => sampleExtraction(),
    );
    final StoryStore reopened = StoryStore(
      enabled: true,
      directory: () async => tempDir,
      clock: () => DateTime.utc(2026, 12, 10, 12),
    );
    expect(await reopened.pendingOf(storyId), hasLength(2));
  });

  // ---------------------------------------------------------------------
  // 自适应触发（story_extract_trigger.dart）
  // ---------------------------------------------------------------------

  const String familiar =
      '她把那块石头搬回山坡，说石头想回到地面，石头自己知道路。'
      '她把那块石头搬回山坡，说石头想回到地面，石头自己知道路。'
      '她把那块石头搬回山坡，说石头想回到地面，石头自己知道路。';
  const String novel =
      '她盯着墙上的裂缝，说那是山神留下的指印，指印会自己长成一条河。'
      '河底沉着去年的雪，雪里埋着她没说完的名字，名字一喊就会醒。'
      '她觉得河会记得这些事。';

  test('自适应：间隔不足不抽，recordSkipped 记录原因', () async {
    var calls = 0;
    final StoryExtractionOutcome outcome = await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: novel,
      castName: '小齿',
      everyNRounds: 5,
      policy: StoryExtractPolicy.adaptive,
      turnsSinceLastExtraction: const <String>[novel],
      recordSkipped: true,
      extract: (String material) async {
        calls += 1;
        return sampleExtraction();
      },
    );
    expect(calls, 0);
    expect(outcome.attempted, isFalse);
    expect(outcome.skippedReason, kStoryExtractReasonTooSoon);
    final List<StoryEvent> events = await store.events(limit: 10);
    expect(
      events.any(
        (StoryEvent event) => event.kind == 'story-extraction-skipped',
      ),
      isTrue,
    );
  });

  test('自适应：新信息触发，材料合并自上次抽取以来的轮次', () async {
    String? material;
    final StoryExtractionOutcome outcome = await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: novel,
      castName: '小齿',
      everyNRounds: 5,
      policy: StoryExtractPolicy.adaptive,
      turnsSinceLastExtraction: const <String>[familiar, novel],
      extract: (String value) async {
        material = value;
        return sampleExtraction();
      },
    );
    expect(outcome.attempted, isTrue);
    expect(outcome.policy, StoryExtractPolicy.adaptive);
    expect(outcome.skippedReason, isNull);
    expect(material, isNotNull);
    expect(material, contains('山神'));
    expect(outcome.added, 2);
    expect(outcome.materialTurns, greaterThanOrEqualTo(1));
    expect(await store.pendingOf(storyId), hasLength(2));
  });

  test('自适应：复述自己（低新颖度）不调模型', () async {
    var calls = 0;
    final StoryExtractionOutcome outcome = await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: familiar,
      castName: '小齿',
      everyNRounds: 5,
      policy: StoryExtractPolicy.adaptive,
      turnsSinceLastExtraction: const <String>[familiar, familiar],
      recentAssistantTexts: const <String>[familiar],
      extract: (String material) async {
        calls += 1;
        return sampleExtraction();
      },
    );
    expect(calls, 0);
    expect(outcome.attempted, isFalse);
    expect(outcome.skippedReason, kStoryExtractReasonLowNovelty);
  });

  test('自适应：最长兜底间隔到了就抽（即使分数低）', () async {
    var calls = 0;
    final StoryExtractionOutcome outcome = await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: familiar,
      castName: '小齿',
      everyNRounds: 5,
      policy: StoryExtractPolicy.adaptive,
      turnsSinceLastExtraction: const <String>[
        familiar,
        familiar,
        familiar,
        familiar,
        familiar,
      ],
      recentAssistantTexts: const <String>[familiar],
      extract: (String material) async {
        calls += 1;
        return sampleExtraction();
      },
    );
    expect(calls, 1);
    expect(outcome.attempted, isTrue);
    expect(outcome.added, 2);
  });

  test('自适应：抽完后「自上次抽取以来」清零', () async {
    await addNarrativeTurns('s1', 2);
    await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: novel,
      castName: '小齿',
      everyNRounds: 5,
      policy: StoryExtractPolicy.adaptive,
      turnsSinceLastExtraction: const <String>[familiar, novel],
      extract: (String material) async => sampleExtraction(),
    );
    expect(await store.turnsSinceLastExtraction('s1'), 0);

    await addNarrativeTurns('s1', 3);
    expect(await store.turnsSinceLastExtraction('s1'), 3);
  });

  test('删文游数据后待批准清空（且不影响其它）', () async {
    await addNarrativeTurns('s1', 5);
    await maybeExtractStoryVoice(
      store: store,
      sessionId: 's1',
      storyId: storyId,
      assistantText: '正文',
      castName: '小齿',
      everyNRounds: 5,
      extract: (String material) async => sampleExtraction(),
    );
    await store.clearStoryData();
    expect(await store.pendingOf(storyId), isEmpty);
  });
}
