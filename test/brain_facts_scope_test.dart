import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/brain/brain_service.dart';
import 'package:keepsake/core/brain/brain_store.dart';
import 'package:keepsake/core/brain/brain_types.dart';
import 'package:keepsake/core/db/database.dart';

/// v2.3.2 事实作用域回归（对齐 dsh-brain `test/facts-scope.test.mjs` 的等价断言）：
///
/// 1. 会话事实只在来源会话可见（A 会话的事件不进 B 会话）；
/// 2. 长期画像（global）处处可见；
/// 3. 拿不到会话 id → 只返回 global（fail-closed）；
/// 4. `entity` 作用域只在本轮【当前对象】命中时可见；
/// 5. 同文本不同作用域各存一条（不被相似度合并）；
/// 6. `factScopeFilter:false` 退回"全池"；
/// 7. 开关关掉后导入整理不写表；
/// 8. 写入归因：event → session、profile → global、没会话 → global。
void main() {
  late AppDatabase db;
  late BrainStore store;

  setUp(() async {
    db = AppDatabase.memory();
    store = BrainStore(db);
    await db.createCharacter(name: '测试角色', id: 'c1');
  });

  tearDown(() async {
    await db.close();
  });

  Future<List<MemoryFact>> promptFacts(
    String side, {
    String query = '',
    String? sessionId,
    List<String> entityIds = const <String>[],
    bool filterEnabled = true,
  }) =>
      store.factsForPrompt(
        side,
        characterId: 'c1',
        query: query,
        limit: 20,
        sessionId: sessionId,
        entityIds: entityIds,
        filterEnabled: filterEnabled,
      );

  List<String> textsOf(List<MemoryFact> facts) =>
      <String>[for (final fact in facts) fact.text];

  group('写入归因', () {
    test('event → session（scope_id = 来源会话）', () async {
      await store.mergeFacts(
        'user',
        <FactCandidate>[
          FactCandidate(text: '用户明天要面试', kind: 'event', weight: 0.6),
        ],
        characterId: 'c1',
        sessionId: 'sA',
      );
      final rows = await db.select(db.memoryFacts).get();
      expect(rows.length, 1);
      expect(rows.single.scopeKind, 'session');
      expect(rows.single.scopeId, 'sA');
      expect(rows.single.sourceSession, 'sA');
    });

    test('profile → global（长期画像跨会话）', () async {
      await store.mergeFacts(
        'user',
        <FactCandidate>[
          FactCandidate(text: '用户喜欢吃辣', kind: 'preference', weight: 0.7),
        ],
        characterId: 'c1',
        sessionId: 'sA',
      );
      final rows = await db.select(db.memoryFacts).get();
      expect(rows.single.scopeKind, 'global');
      expect(rows.single.scopeId, '');
      // 来源会话仍保留做溯源。
      expect(rows.single.sourceSession, 'sA');
    });

    test('没有会话 id → 一律 global（宁可全局可见，也不静默丢事实）', () async {
      await store.mergeFacts(
        'user',
        <FactCandidate>[
          FactCandidate(text: '用户明天要面试', kind: 'event', weight: 0.6),
        ],
        characterId: 'c1',
      );
      final rows = await db.select(db.memoryFacts).get();
      expect(rows.single.scopeKind, 'global');
      expect(rows.single.scopeId, '');
    });
  });

  group('读取过滤（fail-closed）', () {
    setUp(() async {
      // A 会话的事件事实 + 全局偏好事实。
      await store.mergeFacts(
        'user',
        <FactCandidate>[
          FactCandidate(text: '用户明天要面试', kind: 'event', weight: 0.6),
        ],
        characterId: 'c1',
        sessionId: 'sA',
      );
      await store.mergeFacts(
        'user',
        <FactCandidate>[
          FactCandidate(text: '用户喜欢吃辣', kind: 'preference', weight: 0.7),
        ],
        characterId: 'c1',
        sessionId: 'sA',
      );
    });

    test('会话 A 的事件事实不进会话 B', () async {
      final inA = textsOf(await promptFacts('user', sessionId: 'sA'));
      expect(inA.contains('用户明天要面试'), true);
      final inB = textsOf(await promptFacts('user', sessionId: 'sB'));
      expect(inB.contains('用户明天要面试'), false);
    });

    test('global 画像处处可见（A / B / 无会话）', () async {
      for (final sessionId in <String?>['sA', 'sB', null]) {
        final facts = textsOf(
          await promptFacts('user', sessionId: sessionId),
        );
        expect(facts.contains('用户喜欢吃辣'), true, reason: 'session=$sessionId');
      }
    });

    test('拿不到会话 id → 只返回 global（session 事实 fail-closed）', () async {
      final facts = textsOf(await promptFacts('user'));
      expect(facts.contains('用户明天要面试'), false);
      expect(facts.contains('用户喜欢吃辣'), true);
    });

    test('entity 作用域只在本轮当前对象命中时可见', () async {
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '张三青霉素过敏',
        kind: 'other',
        scopeKind: 'entity',
        scopeId: 'ent-张三',
      );
      final hit = textsOf(
        await promptFacts('user', entityIds: const <String>['ent-张三']),
      );
      expect(hit.contains('张三青霉素过敏'), true);
      final miss = textsOf(
        await promptFacts('user', entityIds: const <String>['ent-李四']),
      );
      expect(miss.contains('张三青霉素过敏'), false);
      final none = textsOf(await promptFacts('user'));
      expect(none.contains('张三青霉素过敏'), false);
    });

    test('character 作用域只在当前角色命中时可见', () async {
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '这个角色专属备注',
        kind: 'other',
        scopeKind: 'character',
        scopeId: 'c1',
      );
      final hit = textsOf(await promptFacts('user'));
      expect(hit.contains('这个角色专属备注'), true);
      // 作用域 id 对不上 → 不可见（factsForPrompt 传的 characterId=c1）。
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '别的角色专属备注',
        kind: 'other',
        scopeKind: 'character',
        scopeId: 'c2',
      );
      final miss = textsOf(await promptFacts('user'));
      expect(miss.contains('别的角色专属备注'), false);
    });

    test('factScopeFilter:false 退回全池（能拿到别的会话事实）', () async {
      final all = textsOf(
        await promptFacts('user', sessionId: 'sB', filterEnabled: false),
      );
      expect(all.contains('用户明天要面试'), true);
    });
  });

  group('作用域与去重', () {
    test('同文本不同作用域各存一条，同作用域才合并', () async {
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '张三青霉素过敏',
        kind: 'event',
        scopeKind: 'session',
        scopeId: 'sA',
      );
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '张三青霉素过敏',
        kind: 'event',
        scopeKind: 'entity',
        scopeId: 'ent-张三',
      );
      var rows = await db.select(db.memoryFacts).get();
      expect(rows.length, 2, reason: '不同作用域不能被相似度合并');
      // 同作用域再写一次 → 合并成一条（权重微增）。
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '张三青霉素过敏',
        kind: 'event',
        scopeKind: 'entity',
        scopeId: 'ent-张三',
      );
      rows = await db.select(db.memoryFacts).get();
      expect(rows.length, 2);
      final entityRow = rows.firstWhere((row) => row.scopeKind == 'entity');
      expect(entityRow.weight > 0.5, true);
    });

    test('旧数据默认 global，新列可读写（schema 8）', () async {
      expect(db.schemaVersion, 10);
      await db.into(db.memoryFacts).insert(
            MemoryFactsCompanion.insert(
              id: 'legacy-1',
              characterId: const Value('c1'),
              side: 'user',
              factText: const Value('旧版本存下来的事实'),
            ),
          );
      final row = await (db.select(db.memoryFacts)
            ..where((t) => t.id.equals('legacy-1')))
          .getSingleOrNull();
      expect(row!.scopeKind, 'global');
      expect(row.scopeId, '');
      expect(row.sourceSession, isNull);
    });
  });

  group('导入整理的开关门控（审计 §5）', () {
    setUp(() async {
      await db.createSession(id: 's1', characterId: 'c1');
      await db.addMessage(
        id: 'm-user',
        sessionId: 's1',
        role: 'user',
        content: '我叫小林，我明天要面试，最近有点累。',
      );
      await db.addMessage(
        id: 'm-asst',
        sessionId: 's1',
        role: 'assistant',
        content: '先准备自我介绍，早点睡。',
      );
    });

    test('三层全关：导入整理不写任何表', () async {
      final done = await BrainService(db).consolidateImportedSessions(
        memoryEnabled: false,
        moodEnabled: false,
        personaEnabled: false,
      );
      expect(done, 0);
      expect(await db.select(db.memoryFacts).get(), isEmpty);
      expect(await db.select(db.memoryEpisodes).get(), isEmpty);
      expect(await db.select(db.moodStates).get(), isEmpty);
      expect(await db.select(db.personaTraitRows).get(), isEmpty);
    });

    test('只开情绪：只写 mood，不写 facts/episodes/persona', () async {
      await BrainService(db).consolidateImportedSessions(
        memoryEnabled: false,
        moodEnabled: true,
        personaEnabled: false,
      );
      expect(await db.select(db.memoryFacts).get(), isEmpty);
      expect(await db.select(db.memoryEpisodes).get(), isEmpty);
      expect(await db.select(db.personaTraitRows).get(), isEmpty);
      expect((await db.select(db.moodStates).get()).length, 1);
    });

    test('记忆开着：facts/episodes 写入且 event 事实带会话作用域', () async {
      await BrainService(db).consolidateImportedSessions(
        memoryEnabled: true,
        moodEnabled: false,
        personaEnabled: false,
      );
      expect((await db.select(db.memoryFacts).get()).isNotEmpty, true);
      expect((await db.select(db.memoryEpisodes).get()).isNotEmpty, true);
      expect(await db.select(db.moodStates).get(), isEmpty);
      // 「我明天要面试」是 event → 该会话作用域。
      final facts = await db.select(db.memoryFacts).get();
      final event = facts.where((row) => row.scopeKind == 'session').toList();
      expect(event.isNotEmpty, true);
      expect(event.every((row) => row.scopeId == 's1'), true);
      // 画像类（名字/偏好）仍然是 global。
      expect(facts.any((row) => row.scopeKind == 'global'), true);
    });
  });
}
