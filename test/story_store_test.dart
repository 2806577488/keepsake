import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/brain/brain_store.dart';
import 'package:keepsake/core/db/database.dart';
import 'package:keepsake/core/story/story_brain_port.dart';
import 'package:keepsake/core/story/story_store.dart';
import 'package:keepsake/core/story/story_voice.dart';

/// 文游独立存储单测：CRUD / 开关关闭零副作用 / 不碰 brain / 演员卡只读。
void main() {
  late Directory tempDir;
  late AppDatabase brainDb;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('story-store-test-');
    brainDb = AppDatabase.memory();
  });

  tearDown(() async {
    await brainDb.close();
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  DateTime fixedClock() => DateTime.utc(2026, 12, 10, 12);

  StoryStore enabledStore({
    Directory? directory,
    Future<Directory> Function()? resolver,
  }) => StoryStore(
    enabled: true,
    directory: resolver ?? () async => directory ?? tempDir,
    clock: fixedClock,
  );

  Future<bool> storyFileExists() async {
    final File file = File(
      '${tempDir.path}${Platform.pathSeparator}$kStoryStoreFileName',
    );
    return file.exists();
  }

  /// brain 的「行数 + 内容 hash」指纹（用于证明文游删除数据不影响 brain）。
  Future<String> brainFingerprint(String characterId) async {
    final BrainStore store = BrainStore(brainDb);
    final List<String> parts = <String>[];
    for (final String side in <String>['user', 'self']) {
      final facts = await store.factsOf(side, characterId: characterId);
      for (final fact in facts) {
        parts.add(
          'fact:$side:${fact.id}:${fact.text}:${fact.weight}:'
          '${fact.nPlus}:${fact.nMinus}',
        );
      }
    }
    final BrainStats stats = await store.stats(characterId: characterId);
    parts.add(
      'stats:${stats.userFacts}/${stats.selfFacts}/${stats.episodes}/'
      '${stats.moodName}/${stats.consolidatedTurns}',
    );
    final mood = await store.mood(characterId);
    parts.add('mood:${mood?.name}:${mood?.valence}:${mood?.affection}');
    final persona = await store.personaTraits(characterId);
    parts.add('persona:${persona.user}:${persona.self}');
    parts.sort();
    final int hash = Object.hashAll(parts);
    return 'rows=${parts.length};hash=$hash;\n${parts.join('\n')}';
  }

  group('开关关闭：零副作用', () {
    test('不定位目录、不建文件、读写全部 no-op', () async {
      int resolverCalls = 0;
      final StoryStore store = StoryStore(
        enabled: false,
        directory: () async {
          resolverCalls += 1;
          throw StateError('关闭时不允许解析目录');
        },
        clock: fixedClock,
      );

      expect(await store.file(), isNull);
      expect((await store.load()).isEmpty, true);
      expect(await store.createStory(title: '不该创建'), isNull);
      expect(await store.selectStory('any'), false);
      expect(await store.bindCast(storyId: 's', characterId: 'c'), isNull);
      expect(
        await store.addBelief(
          storyId: 's',
          statement: 'x',
          anchor: 'y',
          confidence: 0.5,
        ),
        isNull,
      );
      expect(
        await store.addVocabulary(storyId: 's', term: '月亮的手'),
        isNull,
      );
      expect(
        await store.approveVocabulary(storyId: 's', term: '月亮的手'),
        false,
      );
      expect(
        await store.recordFelt(sessionId: 'sess', turnId: 'turn'),
        isNull,
      );
      await store.appendEvent(kind: 'voice-out-of-vocab');
      expect(await store.events(), isEmpty);
      expect(await store.clearStoryData(), false);
      expect((await store.beliefsOf('c')).length, 0);
      expect((await store.vocabularyOf('c')).length, 0);
      // 关键断言：关闭时连目录解析器都没被调用（更不会建文件）。
      expect(resolverCalls, 0);
    });

    test('关闭时真实目录保持空（重新开启才会懒建文件）', () async {
      final StoryStore store = enabledStore(
        directory: Directory('${tempDir.path}/wenyou'),
      );
      final StoryStore off = StoryStore(
        enabled: false,
        directory: () async => Directory('${tempDir.path}/wenyou'),
        clock: fixedClock,
      );
      await off.load();
      await off.createStory(title: '不应落盘');
      expect(
        Directory('${tempDir.path}/wenyou').existsSync(),
        false,
        reason: '关闭时不建目录',
      );
      expect(
        File(
          '${tempDir.path}${Platform.pathSeparator}wenyou'
          '${Platform.pathSeparator}$kStoryStoreFileName',
        ).existsSync(),
        false,
      );

      // 打开后才会写：证明前面的“零副作用”不是没测到。
      final StoryDoc? story = await store.createStory(title: '第一段故事');
      expect(story, isNotNull);
      expect(
        File(
          '${tempDir.path}${Platform.pathSeparator}wenyou'
          '${Platform.pathSeparator}$kStoryStoreFileName',
        ).existsSync(),
        true,
      );
    });
  });

  group('剧情 CRUD / 演员卡', () {
    test('新建 / 选择 / 改场景 / 删除，且重新打开能读回', () async {
      final StoryStore store = enabledStore();
      expect(await storyFileExists(), false, reason: '懒加载：只读不建文件');

      final StoryDoc? first = await store.createStory(
        title: '山坡上的石头',
        scene: '傍晚，山坡',
      );
      expect(first, isNotNull);
      final StoryDoc? second = await store.createStory(title: '海与月亮');
      expect(second, isNotNull);
      expect(await storyFileExists(), true);

      StorySnapshot snap = await store.load();
      expect(snap.stories.length, 2);
      expect(snap.currentStoryId, first!.id, reason: '默认选中第一部');

      expect(await store.selectStory(second!.id), true);
      snap = await store.load();
      expect(snap.currentStory?.id, second.id);

      final StoryDoc? updated = await store.updateStory(
        id: first.id,
        title: '山坡（改）',
        scene: '清晨，山坡',
      );
      expect(updated?.title, '山坡（改）');
      expect(updated?.scene, '清晨，山坡');

      // 新实例重开：证明真的落盘，不是内存态。
      final StorySnapshot reloaded = await enabledStore().load();
      expect(reloaded.stories.length, 2);
      expect(
        reloaded.story(first.id)?.title,
        '山坡（改）',
      );

      expect(await store.deleteStory(second.id), true);
      expect((await store.load()).stories.length, 1);
      expect((await store.load()).currentStoryId, first.id);
    });

    test('绑定 / 更换 / 解绑演员卡（普通角色卡 = 隔离域）', () async {
      final StoryStore store = enabledStore();
      final StoryDoc story = (await store.createStory(title: '故事'))!;
      expect(await store.bindCast(storyId: 'nope', characterId: 'c1'), isNull);
      expect(await store.bindCast(storyId: story.id, characterId: ' '), isNull);

      final StoryCastBinding? bound = await store.bindCast(
        storyId: story.id,
        characterId: 'c1',
        roleName: '小林',
      );
      expect(bound?.characterId, 'c1');
      StorySnapshot snap = await store.load();
      expect(snap.castOf(story.id)?.roleName, '小林');

      await store.bindCast(storyId: story.id, characterId: 'c2');
      snap = await store.load();
      expect(snap.castOf(story.id)?.characterId, 'c2');
      expect(snap.castBindings.length, 1, reason: '一剧一卡');

      expect(await store.unbindCast(story.id), true);
      snap = await store.load();
      expect(snap.castOf(story.id), isNull);
    });
  });

  group('信念 / 词汇 / 情绪 / 观测', () {
    test('新增信念 → 修正产生 supersededBy 链（旧行不删）', () async {
      final StoryStore store = enabledStore();
      final StoryDoc story = (await store.createStory(title: '故事'))!;
      expect(
        await store.addBelief(
          storyId: story.id,
          statement: '石头想往上走',
          anchor: '山坡',
          confidence: 0.6,
        ),
        isNull,
        reason: '未绑定演员卡 → 拒绝',
      );

      await store.bindCast(storyId: story.id, characterId: 'c1');
      final WenyouBelief? first = await store.addBelief(
        storyId: story.id,
        statement: '石头往下滚，是因为它想去低处',
        anchor: '山坡上的石头',
        confidence: 0.72,
        topic: '山坡',
      );
      expect(first, isNotNull);

      final WenyouBelief? second = await store.reviseBelief(
        oldId: first!.id,
        statement: '石头往下滚，是它想回到地面',
        anchor: '山坡上的石头',
        confidence: 0.8,
        topic: '山坡',
      );
      expect(second, isNotNull);
      expect(second!.id, isNot(first.id));

      final StorySnapshot snap = await store.load();
      final List<WenyouBelief> active = snap.activeBeliefs('c1');
      expect(active.length, 1);
      expect(active.first.id, second.id);
      final List<WenyouBelief> all = snap.allBeliefs('c1');
      expect(all.length, 2);
      expect(all.firstWhere((b) => b.id == first.id).supersededBy, second.id);
      expect(
        beliefChain(all, first.id).map((b) => b.id).toList(),
        <String>[first.id, second.id],
      );
      // 另一张卡看不到 c1 的信念（隔离域）。
      expect(snap.activeBeliefs('c2'), isEmpty);
    });

    test('词汇：新增 / 批准 / 去重 / 非法拒绝 / 按角色隔离', () async {
      final StoryStore store = enabledStore();
      final StoryDoc story = (await store.createStory(title: '故事'))!;
      await store.bindCast(storyId: story.id, characterId: 'c1');

      expect(
        await store.addVocabulary(storyId: story.id, term: '松手的瞬间'),
        isNotNull,
      );
      final WenyouVocabulary? proposed = await store.addVocabulary(
        storyId: story.id,
        term: '月亮的手',
        definition: '远方的牵引',
        origin: 'model_proposed',
        approved: false,
      );
      expect(proposed, isNotNull);
      expect(proposed!.approved, false);

      StorySnapshot snap = await store.load();
      expect(snap.vocabularyOf('c1').length, 2);
      expect(snap.approvedVocabularyOf('c1').length, 1);
      expect(snap.vocabularyOf('c2'), isEmpty);

      expect(
        await store.approveVocabulary(storyId: story.id, term: '月亮的手'),
        true,
      );
      snap = await store.load();
      expect(snap.approvedVocabularyOf('c1').length, 2);

      // 重复词 / 非法词：拒绝且不写。
      expect(
        await store.addVocabulary(storyId: story.id, term: '松手的瞬间'),
        isNull,
      );
      expect(
        await store.addVocabulary(storyId: story.id, term: '一'),
        isNull,
      );
      expect(
        await store.addVocabulary(storyId: story.id, term: '月\n亮'),
        isNull,
      );
      expect((await store.load()).vocabularyOf('c1').length, 2);
    });

    test('物 / felt / 观测事件可写可读（events 倒序 limit）', () async {
      final StoryStore store = enabledStore();
      final StoryDoc story = (await store.createStory(title: '故事'))!;
      await store.bindCast(storyId: story.id, characterId: 'c1');

      expect(
        await store.addObject(
          storyId: story.id,
          name: '山坡',
          description: '有重量、被坡托着的东西',
        ),
        isNotNull,
      );
      expect(
        (await store.load()).objectsOf('c1').single.name,
        '山坡',
      );

      final StoryFelt? felt = await store.recordFelt(
        sessionId: 'sess-1',
        turnId: 'turn-1',
        valence: -0.2,
        arousal: 0.4,
        focus: '石头的重量',
      );
      expect(felt, isNotNull);
      expect((await store.load()).felt.single.focus, '石头的重量');

      await store.appendEvent(
        kind: 'voice-out-of-vocab',
        payload: <String, Object?>{
          'terms': <String>['重力势能'],
        },
      );
      final List<StoryEvent> events = await store.events();
      expect(events.length, 1);
      expect(events.first.kind, 'voice-out-of-vocab');
      expect(events.first.id, 1);
    });
  });

  group('独立存储 / 不碰 brain', () {
    test('删除文游数据不影响 brain 行数与内容 hash', () async {
      final BrainStore brain = BrainStore(brainDb);
      await brain.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '用户喜欢直接',
      );
      await brain.upsertFact(
        characterId: 'c1',
        side: 'self',
        text: '我喜欢先解释再给结论',
      );
      final String before = await brainFingerprint('c1');
      final BrainStats beforeStats = await brain.stats(characterId: 'c1');

      final StoryStore store = enabledStore();
      final StoryDoc story = (await store.createStory(title: '故事'))!;
      await store.bindCast(storyId: story.id, characterId: 'c1');
      await store.addBelief(
        storyId: story.id,
        statement: '石头想回到地面',
        anchor: '山坡',
        confidence: 0.7,
      );
      await store.addVocabulary(storyId: story.id, term: '松手的瞬间');
      expect(await store.clearStoryData(), true);

      final String after = await brainFingerprint('c1');
      final BrainStats afterStats = await brain.stats(characterId: 'c1');
      expect(after, before, reason: '文游任何操作（含删除全部数据）都不许改 brain');
      expect(afterStats.userFacts, beforeStats.userFacts);
      expect(afterStats.selfFacts, beforeStats.selfFacts);
    });

    test('存储文件只含文游 schema，不含 brain 表名', () async {
      final StoryStore store = enabledStore();
      await store.createStory(title: '故事');
      final String raw = await File(
        '${tempDir.path}${Platform.pathSeparator}$kStoryStoreFileName',
      ).readAsString();
      expect(raw, contains('"schema": $kStoryStoreSchemaVersion'));
      expect(raw, contains('"stories"'));
      expect(raw, isNot(contains('memory_facts')));
      expect(raw, isNot(contains('memory_turns')));
      expect(raw, isNot(contains('keepsake.sqlite')));
      expect(raw, isNot(contains('drift')));
    });

    test('演员卡只读：端口只返回绑定角色的事实，且读取不写 brain', () async {
      final BrainStore brain = BrainStore(brainDb);
      await brain.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: 'C1 专属事实',
      );
      await brain.upsertFact(
        characterId: 'c2',
        side: 'user',
        text: 'C2 专属事实',
      );
      final String before = await brainFingerprint('c1');

      final StoryStore store = enabledStore();
      final StoryDoc story = (await store.createStory(title: '故事'))!;
      await store.bindCast(storyId: story.id, characterId: 'c1');

      final StoryBrainPort port = BrainStoreStoryPort(
        store: brain,
        characterId: 'c1',
      );
      final List<StoryFactRef> facts = await port.facts();
      expect(facts, isNotEmpty);
      expect(
        facts.every((StoryFactRef fact) => fact.text.contains('C1')),
        true,
        reason: '端口按 characterId 隔离，不能读 c2',
      );
      expect(await port.recentTurns(), isEmpty);
      expect(await port.moodValence(), isNull, reason: '没有情绪行时降级为 null');
      expect(await port.personaTraits(), isNotNull);
      final List<StoryEpisodeRef> episodes = await port.recentEpisodes();
      expect(episodes, isEmpty);

      // 空角色 id 的端口一律降级为空，不抛错。
      final StoryBrainPort empty = BrainStoreStoryPort(
        store: brain,
        characterId: '  ',
      );
      expect(await empty.facts(), isEmpty);
      expect(await empty.recentTurns(), isEmpty);
      expect(await empty.moodValence(), isNull);
      expect(await empty.personaTraits(), isNull);

      expect(await brainFingerprint('c1'), before, reason: '端口只读');
    });
  });
}
