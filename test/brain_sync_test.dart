import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/brain/brain_service.dart';
import 'package:keepsake/core/brain/brain_store.dart';
import 'package:keepsake/core/brain/brain_types.dart';
import 'package:keepsake/core/db/database.dart';
import 'package:keepsake/core/settings.dart';

/// v0.4.56（PR 1/4）：把基线 P0a（置信度/来源/元认知/explain）+ P0.5 的
/// brain 部分（按角色过滤 + U 层用户档案 + 当前角色行）同步到 App。
///
/// 边界：**文游（叙事/角色扮演）不属于 brain** —— 文游是独立可选插件、独立存储；
/// 本测试断言 brain 表里没有 narrative 相关列、设置开关只是占位默认关。
void main() {
  late AppDatabase db;
  late BrainStore store;
  late BrainService service;

  setUp(() async {
    db = AppDatabase.memory();
    store = BrainStore(db);
    service = BrainService(db);
    await db.createCharacter(name: '小林', id: 'c1');
  });

  tearDown(() async {
    await db.close();
  });

  Future<MemoryFact> firstFact({String side = 'user'}) async {
    final facts = await store.factsOf(side, characterId: 'c1');
    expect(facts, isNotEmpty);
    return facts.first;
  }

  // -------------------------------------------------------------------------
  // P0a：置信度公式 / 来源 / 措辞 / 反馈识别
  // -------------------------------------------------------------------------
  group('P0a 置信度与来源', () {
    test('conf = (n+1)/(n+m+2)，初值 0.5，保留 3 位', () {
      expect(factConfidence(0, 0), 0.5);
      expect(factConfidence(1, 0), 0.667);
      expect(factConfidence(0, 1), 0.333);
      expect(factConfidence(3, 1), 0.667);
      expect(factConfidence(5, 1), 0.75);
      expect(factConfidence(-2, -3), 0.5, reason: '负数归零');
    });

    test('来源种类：未知值回落 consolidated', () {
      expect(normalizeFactSource('user_said'), 'user_said');
      expect(normalizeFactSource('inferred'), 'inferred');
      expect(normalizeFactSource('bogus'), 'consolidated');
      expect(normalizeFactSource(null), 'consolidated');
    });

    test('注入措辞：没把握 / 推测 / 两者只加一个', () {
      expect(factWording(conf: 0.3, sourceKind: 'user_said'), '（没把握）');
      expect(factWording(conf: 0.9, sourceKind: 'inferred'), '（推测）');
      expect(factWording(conf: 0.3, sourceKind: 'inferred'), '（没把握，推测）');
      expect(factWording(conf: 0.9, sourceKind: 'user_said'), '');
      expect(factWording(conf: 0.4, sourceKind: 'user_said'), '', reason: '阈值是 <0.4');
    });

    test('确认/否定识别：只认句首短句', () {
      for (final text in <String>['对', '是的', '对的呢', '没错', '就是这样', '对的，继续说']) {
        expect(detectFactFeedback(text), 'confirm', reason: text);
      }
      for (final text in <String>['不对', '不是', '错了', '你记错了', '不是这样']) {
        expect(detectFactFeedback(text), 'deny', reason: text);
      }
      for (final text in <String>['对不起，我问别的', '对不对？', '好的', '不是这样呢', '']) {
        expect(detectFactFeedback(text), isNull, reason: text);
      }
    });

    test('规则抽取写入 = user_said；显式可传 inferred', () async {
      await store.mergeFacts(
        'user',
        <FactCandidate>[
          FactCandidate(text: '用户喜欢吃辣', kind: 'preference', weight: 0.7),
        ],
        characterId: 'c1',
      );
      expect(
        (await store.factsOf('user', characterId: 'c1')).single.sourceKind,
        'user_said',
      );
      await store.mergeFacts(
        'self',
        <FactCandidate>[
          FactCandidate(
            text: '用户可能在做副业',
            kind: 'other',
            weight: 0.5,
            sourceKind: 'inferred',
          ),
        ],
        characterId: 'c1',
      );
      expect(
        (await store.factsOf('self', characterId: 'c1')).single.sourceKind,
        'inferred',
      );
    });

    test('合并到已有行时保留来源与确认计数（不降级/不清零）', () async {
      await store.mergeFacts(
        'user',
        <FactCandidate>[
          FactCandidate(text: '用户喜欢喝茶', kind: 'preference', weight: 0.7),
        ],
        characterId: 'c1',
      );
      final fact = await firstFact();
      await store.confirmFact(fact.id, delta: 1);
      await store.mergeFacts(
        'user',
        <FactCandidate>[
          FactCandidate(
            text: '用户喜欢喝茶',
            kind: 'preference',
            weight: 0.7,
            sourceKind: 'inferred',
          ),
        ],
        characterId: 'c1',
      );
      final after = await firstFact();
      expect(after.id, fact.id, reason: '同作用域相似度合并成一条');
      expect(after.sourceKind, 'user_said', reason: '不能被 inferred 降级');
      expect(after.nPlus, 1, reason: '确认次数不能被清零');
    });

    test('confirmFact 正负：conf 升降 + weight 下降有下限', () async {
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '用户住在杭州',
        kind: 'profile',
        weight: 0.06,
      );
      final fact = await firstFact();
      expect(fact.conf, 0.5);
      final up = await store.confirmFact(fact.id, delta: 1);
      expect(up!.nPlus, 1);
      expect(up.conf > 0.5, true);
      final down = await store.confirmFact(fact.id, delta: -1);
      expect(down!.nMinus, 1);
      expect(down.conf < up.conf, true);
      expect(down.weight, 0.05, reason: '0.06-0.05 → 下限 0.05');
    });
  });

  // -------------------------------------------------------------------------
  // P0a：注入措辞 + 元认知 + explain
  // -------------------------------------------------------------------------
  group('P0a 注入', () {
    Future<BrainInjection> inject({int maxChars = 2000}) => service.buildInjection(
          config: BrainConfig(systemInjectMaxChars: maxChars),
          characterId: 'c1',
          sessionId: 's1',
          currentInput: '用户喜欢什么',
        );

    test('低置信事实带「（没把握）」并在尾部加元认知约束', () async {
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '用户喜欢喝黑咖啡',
        kind: 'preference',
        weight: 0.7,
      );
      final fact = await firstFact();
      await store.confirmFact(fact.id, delta: -1);
      await store.confirmFact(fact.id, delta: -1);
      final injection = await inject();
      expect(injection.text.contains('（没把握）'), true);
      expect(injection.text.contains(kUncertainFactHint), true);
      expect(injection.injectedFactIds.contains(fact.id), true);
      final item = injection.explain.firstWhere((row) => row['id'] == fact.id);
      expect(item['kind'], 'fact');
      expect(item['sourceKind'], 'user_said');
      expect(item['conf'] as double < 0.4, true);
      expect(item['score'], isNull);
    });

    test('inferred 事实带「（推测）」并加元认知约束', () async {
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '用户可能喜欢爬山',
        kind: 'preference',
        weight: 0.7,
        sourceKind: 'inferred',
      );
      final injection = await inject();
      expect(injection.text.contains('（推测）'), true);
      expect(injection.text.contains(kUncertainFactHint), true);
    });

    test('高置信 user_said 事实不加前缀、不加约束', () async {
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '用户住在杭州',
        kind: 'profile',
        weight: 0.9,
      );
      final fact = await firstFact();
      await store.confirmFact(fact.id, delta: 1);
      final injection = await inject();
      expect(injection.text.contains('用户住在杭州'), true);
      expect(injection.text.contains('（没把握）'), false);
      expect(injection.text.contains('（推测）'), false);
      expect(injection.text.contains(kUncertainFactHint), false);
    });

    test('上一轮注入的事实：下一轮「对」→ n+1；「不对」→ n-1；按会话隔离', () async {
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '用户养了一只猫',
        kind: 'event',
        weight: 0.6,
      );
      final fact = await firstFact();
      await inject(); // s1 注入 → 待反馈
      expect(service.pendingFactIds('s1'), contains(fact.id));

      // 别的会话说「对」不算（换会话不串）。
      expect(await service.observeFactFeedback(sessionId: 's2', text: '对'), 0);
      expect((await store.confidenceOf(fact.id))!.nPlus, 0);
      // 原会话说「对，就是这样」→ n_plus +1。
      expect(await service.observeFactFeedback(sessionId: 's1', text: '对，就是这样'), 1);
      expect((await store.confidenceOf(fact.id))!.nPlus, 1);
      // 同一条不会被连点：再次「对」不再涨。
      expect(await service.observeFactFeedback(sessionId: 's1', text: '对'), 0);
      expect((await store.confidenceOf(fact.id))!.nPlus, 1);
    });

    test('没有低置信/推测事实时不写 explain，也没有约束句', () async {
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '用户的名字叫小林',
        kind: 'profile',
        weight: 0.9,
      );
      final injection = await inject();
      expect(injection.text.contains('（推测）'), false);
      expect(injection.text.contains(kUncertainFactHint), false);
    });
  });

  // -------------------------------------------------------------------------
  // P0.5 brain 部分：U 层（设备级用户档案）
  // -------------------------------------------------------------------------
  group('P0.5 U 层', () {
    test('白名单外的字段直接拒绝', () async {
      final out = await store.upsertUserProfile(field: 'favorite_food', value: '川菜');
      expect(out.ok, false);
      expect(out.reason, 'unknown-field');
    });

    test('安全字段强制 safety/pinned/shareable，传 false 也强制为真', () async {
      final out = await store.upsertUserProfile(
        field: 'allergy',
        value: '青霉素',
        shareable: false,
        safety: false,
        pinned: false,
      );
      expect(out.ok, true);
      final row = out.entry!;
      expect(row.safety, 1);
      expect(row.pinned, 1);
      expect(row.shareable, 1);
    });

    test('userProfileForPrompt：只返回 shareable 或 safety/pinned 的字段', () async {
      await store.upsertUserProfile(field: 'name', value: '小林');
      await store.upsertUserProfile(
        field: 'timezone',
        value: 'Asia/Shanghai',
        shareable: false,
      );
      await store.upsertUserProfile(field: 'allergy', value: '青霉素');
      final rows = await store.userProfileForPrompt();
      final fields = <String>[for (final row in rows) row.field];
      expect(fields.contains('name'), true);
      expect(fields.contains('allergy'), true);
      expect(fields.contains('timezone'), false, reason: 'shareable=0 不注入');
    });

    test('U 层在注入里预留预算：极小预算下安全字段仍出现，非共享字段不出现', () async {
      await store.upsertUserProfile(
        field: 'timezone',
        value: 'Asia/Shanghai',
        shareable: false,
      );
      await store.upsertUserProfile(field: 'allergy', value: '青霉素');
      final injection = await service.buildInjection(
        config: const BrainConfig(systemInjectMaxChars: 80),
        characterId: 'c1',
        sessionId: 's1',
        currentInput: '你好',
      );
      expect(injection.text.contains('过敏'), true);
      expect(injection.text.contains('青霉素'), true);
      expect(injection.text.contains('【用户档案（设备级）】'), true);
      expect(injection.text.contains('Asia/Shanghai'), false);
    });

    test('自动抽取/导入永不写 U 层', () async {
      await db.createSession(id: 's1', characterId: 'c1');
      await db.addMessage(
        id: 'm1',
        sessionId: 's1',
        role: 'user',
        content: '我叫小林，我住在杭州，对青霉素过敏。',
      );
      await db.addMessage(
        id: 'm2',
        sessionId: 's1',
        role: 'assistant',
        content: '记住啦。',
      );
      await service.observeTurn(
        config: const BrainConfig(),
        characterId: 'c1',
        sessionId: 's1',
        turnMessageIds: const <String>['m1', 'm2'],
        userText: '我叫小林，我住在杭州，对青霉素过敏。',
        assistantText: '记住啦。',
      );
      await service.consolidateImportedSessions(
        memoryEnabled: true,
        moodEnabled: false,
        personaEnabled: false,
      );
      expect(await store.listUserProfile(), isEmpty, reason: '自动抽取永远不写 U');
    });

    test('全量「清空记忆」连 U 层一起清；按角色清空不动 U', () async {
      await store.upsertUserProfile(field: 'name', value: '小林');
      await service.clearAll(characterId: 'c1');
      expect(await store.listUserProfile(), isNotEmpty, reason: '按角色清空不动设备级 U');
      await service.clearAll();
      expect(await store.listUserProfile(), isEmpty);
    });

    test('注入里常驻「当前角色」行（角色名优先，缺省回落 id）', () async {
      final named = await service.buildInjection(
        config: const BrainConfig(),
        characterId: 'c1',
        sessionId: 's1',
        currentInput: '你好',
        characterName: '小林',
      );
      expect(named.text.contains('当前角色：小林'), true);
      final fallback = await service.buildInjection(
        config: const BrainConfig(),
        characterId: 'c1',
        sessionId: 's1',
        currentInput: '你好',
      );
      expect(fallback.text.contains('当前角色：c1'), true);
    });
  });

  // -------------------------------------------------------------------------
  // P0.5 brain 部分：按 characterId 读写过滤
  // -------------------------------------------------------------------------
  group('P0.5 角色隔离', () {
    test('原文召回按角色隔离（A 卡会话的原文不进 B 卡）', () async {
      await db.createCharacter(name: '阿杰', id: 'c2');
      await db.createSession(id: 'sc1', characterId: 'c1');
      await db.createSession(id: 'sc2', characterId: 'c2');
      await db.addMessage(
        id: 'm-c1',
        sessionId: 'sc1',
        role: 'user',
        content: '我最近在学做饭，做得还行',
      );
      await db.addMessage(
        id: 'm-c2',
        sessionId: 'sc2',
        role: 'user',
        content: '我在准备考试',
      );
      final c1 = await store.recallCandidates(characterId: 'c1');
      final c2 = await store.recallCandidates(characterId: 'c2');
      expect(c1.any((row) => row.messageId == 'm-c1'), true);
      expect(c1.any((row) => row.messageId == 'm-c2'), false);
      expect(c2.any((row) => row.messageId == 'm-c2'), true);
      expect(c2.any((row) => row.messageId == 'm-c1'), false);
    });

    test('事实按角色隔离（factsForPrompt 只看当前角色）', () async {
      await db.createCharacter(name: '阿杰', id: 'c2');
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '用户的猫叫豆豆',
        kind: 'preference',
      );
      final c1 = await store.factsForPrompt('user', characterId: 'c1');
      final c2 = await store.factsForPrompt('user', characterId: 'c2');
      expect(c1.any((fact) => fact.text.contains('豆豆')), true);
      expect(c2.any((fact) => fact.text.contains('豆豆')), false);
    });
  });

  // -------------------------------------------------------------------------
  // schema / 边界（文游不属于 brain）
  // -------------------------------------------------------------------------
  group('schema 与边界', () {
    test('schemaVersion=10，facts 新列可读写（旧行默认 consolidated / 0）', () async {
      expect(db.schemaVersion, 10);
      await db.into(db.memoryFacts).insert(
            MemoryFactsCompanion.insert(
              id: 'legacy',
              characterId: const Value('c1'),
              side: 'user',
              factText: const Value('旧版本事实'),
            ),
          );
      final row = await (db.select(db.memoryFacts)
            ..where((t) => t.id.equals('legacy')))
          .getSingleOrNull();
      expect(row!.sourceKind, 'consolidated');
      expect(row.nPlus, 0);
      expect(row.nMinus, 0);
      expect(factConfidence(row.nPlus, row.nMinus), 0.5);
    });

    test('brain 表不含 narrative / 叙事态列（文游是独立插件）', () async {
      Future<Set<String>> columnsOf(String table) async {
        final rows = await db
            .customSelect('PRAGMA table_info($table)')
            .get();
        return <String>{for (final row in rows) row.read<String>('name')};
      }

      final sessions = await columnsOf('sessions');
      final messages = await columnsOf('messages');
      final facts = await columnsOf('memory_facts');
      final episodes = await columnsOf('memory_episodes');
      expect(sessions.contains('narrative_level'), false);
      expect(messages.contains('narrative'), false);
      expect(facts.contains('narrative'), false);
      expect(episodes.contains('narrative'), false);
    });

    test('文游只是一个默认关闭的占位开关，不进 brain 配置', () {
      const settings = Settings();
      expect(settings.storyModeEnabled, false);
      // brain 配置里没有任何叙事/文游字段（只有 P0a/P0.5 的 brain 开关）。
      const config = BrainConfig();
      expect(config.memoryEnabled, true);
      expect(config.factScopeFilter, true);
      expect(config.caseAnchorEnabled, true);
      expect(settings.factScopeFilter, true);
    });
  });
}
