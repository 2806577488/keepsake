import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/brain/brain_store.dart';
import 'package:keepsake/core/db/database.dart';
import 'package:keepsake/core/story/story_brain_port.dart';
import 'package:keepsake/core/story/story_narrative.dart';
import 'package:keepsake/core/story/story_session_meta.dart';
import 'package:keepsake/core/story/story_store.dart';
import 'package:keepsake/core/story/story_voice.dart';

/// 文游 v2（叙事态注入 + 只读 brain 记忆）单测。
void main() {
  late Directory tempDir;
  late AppDatabase brainDb;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('story-narrative-test-');
    brainDb = AppDatabase.memory();
  });

  tearDown(() async {
    await brainDb.close();
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  StoryStore makeStore({
    bool enabled = true,
    Future<Directory> Function()? dir,
  }) => StoryStore(
    enabled: enabled,
    directory: dir ?? () async => tempDir,
    clock: () => DateTime.utc(2026, 12, 10, 12),
  );

  File storyFile() => File(
    '${tempDir.path}${Platform.pathSeparator}$kStoryStoreFileName',
  );

  Future<({StoryStore store, StoryDoc story, String castId})> seedStory({
    StoryStore? existing,
  }) async {
    final StoryStore s = existing ?? makeStore();
    final StoryDoc story = (await s.createStory(title: '山坡上的石头'))!;
    const String castId = 'cast-1';
    await s.bindCast(storyId: story.id, characterId: castId, roleName: '小林');
    return (store: s, story: story, castId: castId);
  }

  Future<String> brainFingerprint(String characterId) async {
    final BrainStore brain = BrainStore(brainDb);
    final List<String> parts = <String>[];
    for (final String side in <String>['user', 'self']) {
      for (final fact in await brain.factsOf(side, characterId: characterId)) {
        parts.add('${fact.id}:${fact.text}:${fact.weight}');
      }
    }
    final BrainStats stats = await brain.stats(characterId: characterId);
    parts.add('stats:${stats.userFacts}/${stats.selfFacts}/${stats.episodes}');
    final mood = await brain.mood(characterId);
    parts.add('mood:${mood?.name}:${mood?.valence}');
    final persona = await brain.personaTraits(characterId);
    parts.add('persona:${persona.user}:${persona.self}');
    parts.sort();
    return 'rows=${parts.length};hash=${Object.hashAll(parts)}';
  }

  test('叙事态标记持久化到 story.json 的 sessions 区', () async {
    final seeded = await seedStory();
    final meta = StorySessionMeta(store: seeded.store);
    expect(await meta.isNarrative('sess-a'), false);
    expect(
      await meta.setNarrative(
        'sess-a',
        storyId: seeded.story.id,
        castId: seeded.castId,
        enabled: true,
      ),
      true,
    );
    final StorySessionMark? mark = await meta.markOf('sess-a');
    expect(mark, isNotNull);
    expect(mark!.narrative, true);
    expect(mark.storyId, seeded.story.id);
    expect(mark.castId, seeded.castId);

    final Map<String, Object?> doc =
        (jsonDecode(await storyFile().readAsString()) as Map)
            .cast<String, Object?>();
    final List<Object?> sessions = doc['sessions'] as List<Object?>;
    expect(sessions.length, 1);
    final Map<Object?, Object?> row = sessions.single as Map<Object?, Object?>;
    expect(row['session_id'], 'sess-a');
    expect(row['narrative'], 1);
  });

  test('插件关闭：标记/读取/注入全部零副作用（resolver 都不调用）', () async {
    int resolverCalls = 0;
    final StoryStore off = StoryStore(
      enabled: false,
      directory: () async {
        resolverCalls += 1;
        throw StateError('关闭时不许碰磁盘');
      },
    );
    final meta = StorySessionMeta(store: off);
    expect(await meta.setNarrative('sess-a', enabled: true), false);
    expect(await meta.markOf('sess-a'), isNull);
    expect(await meta.isNarrative('sess-a'), false);
    final StoryNarrativeOffer offer = await buildStoryNarrativeOffer(
      store: off,
      storyEnabled: true,
      sessionId: 'sess-a',
      previousAssistantText: 'x',
      previousUserText: 'y',
    );
    expect(offer.hasInjection, false);
    expect(offer.checks, isEmpty);
    expect(resolverCalls, 0, reason: '插件关 = 一次目录解析都不许有');
  });

  test('插件开关关闭（storyEnabled=false）时同样零注入零读取', () async {
    final seeded = await seedStory();
    final meta = StorySessionMeta(store: seeded.store);
    await meta.setNarrative(
      'sess-a',
      storyId: seeded.story.id,
      castId: seeded.castId,
      enabled: true,
    );
    final CountingPortFactory ports = CountingPortFactory();
    final StoryNarrativeOffer offer = await buildStoryNarrativeOffer(
      store: seeded.store,
      storyEnabled: false,
      sessionId: 'sess-a',
      previousAssistantText: '',
      previousUserText: '',
      portFactory: ports.create,
    );
    expect(offer.hasInjection, false);
    expect(ports.count, 0, reason: '插件关：零 brain 读取');
  });

  test('work 态（未标记叙事）：零注入、零 brain 读取', () async {
    final seeded = await seedStory();
    final CountingPortFactory ports = CountingPortFactory();
    final StoryNarrativeOffer offer = await buildStoryNarrativeOffer(
      store: seeded.store,
      storyEnabled: true,
      sessionId: 'sess-work',
      previousAssistantText: '上一轮回复',
      previousUserText: '用户输入',
      portFactory: ports.create,
    );
    expect(offer.narrative, false);
    expect(offer.hasInjection, false);
    expect(offer.checks, isEmpty);
    expect(ports.count, 0, reason: 'work 态不读 brain');
  });

  test('叙事态开启：注入段含口吻/信念/词汇/感受/只读记忆/四条约束', () async {
    final seeded = await seedStory();
    final StoryStore s = seeded.store;
    final meta = StorySessionMeta(store: s);
    await meta.setNarrative(
      'sess-a',
      storyId: seeded.story.id,
      castId: seeded.castId,
      enabled: true,
    );
    await s.addBelief(
      storyId: seeded.story.id,
      statement: '石头往下滚，是它想回到地面',
      anchor: '山坡上的石头',
      confidence: 0.72,
      topic: '山坡',
    );
    await s.addBelief(
      storyId: seeded.story.id,
      statement: '海往岸上够，是月亮的手在拉它',
      anchor: '月亮',
      confidence: 0.66,
    );
    await s.addBelief(
      storyId: seeded.story.id,
      statement: '不常翻旧信，不等于把它忘了',
      anchor: '抽屉里的旧信',
      confidence: 0.61,
    );
    await s.addBelief(
      storyId: seeded.story.id,
      statement: '第四条信念（应被 top-3 截掉）',
      anchor: '山坡',
      confidence: 0.5,
    );
    await s.addVocabulary(storyId: seeded.story.id, term: '松手的瞬间');
    await s.addVocabulary(
      storyId: seeded.story.id,
      term: '月亮的手',
      origin: 'model_proposed',
      approved: true,
    );
    await s.recordFelt(
      sessionId: 'sess-a',
      turnId: 'turn-1',
      valence: -0.2,
      arousal: 0.4,
      focus: '石头的重量',
    );
    await s.recordFelt(sessionId: 'sess-a', turnId: 'turn-2', focus: '坡下的影子');
    await s.recordFelt(
      sessionId: 'sess-a',
      turnId: 'turn-3',
      focus: '第三条应被 felt 上限截掉',
    );

    final CountingPortFactory ports = CountingPortFactory(
      facts: <StoryFactRef>[
        StoryFactRef(
          factId: 'f1',
          side: 'user',
          text: '用户最近在整理旧信',
          confidence: 0.7,
        ),
      ],
    );
    final StoryNarrativeOffer offer = await buildStoryNarrativeOffer(
      store: s,
      storyEnabled: true,
      sessionId: 'sess-a',
      previousAssistantText: '松手的瞬间，她看见石头往下走。',
      previousUserText: '石头怎么动了？',
      portFactory: ports.create,
    );
    expect(offer.narrative, true);
    expect(offer.hasInjection, true);
    final String text = offer.text;
    expect(text, contains(kStoryNarrativeTitle));
    expect(text, contains('本场演员：小林'));
    expect(text, contains('她以为：石头往下滚'));
    expect(text, isNot(contains('第四条信念')));
    expect(text, contains('她的说法'));
    // 词汇子集：只带当前信念用到的词（'月亮的手' 出现在信念里；'松手的瞬间' 没被用到）。
    expect(text, contains('月亮的手'));
    expect(text, isNot(contains('松手的瞬间')));
    expect(text, contains('此刻感受'));
    // felt 只取当前会话最近 2 条（turn-3 / turn-2），更早的石头的重量不注入。
    expect(text, contains('坡下的影子'));
    expect(text, contains('第三条应被 felt 上限截掉'));
    expect(text, isNot(contains('石头的重量')));
    expect(text, contains(kStoryNarrativeMemoryTitle));
    expect(text, contains('只读记忆'));
    expect(text, contains('不得当作剧情事实编造'));
    for (final String constraint in kStoryNarrativeConstraints) {
      expect(text, contains(constraint));
    }
    expect(offer.factCount, 1);
    expect(ports.count, 1, reason: '叙事态才读 brain');
  });

  test('注入顺序：brain 段在前，文游段追加在后且 brain 原文不改', () async {
    const String brainText = '【工作记忆】旧事实 A\n【关于你】用户喜欢直接';
    const String storyText = '$kStoryNarrativeTitle\n- 她以为：石头想回去';
    final String composed = composeInjectionWithNarrative(brainText, storyText);
    expect(composed, startsWith(brainText));
    expect(composed.indexOf(brainText), lessThan(composed.indexOf(storyText)));
    expect(composed, contains(storyText));
    expect(composeInjectionWithNarrative(brainText, ''), brainText);
    expect(composeInjectionWithNarrative('', storyText), storyText);
  });

  test('只读端口：只读绑定隔离域，且不写 brain（行数/hash 不变）', () async {
    final BrainStore brain = BrainStore(brainDb);
    await brain.upsertFact(
      characterId: 'cast-1',
      side: 'user',
      text: 'C1 的只读记忆',
    );
    await brain.upsertFact(
      characterId: 'cast-2',
      side: 'user',
      text: 'C2 不该被看到',
    );
    final String before = await brainFingerprint('cast-1');

    final seeded = await seedStory();
    final meta = StorySessionMeta(store: seeded.store);
    await meta.setNarrative(
      'sess-a',
      storyId: seeded.story.id,
      castId: seeded.castId,
      enabled: true,
    );
    final BrainStoreStoryPort port = BrainStoreStoryPort(
      store: brain,
      characterId: seeded.castId,
    );
    final StoryNarrativeOffer offer = await buildStoryNarrativeOffer(
      store: seeded.store,
      storyEnabled: true,
      sessionId: 'sess-a',
      previousAssistantText: '',
      previousUserText: '',
      portFactory: (_) => port,
    );
    expect(offer.text, contains('C1 的只读记忆'));
    expect(offer.text, isNot(contains('C2 不该被看到')), reason: '隔离域');
    await recordStoryNarrativeTurn(
      store: seeded.store,
      sessionId: 'sess-a',
      userMessageId: 'u1',
      assistantMessageId: 'a1',
    );
    expect(await brainFingerprint('cast-1'), before, reason: '文游读/写不碰 brain');
  });

  test('在线 4 类检查：全部触发时 4 类事件落 wy_events', () async {
    final List<StoryVoiceCheck> checks = runNarrativeChecks(
      previousReply: '山坡上的石头往下滚。',
      previousUserText: '松手的瞬间，石头晃了一下。',
      previousAssistantReplies: <String>['山坡上的石头往下滚。'],
      beliefs: <WenyouBelief>[
        createBelief(
          characterId: 'cast-1',
          statement: '石头想回到地面',
          anchor: '山坡上的石头',
          confidence: 0.7,
          topic: '山坡',
          id: 'b1',
        )!,
      ],
      vocabulary: <WenyouVocabulary>[
        WenyouVocabulary(
          term: '松手的瞬间',
          approved: true,
          createdAt: DateTime.utc(2026),
        ),
      ],
      objects: const <String>['山坡上的石头'],
    );
    expect(checks.length, 4);
    expect(checks.every((StoryVoiceCheck c) => c.triggered), true);
    expect(
      checks.map((StoryVoiceCheck c) => c.kind).toSet(),
      <String>{
        kStoryCheckOutOfVocab,
        kStoryCheckSelfQuote,
        kStoryCheckBeliefConflict,
        kStoryCheckMetaphor,
      },
    );

    final seeded = await seedStory();
    await recordStoryNarrativeChecks(
      store: seeded.store,
      sessionId: 'sess-a',
      checks: checks,
    );
    final List<StoryEvent> events = await seeded.store.events();
    final Set<String> kinds = events
        .map((StoryEvent event) => event.kind)
        .toSet();
    expect(kinds, containsAll(<String>[
      kStoryCheckOutOfVocab,
      kStoryCheckSelfQuote,
      kStoryCheckBeliefConflict,
      kStoryCheckMetaphor,
    ]));
    expect(events.every((StoryEvent e) => e.sessionId == 'sess-a'), true);
  });

  test('在线检查：干净回复 4 类都不触发', () async {
    final List<StoryVoiceCheck> checks = runNarrativeChecks(
      previousReply: '松手的瞬间到了，她才往下走。',
      previousUserText: '松手的瞬间，石头晃了一下。',
      previousAssistantReplies: <String>['完全不同的旧回复。'],
      beliefs: <WenyouBelief>[
        createBelief(
          characterId: 'cast-1',
          statement: '石头想回到地面',
          anchor: '山坡上的石头',
          confidence: 0.7,
          topic: '山坡',
          id: 'b1',
        )!,
      ],
      vocabulary: <WenyouVocabulary>[
        WenyouVocabulary(
          term: '松手的瞬间',
          approved: true,
          createdAt: DateTime.utc(2026),
        ),
      ],
    );
    expect(checks.length, 4);
    expect(checks.any((StoryVoiceCheck c) => c.triggered), false);
  });

  test('叙事态 turn 事件只写 story.json（work 会话不写）', () async {
    final seeded = await seedStory();
    final meta = StorySessionMeta(store: seeded.store);
    await meta.setNarrative(
      'sess-a',
      storyId: seeded.story.id,
      castId: seeded.castId,
      enabled: true,
    );
    await recordStoryNarrativeTurn(
      store: seeded.store,
      sessionId: 'sess-a',
      userMessageId: 'u1',
      assistantMessageId: 'a1',
    );
    await recordStoryNarrativeTurn(
      store: seeded.store,
      sessionId: 'sess-work',
      userMessageId: 'u2',
      assistantMessageId: 'a2',
    );
    final List<StoryEvent> turns = (await seeded.store.events())
        .where((StoryEvent e) => e.kind == kStoryEventNarrativeTurn)
        .toList();
    expect(turns.length, 1);
    expect(turns.single.sessionId, 'sess-a');
    expect(turns.single.payload['userMessageId'], 'u1');
    expect(turns.single.payload['assistantMessageId'], 'a1');
  });

  test('多会话隔离：A 叙事注入、B work 零注入', () async {
    final seeded = await seedStory();
    final meta = StorySessionMeta(store: seeded.store);
    await meta.setNarrative(
      'sess-a',
      storyId: seeded.story.id,
      castId: seeded.castId,
      enabled: true,
    );
    final CountingPortFactory ports = CountingPortFactory();
    final StoryNarrativeOffer a = await buildStoryNarrativeOffer(
      store: seeded.store,
      storyEnabled: true,
      sessionId: 'sess-a',
      previousAssistantText: '',
      previousUserText: '',
      portFactory: ports.create,
    );
    final StoryNarrativeOffer b = await buildStoryNarrativeOffer(
      store: seeded.store,
      storyEnabled: true,
      sessionId: 'sess-b',
      previousAssistantText: '',
      previousUserText: '',
      portFactory: ports.create,
    );
    expect(a.narrative, true);
    expect(a.hasInjection, true);
    expect(await meta.isNarrative('sess-b'), false);
    expect(b.narrative, false);
    expect(b.hasInjection, false);
    expect(ports.count, 1, reason: '只有 A 读 brain');
  });

  test('退出叙事态（enabled:false）后零注入、零 brain 读取', () async {
    final seeded = await seedStory();
    final meta = StorySessionMeta(store: seeded.store);
    await meta.setNarrative(
      'sess-a',
      storyId: seeded.story.id,
      castId: seeded.castId,
      enabled: true,
    );
    await meta.setNarrative(
      'sess-a',
      storyId: seeded.story.id,
      castId: seeded.castId,
      enabled: false,
    );
    expect(await meta.isNarrative('sess-a'), false);
    final CountingPortFactory ports = CountingPortFactory();
    final StoryNarrativeOffer offer = await buildStoryNarrativeOffer(
      store: seeded.store,
      storyEnabled: true,
      sessionId: 'sess-a',
      previousAssistantText: 'x',
      previousUserText: 'y',
      portFactory: ports.create,
    );
    expect(offer.hasInjection, false);
    expect(ports.count, 0);
  });

  test('store 写入丢掉 sessions 镜像后，叙事态仍自愈（事件为真值）', () async {
    final seeded = await seedStory();
    final meta = StorySessionMeta(store: seeded.store);
    await meta.setNarrative(
      'sess-a',
      storyId: seeded.story.id,
      castId: seeded.castId,
      enabled: true,
    );
    expect((await seeded.store.load()).currentStory, isNotNull);
    await seeded.store.recordFelt(
      sessionId: 'sess-a',
      turnId: 'turn-1',
      focus: '写一次 store，模拟抽取器写入',
    );
    expect(
      (await storyFile().readAsString()).contains('"sessions"'),
      false,
      reason: 'store 写入确实丢了镜像',
    );
    expect(await meta.isNarrative('sess-a'), true);
    expect((await storyFile().readAsString()).contains('"sessions"'), true);
  });

  test('只读记忆条数受限（facts <= N、episodes <= N）', () async {
    final seeded = await seedStory();
    final meta = StorySessionMeta(store: seeded.store);
    await meta.setNarrative(
      'sess-a',
      storyId: seeded.story.id,
      castId: seeded.castId,
      enabled: true,
    );
    final CountingPortFactory ports = CountingPortFactory(
      facts: <StoryFactRef>[
        for (var i = 0; i < 10; i += 1)
          StoryFactRef(
            factId: 'f$i',
            side: 'user',
            text: '事实$i',
            confidence: 0.5,
          ),
      ],
      episodes: <StoryEpisodeRef>[
        for (var i = 0; i < 10; i += 1)
          StoryEpisodeRef(
            episodeId: 'e$i',
            sessionId: 's',
            summary: '情节$i',
            salience: 0.5,
            turnIds: const <String>[],
          ),
      ],
    );
    final StoryNarrativeOffer offer = await buildStoryNarrativeOffer(
      store: seeded.store,
      storyEnabled: true,
      sessionId: 'sess-a',
      previousAssistantText: '',
      previousUserText: '',
      portFactory: ports.create,
    );
    expect(offer.factCount, 4);
    expect(offer.episodeCount, 2);
    expect(offer.text, isNot(contains('事实9')));
    expect(offer.text, isNot(contains('情节9')));
  });

  test('删除文游数据不影响 brain 行数/hash', () async {
    final BrainStore brain = BrainStore(brainDb);
    await brain.upsertFact(characterId: 'cast-1', side: 'user', text: '只读事实');
    final String before = await brainFingerprint('cast-1');

    final seeded = await seedStory();
    final meta = StorySessionMeta(store: seeded.store);
    await meta.setNarrative(
      'sess-a',
      storyId: seeded.story.id,
      castId: seeded.castId,
      enabled: true,
    );
    await seeded.store.addBelief(
      storyId: seeded.story.id,
      statement: '她以为石头想回去',
      anchor: '山坡上的石头',
      confidence: 0.7,
    );
    await buildStoryNarrativeOffer(
      store: seeded.store,
      storyEnabled: true,
      sessionId: 'sess-a',
      previousAssistantText: '',
      previousUserText: '',
      portFactory: (_) => BrainStoreStoryPort(
        store: brain,
        characterId: seeded.castId,
      ),
    );
    expect(await seeded.store.clearStoryData(), true);
    expect(await brainFingerprint('cast-1'), before);
    expect(await meta.isNarrative('sess-a'), false, reason: '清空后叙事态也没了');
  });

  test('渲染段有字符预算：不超过 maxChars 且约束始终在', () async {
    final seeded = await seedStory();
    final meta = StorySessionMeta(store: seeded.store);
    await meta.setNarrative(
      'sess-a',
      storyId: seeded.story.id,
      castId: seeded.castId,
      enabled: true,
    );
    final CountingPortFactory ports = CountingPortFactory(
      facts: <StoryFactRef>[
        for (var i = 0; i < 4; i += 1)
          StoryFactRef(
            factId: 'f$i',
            side: 'user',
            text: '很长的只读事实' * 20,
            confidence: 0.5,
          ),
      ],
    );
    final StoryNarrativeOffer offer = await buildStoryNarrativeOffer(
      store: seeded.store,
      storyEnabled: true,
      sessionId: 'sess-a',
      previousAssistantText: '',
      previousUserText: '',
      portFactory: ports.create,
      maxChars: 320,
    );
    expect(offer.text.length, lessThanOrEqualTo(320));
    expect(offer.text, contains('【约束（违反就算出戏）】'));
    expect(offer.text, contains('不写别人心里怎么想'));
  });
}

/// 假只读端口工厂：记录调用次数，返回给定 facts/episodes。
class CountingPortFactory {
  CountingPortFactory({
    List<StoryFactRef>? facts,
    List<StoryEpisodeRef>? episodes,
  }) : facts = facts ?? const <StoryFactRef>[],
       episodes = episodes ?? const <StoryEpisodeRef>[];

  final List<StoryFactRef> facts;
  final List<StoryEpisodeRef> episodes;
  int count = 0;

  StoryBrainPort create(String castId) {
    count += 1;
    return _FakePort(castId, facts, episodes);
  }
}

class _FakePort implements StoryBrainPort {
  _FakePort(this.characterId, this._facts, this._episodes);

  @override
  final String characterId;
  final List<StoryFactRef> _facts;
  final List<StoryEpisodeRef> _episodes;

  @override
  Future<List<StoryEpisodeRef>> recentEpisodes({int limit = 5}) async =>
      _episodes.take(limit).toList(growable: false);

  @override
  Future<List<StoryFactRef>> facts({int limit = 20}) async =>
      _facts.take(limit).toList(growable: false);

  @override
  Future<double?> moodValence() async => null;

  @override
  Future<Map<String, double>?> personaTraits() async => null;

  @override
  Future<List<StoryTurnRef>> recentTurns({int limit = 5}) async =>
      const <StoryTurnRef>[];
}
