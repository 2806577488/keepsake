import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/brain/brain_entities.dart';
import 'package:keepsake/core/brain/brain_entities_store.dart';
import 'package:keepsake/core/brain/brain_service.dart' show composeInjection;
import 'package:keepsake/core/db/database.dart';

/// v2.3.3 匿名病例回归（对齐 dsh-brain `test/case.test.mjs` 的 12 条）：
///
/// 1. 锚点规则：症状 + 患者语境才算数；「我头疼」/闲聊不建；
/// 2. 同会话多轮 = 同一个病例；显式换人 = 同会话再建一个；
/// 3. 后来给名字 → 病例的轮次/要点并入具名实体、病例消失、焦点切走；
/// 4. 指代（他/这个）接回**焦点里的**当前病例；闲聊不注入；
/// 5. 跨会话不复用（同名症状各建各的）；
/// 6. 开关/自定义词表生效；schema 迁移后 `session_id` 可读写。
void main() {
  late AppDatabase db;
  late BrainEntityStore store;

  setUp(() async {
    db = AppDatabase.memory();
    store = BrainEntityStore(db);
    // 实体表带 characterId 隔离，但没有外键，所以不需要真实角色卡数据。
    await db.createCharacter(name: '测试角色', id: 'c1');
  });

  tearDown(() async {
    await db.close();
  });

  Future<void> ingest(
    String messageId,
    String user, {
    String sessionId = 's1',
  }) async {
    await store.ingestMessages(
      characterId: 'c1',
      sessionId: sessionId,
      messages: <IngestMessage>[
        IngestMessage(
          messageId: messageId,
          userText: user,
          at: DateTime(2026, 12, 9, 10),
        ),
      ],
    );
  }

  Future<int> caseCount() async =>
      (await store.listForCharacter('c1')).where((row) => row.kind == 'case').length;

  // -------------------------------------------------------------------------
  // 1. 锚点规则（纯函数）
  // -------------------------------------------------------------------------
  group('病例锚（纯函数）', () {
    test('症状 + 患者语境才算数', () {
      final first = extractCaseAnchor('这个病人头晕三天');
      expect(first?.anchor, '头晕');
      expect(first?.switched, false);
      expect(extractCaseAnchor('他咳嗽一周了')?.anchor, '咳嗽');
      expect(extractCaseAnchor('我头疼得厉害'), isNull, reason: '「我」是用户自己');
      expect(extractCaseAnchor('今天天气不错'), isNull);
      expect(extractCaseAnchor('帮我看下这段代码'), isNull);
    });

    test('显式换人会被标记', () {
      final anchor = extractCaseAnchor('来看另一个病人，胃胀两天');
      expect(anchor?.switched, true);
      expect(anchor?.anchor, '胃胀');
    });

    test('kindLabelOf：case → 病例', () {
      expect(kindLabelOf('case'), '病例');
      expect(kindLabelOf('patient'), '患者');
    });

    test('词表可配：自定义词生效、空串回落默认词表', () {
      final custom = parseCaseSymptomTerms('偏头疼\n胃反酸，怕风');
      expect(custom, <String>['偏头疼', '胃反酸', '怕风']);
      expect(
        extractCaseAnchor('这个病人偏头疼', symptomTerms: custom)?.anchor,
        '偏头疼',
      );
      expect(
        extractCaseAnchor('这个病人头晕', symptomTerms: custom),
        isNull,
        reason: '自定义词表覆盖默认词表',
      );
      expect(parseCaseSymptomTerms(''), kCaseSymptomTerms);
    });
  });

  // -------------------------------------------------------------------------
  // 2. 同会话病例生命周期
  // -------------------------------------------------------------------------
  group('本会话病例', () {
    test('同一会话多轮：还是同一个病例（名字=首个症状锚）', () async {
      await ingest('m1', '这个病人头晕三天');
      await ingest('m2', '还是头晕，伴口干');
      final entity = await store.sessionCase('c1', 's1');
      expect(entity, isNotNull);
      expect(entity!.kind, 'case');
      expect(entity.name, '头晕');
      expect(entity.sessionId, 's1');
      expect(await caseCount(), 1);
      final view = await store.profile(
        characterId: 'c1',
        entityId: entity.id,
        turnLimit: 5,
      );
      expect(view!.turns.length, 2);
    });

    test('渲染成「未命名患者（病例 · 头晕）」，不把症状当人名', () async {
      await ingest('m1', '这个病人头晕三天');
      final entity = await store.sessionCase('c1', 's1');
      final view = await store.profile(
        characterId: 'c1',
        entityId: entity!.id,
      );
      final text = renderEntitySection(<EntityProfileView>[view!]);
      expect(text.contains('【当前对象 · 未命名患者（病例 · 头晕）】'), true);
      expect(text.contains('聊到：这个病人头晕三天'), true);
      final named = (await store.listForCharacter('c1'))
          .where((row) => row.kind != 'case')
          .toList();
      expect(named, isEmpty, reason: '不能把「头晕」建成人名对象');
    });

    test('病例段照样走整行裁剪：注入总长仍 ≤ 上限', () {
      const profile = EntityProfileView(
        name: '头晕',
        kind: 'case',
        kindLabel: '病例',
        facts: <EntityFactView>[
          EntityFactView(kind: '主诉', text: '头晕三天，伴口干'),
        ],
        turns: <EntityTurnView>[
          EntityTurnView(text: '这个病人头晕三天'),
        ],
      );
      final entitySection = renderEntitySection(
        const <EntityProfileView>[profile],
      );
      expect(entitySection.contains('未命名患者（病例 · 头晕）'), true);
      final text = composeInjection(
        entitySection: entitySection,
        variableText: '【人格】你的表达倾向：语气温和。',
        maxChars: 120,
      );
      expect(text.length <= 120, true);
    });

    test('显式换人：同会话再建一个病例', () async {
      await ingest('m1', '这个病人头晕三天');
      await ingest('m2', '来看另一个病人，胃胀两天');
      expect(await caseCount(), 2);
      final latest = await store.sessionCase('c1', 's1');
      expect(latest!.name, '胃胀');
    });

    test('换人后指代接回**新的**那个病例（由焦点决定，不是最近创建）', () async {
      await ingest('m1', '这个病人头晕三天');
      await ingest('m2', '来看另一个病人，胃胀两天');
      final resolved = await store.resolveForTurn(
        characterId: 'c1',
        sessionId: 's1',
        text: '他今天怎么样？',
      );
      expect(resolved.profiles.length, 1);
      expect(resolved.profiles.first.kind, 'case');
      expect(resolved.profiles.first.name, '胃胀');
      expect(resolved.viaFocus, true);
    });

    test('后来给名字：病例并入具名对象、焦点切到具名', () async {
      await ingest('m1', '这个病人头晕三天');
      await ingest('m2', '来看另一个病人，胃胀两天');
      await ingest('m3', '患者张三，胃胀好些了');
      final zhang = await store.findByName('c1', '张三');
      expect(zhang, isNotNull);
      expect(zhang!.kind, 'patient');
      final view = await store.profile(
        characterId: 'c1',
        entityId: zhang.id,
        factLimit: 10,
        turnLimit: 10,
      );
      expect(view!.turns.length >= 2, true, reason: '病例的轮次要跟着过去');
      expect(await store.currentCase('c1', 's1'), isNull, reason: '病例让位给具名对象');
      expect(await caseCount(), 1, reason: '被并入的病例行已删除（只剩更早那个）');
      final focus = await store.focusEntities('c1', 's1');
      expect(focus.any((row) => row.id == zhang.id), true, reason: '焦点没切到张三');
    });

    test('升级时要点随轮次一起搬到具名对象', () async {
      await ingest('m1', '这个病人头痛');
      final caseEntity = (await store.sessionCase('c1', 's1'))!;
      await store.addFact(
        characterId: 'c1',
        entityId: caseEntity.id,
        kind: '主诉',
        text: '头痛三天，胀痛',
      );
      final named = await store.upsert(
        characterId: 'c1',
        kind: 'patient',
        name: '李四',
      );
      final moved = await store.upgradeCaseToEntity(
        characterId: 'c1',
        caseId: caseEntity.id,
        entityId: named.id,
      );
      expect(moved >= 1, true);
      final view = await store.profile(
        characterId: 'c1',
        entityId: named.id,
        factLimit: 10,
      );
      expect(
        view!.facts.any((fact) => fact.kind == '主诉' && fact.text.contains('头痛三天')),
        true,
      );
      final gone = await (db.select(db.entities)
            ..where((t) => t.id.equals(caseEntity.id)))
          .getSingleOrNull();
      expect(gone, isNull, reason: '病例行应被删除');
    });
  });

  // -------------------------------------------------------------------------
  // 3. 解析（这一轮在说谁）
  // -------------------------------------------------------------------------
  group('resolveForTurn', () {
    test('指代词接回本会话的当前病例', () async {
      await ingest('m1', '有个病人头晕', sessionId: 's2');
      final resolved = await store.resolveForTurn(
        characterId: 'c1',
        sessionId: 's2',
        text: '他今天怎么样？',
      );
      expect(resolved.profiles.length, 1);
      expect(resolved.profiles.first.kind, 'case');
      expect(resolved.profiles.first.name, '头晕');
      expect(resolved.viaFocus, true);
    });

    test('闲聊不注入病例', () async {
      await ingest('m1', '有个病人头晕', sessionId: 's2');
      final resolved = await store.resolveForTurn(
        characterId: 'c1',
        sessionId: 's2',
        text: '今天天气不错，出去走走',
      );
      expect(resolved.profiles, isEmpty);
    });

    test('首次说症状就能建病例并给出档案', () async {
      final resolved = await store.resolveForTurn(
        characterId: 'c1',
        sessionId: 's3',
        text: '来了一个病人胃胀',
      );
      expect(resolved.profiles.length, 1);
      expect(resolved.profiles.first.kind, 'case');
      expect(resolved.profiles.first.name, '胃胀');
      expect(await store.sessionCase('c1', 's3'), isNotNull);
    });

    test('caseAnchorEnabled=false：行为退回（不建病例）', () async {
      final resolved = await store.resolveForTurn(
        characterId: 'c1',
        sessionId: 's4',
        text: '来了一个病人胃胀',
        caseAnchorEnabled: false,
      );
      expect(resolved.profiles, isEmpty);
      expect(await store.sessionCase('c1', 's4'), isNull);
      expect(await caseCount(), 0);
    });

    test('自定义词表生效', () async {
      final resolved = await store.resolveForTurn(
        characterId: 'c1',
        sessionId: 's5',
        text: '这个病人偏头疼',
        caseSymptomTerms: parseCaseSymptomTerms('偏头疼'),
      );
      expect(resolved.profiles.first.kind, 'case');
      expect(resolved.profiles.first.name, '偏头疼');
    });
  });

  // -------------------------------------------------------------------------
  // 4. 跨会话隔离
  // -------------------------------------------------------------------------
  group('跨会话', () {
    test('两个会话都说头晕：各建各的，不互相复用', () async {
      await ingest('m1', '这个病人头晕', sessionId: 'sa');
      await ingest('m2', '这个病人头晕', sessionId: 'sb');
      final a = await store.sessionCase('c1', 'sa');
      final b = await store.sessionCase('c1', 'sb');
      expect(a, isNotNull);
      expect(b, isNotNull);
      final aRow = a!;
      final bRow = b!;
      expect(aRow.id == bRow.id, false);
      expect(aRow.sessionId, 'sa');
      expect(bRow.sessionId, 'sb');
      expect(await caseCount(), 2);
    });

    test('会话 A 的病例升级不影响会话 B 的当前病例', () async {
      await ingest('m1', '这个病人头晕', sessionId: 'sa');
      await ingest('m2', '这个病人头晕', sessionId: 'sb');
      final b = await store.sessionCase('c1', 'sb');
      expect(b, isNotNull);
      await ingest('m3', '患者张三，头晕好些了', sessionId: 'sa');
      final current = await store.currentCase('c1', 'sb');
      expect(current, isNotNull);
      expect(current!.id, b!.id);
    });
  });

  // -------------------------------------------------------------------------
  // 5. DB：schema 迁移后的字段
  // -------------------------------------------------------------------------
  group('DB schema', () {
    test('schemaVersion=10，entities.sessionId 可读写（命名实体为 NULL）', () async {
      expect(db.schemaVersion, 10);
      final named = await store.upsert(
        characterId: 'c1',
        kind: 'patient',
        name: '张三',
      );
      expect(named.sessionId, isNull, reason: '命名实体不绑会话');
      await (db.update(db.entities)..where((t) => t.id.equals(named.id))).write(
        EntitiesCompanion(sessionId: Value('s-migrated')),
      );
      final reloaded = await (db.select(db.entities)
            ..where((t) => t.id.equals(named.id)))
          .getSingleOrNull();
      expect(reloaded!.sessionId, 's-migrated');

      final caseRow = await store.ensureSessionCase(
        characterId: 'c1',
        sessionId: 'sx',
        anchor: '头晕',
      );
      expect(caseRow, isNotNull);
      expect(caseRow!.kind, 'case');
      expect(caseRow.sessionId, 'sx');
    });
  });
}
