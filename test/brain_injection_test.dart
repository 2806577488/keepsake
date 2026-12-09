import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/brain/brain_service.dart';
import 'package:keepsake/core/brain/brain_store.dart';
import 'package:keepsake/core/brain/brain_types.dart';
import 'package:keepsake/core/brain/mood.dart';
import 'package:keepsake/core/brain/persona.dart';
import 'package:keepsake/core/db/database.dart';

/// v0.4.5x 注入修复回归（对齐 dsh-brain v2.3.1 §1/§3/§4）：
/// - clearAll 连实体/槽位/角色定义一起清；
/// - 注入里没有「当前心情」/【情绪】，也没有双标签；
/// - 实体段计入注入预算；
/// - 召回只取 user 原文（assistant 的话不算「你以前说过」）。
void main() {
  group('注入预算（injectionRoom / composeInjection）', () {
    test('injectionRoom = 上限 - system 文本，负数归零', () {
      const config = BrainConfig(systemInjectMaxChars: 1000);
      expect(injectionRoom(config, 200), 800);
      expect(injectionRoom(config, 1000), 0);
      expect(injectionRoom(config, 1200), 0);
    });

    test('实体段优先占预算，易变注入按整行裁到剩余，不切半句', () {
      final entity = <String>[
        '- 【当前对象 · 张三（患者）】',
        '- [主诉] 11-26 咳嗽三天，夜间加重',
        '- [处方] 11-26 止嗽散加减',
      ].join('\n');
      final variable = <String>[
        '- 你以前说过（11-21 14:30）：最近在准备季度报告',
        '- 你以前说过（11-22 09:10）：报告先拆大纲',
      ].join('\n');
      final text = composeInjection(
        entitySection: entity,
        variableText: variable,
        maxChars: 60,
      );
      expect(text.length <= 60, true, reason: '总长必须压在上限内');
      expect(text.startsWith('- 【当前对象'), true, reason: '实体段优先');
      // 每一行都必须是原文里的完整行（不能把某一行切开）。
      final sourceLines = <String>{
        ...entity.split('\n'),
        ...variable.split('\n'),
      };
      for (final line in text.split('\n')) {
        if (line.isEmpty) continue;
        expect(sourceLines.contains(line), true, reason: '不能切半句: $line');
      }
    });

    test('maxChars <= 0 返回空串；只有实体段时同样按行裁', () {
      expect(composeInjection(entitySection: 'x', maxChars: 0), '');
      const entity = '- 第一行要点\n- 第二行要点\n- 第三行要点';
      expect(
        composeInjection(entitySection: entity, maxChars: 9),
        '- 第一行要点',
      );
    });

    test('system 文本 + 实体段 + 易变注入 <= systemInjectMaxChars', () {
      const config = BrainConfig(systemInjectMaxChars: 300);
      const systemChars = 120;
      final room = injectionRoom(config, systemChars);
      expect(room, 180);
      const entity = '- 【当前对象 · 张三（患者）】\n- [主诉] 咳嗽三天';
      const variable = '【人格】你的表达倾向：语气温和。';
      final text = composeInjection(
        entitySection: entity,
        variableText: variable,
        maxChars: room,
      );
      expect(systemChars + text.length <= config.systemInjectMaxChars, true);
    });
  });

  group('双标签 / 情绪注入', () {
    test('下层只返回值，标签只在注入侧', () {
      final traits = PersonaTraits.baseline();
      expect(describeSelfTendency(traits).startsWith('表达倾向：'), false);
      expect(describeUserPreference(traits).startsWith('用户沟通偏好：'), false);
      expect(describeUserPreference(traits).contains('用户沟通偏好：'), false);
      expect(describeMood(MoodState.initial()).startsWith('当前心情：'), false);
    });

    test('buildInjection：没有【情绪】/当前心情/双标签，人格句还在', () async {
      final db = AppDatabase.memory();
      addTearDown(db.close);
      final card = await db.createCharacter(name: '小林', id: 'c1');
      final store = BrainStore(db);
      await store.savePersonaTraits(
        card.id,
        const PersonaTraits(
          user: <String, double>{
            'directness': 0.9,
            'pace': 0.9,
            'humor': 0.2,
            'detail': 0.9,
          },
          self: <String, double>{
            'warmth': 0.8,
            'directness': 0.8,
            'playfulness': 0.2,
            'proactivity': 0.2,
          },
        ),
      );
      // 情绪状态存在，但不应进 prompt。
      await store.saveMood(card.id, MoodState.initial(), reason: 'test');

      final injection = await BrainService(db).buildInjection(
        config: const BrainConfig(),
        characterId: card.id,
        currentInput: '今天聊点什么',
      );

      expect(injection.text.contains('【情绪】'), false);
      expect(injection.text.contains('当前心情'), false);
      expect(injection.moodLine, '');
      expect(injection.text.contains('表达倾向：表达倾向'), false);
      expect(injection.text.contains('用户沟通偏好：用户沟通偏好'), false);
      // 人格仍然注入，且只带一次标签。
      expect(injection.text.contains('【人格】'), true);
      expect(injection.text.contains('你的表达倾向：'), true);
      expect(injection.text.contains('对方的沟通偏好：'), true);
    });
  });

  group('clearAll 连带清实体/槽位/角色定义', () {
    test('全量清空：实体、要点、轮次、槽位、角色定义都不残留', () async {
      final db = AppDatabase.memory();
      addTearDown(db.close);
      final store = BrainStore(db);
      await db.createCharacter(
        name: '小林',
        id: 'c1',
        definition: '我是用户的长期助手',
        definitionVersion: 3,
      );
      await db.into(db.entities).insert(
            EntitiesCompanion.insert(
              id: 'e1',
              name: '张三',
              characterId: const Value('c1'),
            ),
          );
      await db.into(db.entityFacts).insert(
            EntityFactsCompanion.insert(
              id: 'f1',
              entityId: 'e1',
              characterId: const Value('c1'),
              factText: const Value('咳嗽三天'),
            ),
          );
      await db.into(db.entityTurns).insert(
            EntityTurnsCompanion.insert(
              entityId: 'e1',
              messageId: 'm1',
              characterId: const Value('c1'),
            ),
          );
      await db.into(db.brainWmState).insert(
            BrainWmStateCompanion.insert(
              sessionId: 's1',
              characterId: const Value('c1'),
            ),
          );
      await db.into(db.characterVersions).insert(
            CharacterVersionsCompanion.insert(
              characterId: 'c1',
              version: 1,
            ),
          );

      await store.clearAll();

      expect(await db.select(db.entities).get(), isEmpty);
      expect(await db.select(db.entityFacts).get(), isEmpty);
      expect(await db.select(db.entityTurns).get(), isEmpty);
      expect(await db.select(db.brainWmState).get(), isEmpty);
      expect(await db.select(db.characterVersions).get(), isEmpty);
      // 角色卡本身保留（用户资产），但模型写的「我是谁」被清掉。
      final cards = await db.select(db.characters).get();
      expect(cards.length, 1);
      expect(cards.single.definition, '');
      expect(cards.single.definitionVersion, 0);
    });

    test('按角色清空：只清指定角色，另一个角色的档案不动', () async {
      final db = AppDatabase.memory();
      addTearDown(db.close);
      final store = BrainStore(db);
      await db.createCharacter(name: '小林', id: 'c1');
      await db.createCharacter(name: '阿杰', id: 'c2');
      for (final entry in <String>['c1', 'c2']) {
        await db.into(db.entities).insert(
              EntitiesCompanion.insert(
                id: 'e-$entry',
                name: '张三',
                characterId: Value(entry),
              ),
            );
        await db.into(db.brainWmState).insert(
              BrainWmStateCompanion.insert(
                sessionId: 's-$entry',
                characterId: Value(entry),
              ),
            );
      }

      await store.clearAll(characterId: 'c1');

      final entities = await db.select(db.entities).get();
      expect(entities.length, 1);
      expect(entities.single.characterId, 'c2');
      final wm = await db.select(db.brainWmState).get();
      expect(wm.length, 1);
      expect(wm.single.characterId, 'c2');
      final cards = await db.select(db.characters).get();
      expect(cards.length, 2, reason: '两张角色卡都该保留');
      expect(cards.firstWhere((row) => row.id == 'c1').definition, '');
    });
  });

  group('召回只取 user 原文', () {
    test('assistant 的话不会被当成「你以前说过」', () async {
      final db = AppDatabase.memory();
      addTearDown(db.close);
      final card = await db.createCharacter(name: '小林', id: 'c1');
      final sessionId = await db.createSession(id: 's1', characterId: card.id);
      await db.addMessage(
        id: 'm-user',
        sessionId: sessionId,
        role: 'user',
        content: '我最近在学做饭，做得还行',
      );
      await db.addMessage(
        id: 'm-asst',
        sessionId: sessionId,
        role: 'assistant',
        content: '做饭要先热锅再下油，火别太大',
      );

      final service = BrainService(db);
      // 正例：user 原文可以被召回。
      final byUser = await service.buildInjection(
        config: const BrainConfig(),
        characterId: card.id,
        sessionId: sessionId,
        currentInput: '做饭',
      );
      expect(byUser.text.contains('你以前说过'), true);

      // 反例：只命中 assistant 原文时，不产生召回（否则等于把助手自己的旧输出
      // 当"用户说过的话"回灌）。
      final byAssistant = await service.buildInjection(
        config: const BrainConfig(),
        characterId: card.id,
        sessionId: sessionId,
        currentInput: '热锅',
      );
      expect(byAssistant.text.contains('你以前说过'), false);
      expect(byAssistant.text.contains('热锅'), false);
    });
  });
}
