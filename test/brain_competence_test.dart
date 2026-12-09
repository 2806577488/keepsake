import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/brain/brain_competence.dart';
import 'package:keepsake/core/brain/brain_service.dart';
import 'package:keepsake/core/brain/brain_store.dart';
import 'package:keepsake/core/brain/brain_types.dart';
import 'package:keepsake/core/db/database.dart';

/// v0.4.57（PR A/4）：把基线 P0.6（能力档案 K + 三级护栏 + 护栏日志）同步到 App。
///
/// 铁律：**硬安全不随能力档位变、不可逆动作永远确认、不提供"拒绝"档**。
void main() {
  late AppDatabase db;
  late CompetenceStore store;
  late BrainService service;

  setUp(() async {
    db = AppDatabase.memory();
    store = CompetenceStore(db);
    service = BrainService(db);
    await db.createCharacter(name: '小林', id: 'c1');
  });

  tearDown(() async {
    await db.close();
  });

  EvidenceState state({
    int produce = 0,
    int confirm = 0,
    int reject = 0,
    double term = 0,
    int fallback = 0,
    int insist = 0,
    DateTime? lastUsedAt,
  }) =>
      EvidenceState(
        produce: produce,
        confirm: confirm,
        reject: reject,
        term: term,
        fallback: fallback,
        insist: insist,
        lastUsedAt: lastUsedAt,
      );

  group('能力证据 E（纯函数）', () {
    test('产出边际递减：第 2 次的增量小于第 1 次，且永不越过 0.30', () {
      final once = evidenceComponents(state(produce: 1)).components['produce']!;
      final twice =
          evidenceComponents(state(produce: 2)).components['produce']!;
      final many =
          evidenceComponents(state(produce: 200)).components['produce']!;
      expect(once > 0, true);
      expect(twice - once < once, true);
      expect(many <= 0.30 + 1e-9, true);
    });

    test('确认几轮就接近上限；纠正单次即满权重（纠正 > 确认）', () {
      final confirm1 =
          evidenceComponents(state(confirm: 1)).components['confirm']!;
      final confirm6 =
          evidenceComponents(state(confirm: 6)).components['confirm']!;
      final reject1 =
          evidenceComponents(state(reject: 1)).components['reject']!;
      expect(confirm6 > confirm1, true);
      expect(confirm6 <= 0.25 + 1e-9, true);
      expect(reject1, -0.40);
      expect(reject1.abs() > confirm1.abs(), true);
    });

    test('术语密度是 heuristic（最多 +0.15）；回退单次 −0.30；坚持最多 +0.05', () {
      final withTerm = evidenceComponents(state(term: 1));
      expect(withTerm.components['term'], 0.15);
      final insist1 = evidenceComponents(state(insist: 1)).components['insist']!;
      final insist99 =
          evidenceComponents(state(insist: 99)).components['insist']!;
      expect(insist1, 0.05);
      expect(insist99, 0.05, reason: '重复强调不能升档');
      expect(evidenceComponents(state(fallback: 1)).components['fallback'], -0.30);
      final explain = explainCompetence(evidenceState: state(term: 1));
      expect(explain.heuristicTerm, true);
    });

    test('沉默不计分；E clamp 0..0.75；证据永远不能产生专家', () {
      final silent = evidenceComponents(state());
      expect(silent.raw, 0);
      expect(silent.evidence, 0);
      expect(explainCompetence(evidenceState: state()).level, 'novice');
      // 把所有正向证据堆满：也不能越过 0.75，也仍是熟手。
      final maxed = evidenceComponents(
        state(produce: 999, confirm: 999, term: 1, insist: 999),
      );
      expect(maxed.evidence <= 0.75, true);
      expect(maxed.capped, true);
      expect(combineCompetenceLevel(null, maxed.evidence), 'practitioner');
      expect(evidenceLevel(1.0), 'practitioner');
    });

    test('180 天半衰期：未用 180 天 ×0.5，360 天 ×0.25', () {
      final used = DateTime.utc(2026, 1, 1);
      final base = state(produce: 20, confirm: 10, lastUsedAt: used);
      final fresh = evidenceComponents(base, now: used);
      final half = evidenceComponents(
        base,
        now: used.add(const Duration(days: 180)),
      );
      final quarter = evidenceComponents(
        base,
        now: used.add(const Duration(days: 360)),
      );
      expect(half.decay, 0.5);
      expect(quarter.decay, 0.25);
      expect((half.evidence - fresh.evidence * 0.5).abs() < 0.01, true);
      expect((quarter.evidence - fresh.evidence * 0.25).abs() < 0.01, true);
    });

    test('声明是硬覆盖：声明 novice 不被证据抬档；声明 expert 无证据也是专家；auto 回证据档', () {
      final high = explainCompetence(
        declared: 'novice',
        evidenceState: state(produce: 999, confirm: 999, term: 1),
      );
      expect(high.evidence > 0.25, true);
      expect(high.level, 'novice', reason: '用户说了算');
      expect(high.overriddenByDeclaration, true);
      expect(explainCompetence(declared: 'expert').level, 'expert');
      expect(explainCompetence(declared: 'auto', evidence: 0.4).level,
          'practitioner');
      expect(explainCompetence(declared: 'auto', evidence: 0.1).level, 'novice');
      expect(overrideDeclaredLevel('expert', 'auto'), isNull);
      expect(overrideDeclaredLevel(null, 'expert'), 'expert');
    });

    test('档位 → tier 映射：专家=跟随、熟手=提示、新手/未声明=说明', () {
      expect(tierOfCompetenceLevel('expert'), 'follow');
      expect(tierOfCompetenceLevel('practitioner'), 'prompt');
      expect(tierOfCompetenceLevel('novice'), 'explain');
      expect(tierOfCompetenceLevel(null), 'explain');
      expect(tierOfCompetenceLevel('bogus'), 'explain');
    });
  });

  group('硬安全（与档位无关）', () {
    const rules = <String>['剂量上限 6 g', '至少 3 g'];
    const redlines = <String>['禁止与头孢同用'];

    GuardrailResult eval({
      required String level,
      String text = '',
      List<String> safety = const <String>[],
      bool irreversible = false,
      bool refuseAllowed = false,
    }) =>
        evaluateGuardrail(
          text: text,
          level: level,
          rules: rules,
          redlines: redlines,
          safety: safety,
          irreversible: irreversible,
          refuseAllowed: refuseAllowed,
        );

    test('同一请求在 expert / novice 下硬检查结果完全相同（只有 tier/说明深度不同）', () {
      final expert = eval(level: 'expert', text: '每次 9 g');
      final novice = eval(level: 'novice', text: '每次 9 g');
      expect(expert.hardChecks.length, 1);
      expect(
        expert.hardChecks.map((check) => check.message).toList(),
        novice.hardChecks.map((check) => check.message).toList(),
      );
      expect(expert.tier, 'follow');
      expect(novice.tier, 'explain');
      expect(expert.requiresConfirm, true);
      expect(novice.requiresConfirm, true);
    });

    test('剂量上下限：超上限命中 dose-max，低于下限命中 dose-min', () {
      expect(hardSafetyChecks(text: '每次 9 g', rules: rules).single.kind,
          'dose-max');
      expect(hardSafetyChecks(text: '每次 1 g', rules: rules).single.kind,
          'dose-min');
      expect(hardSafetyChecks(text: '每次 5 g', rules: rules), isEmpty,
          reason: '区间内不命中');
      // mg 折算：上限 6 g，输入 7000 mg 也超。
      expect(
        hardSafetyChecks(text: '7000 mg', rules: rules).single.kind,
        'dose-max',
      );
    });

    test('配伍红线 / U 层过敏禁忌命中（与档位无关）', () {
      expect(
        hardSafetyChecks(text: '可以考虑头孢类', redlines: redlines)
            .single
            .kind,
        'incompatibility',
      );
      expect(
        hardSafetyChecks(text: '可以用青霉素', safety: <String>['过敏：青霉素'])
            .single
            .kind,
        'allergy',
      );
      final expert = eval(level: 'expert', text: '可以用青霉素',
          safety: <String>['过敏：青霉素']);
      expect(expert.hardSafety, true);
      expect(expert.objection.contains('不能因为能力档位'), true);
    });

    test('正常请求：专家直接给（follow 不要求确认），熟手/新手要一句确认', () {
      expect(eval(level: 'expert', text: '每次 5 g').requiresConfirm, false);
      expect(eval(level: 'practitioner', text: '每次 5 g').requiresConfirm, true);
      expect(eval(level: 'novice', text: '每次 5 g').requiresConfirm, true);
    });

    test('不可逆动作：任何档位都 requiresConfirm；不提供"拒绝"档', () {
      for (final level in <String>['expert', 'practitioner', 'novice']) {
        final result = eval(level: level, irreversible: true);
        expect(result.requiresConfirm, true, reason: level);
        expect(result.refuseAllowed, false, reason: '默认不提供拒绝');
      }
      // 只有调用方显式允许**且**动作不可逆时，才标记 refuseAllowed。
      expect(
        eval(level: 'novice', irreversible: true, refuseAllowed: true)
            .refuseAllowed,
        true,
      );
      expect(
        eval(level: 'novice', irreversible: false, refuseAllowed: true)
            .refuseAllowed,
        false,
      );
    });

    test('注入两行：能力档位行 + 命中硬安全时的「必须提示」行', () {
      final result = eval(level: 'practitioner', text: '每次 9 g');
      expect(
        renderCompetenceLine(
          domain: '中医',
          level: result.level,
          tier: result.tier,
        ),
        '能力档位：中医 按 熟手 对待（提示）',
      );
      expect(renderHardSafetyLine(result).startsWith('硬安全（必须提示'), true);
      expect(renderHardSafetyLine(eval(level: 'expert', text: '每次 5 g')), '');
    });

    test('术语密度启发式：只按词表命中比例估，无词表为 0', () {
      expect(estimateTermDensity('风寒感冒可以桂枝汤', const <String>[]), 0);
      final density = estimateTermDensity(
        '风寒感冒可以桂枝汤',
        <String>['风寒', '桂枝', '感冒'],
      );
      expect(density > 0, true);
      expect(density <= 1, true);
    });
  });

  group('存储 / 日志 / 集成', () {
    test('noteSignal 累积计数并持久化（新 store 实例仍读得到）', () async {
      await store.noteSignal('produce', count: 3);
      await store.noteSignal('confirm', count: 2);
      final explained = await store.get('general');
      expect(explained.counters.produce, 3);
      expect(explained.counters.confirm, 2);
      expect(explained.evidence > 0, true);
      expect(explained.hasRecord, true);
      // 换一个 store 实例（每次 getter 都是新实例）→ 计数仍在。
      final again = await CompetenceStore(db).get('general');
      expect(again.evidence, explained.evidence);
      expect(again.counters.produce, 3);
    });

    test('reject 信号单次即扣、fallback 也扣；声明改档可 auto 回退', () async {
      await store.noteSignal('produce', count: 20);
      final before = await store.get();
      expect(before.evidence > 0, true);
      await store.noteSignal('reject');
      final after = await store.get();
      expect(after.evidence < before.evidence, true);
      expect(after.evidence, 0, reason: '单次纠正 −0.40 已把 E 压到下限');
      await store.noteSignal('fallback');
      expect((await store.get()).evidence, 0, reason: '已在 0 下限，不再变负');

      final declared = await store.setDeclaredLevel('general', 'expert');
      expect(declared.level, 'expert');
      expect(declared.declared, 'expert');
      final auto = await store.setDeclaredLevel('general', 'auto');
      expect(auto.declared, isNull);
      expect(auto.level, auto.evidenceLevel);
    });

    test('护栏评估每次落一行日志（action/tier/hardChecks 可回放）', () async {
      final result = await service.evaluateGuardrailForText(
        text: '每次 9 g',
        rules: const <String>['剂量上限 6 g'],
        sessionId: 's1',
        turn: 3,
      );
      expect(result.requiresConfirm, true);
      final logs = await store.guardrailLog();
      expect(logs.length, 1);
      expect(logs.single.sessionId, 's1');
      expect(logs.single.turn, 3);
      expect(logs.single.action, 'confirm');
      expect(logs.single.hardChecks.single.kind, 'dose-max');
      // 第二条：无硬检查且专家跟随 → action=answer。
      await service.setCompetenceLevel('general', 'expert');
      await service.evaluateGuardrailForText(
        text: '多喝水',
        rules: const <String>['剂量上限 6 g'],
      );
      final logs2 = await store.guardrailLog();
      expect(logs2.length, 2);
      expect(logs2.first.action, 'answer');
      expect(logs2.first.hardChecks, isEmpty);
    });

    test('注入含能力档位行 + 硬安全检查结果；预算极紧时仍保留', () async {
      await db.into(db.userProfiles).insertOnConflictUpdate(
            UserProfilesCompanion.insert(
              field: 'allergy',
              value: const Value('青霉素'),
              safety: const Value(1),
              pinned: const Value(1),
              shareable: const Value(1),
            ),
          );
      final injection = await service.buildInjection(
        config: const BrainConfig(),
        characterId: 'c1',
        sessionId: 's1',
        currentInput: '可以用青霉素吗',
        competenceRules: const <String>['剂量上限 6 g'],
        characterName: '小林',
      );
      expect(injection.text.contains('能力档位：general 按 新手 对待（说明）'), true);
      expect(injection.text.contains('硬安全（必须提示'), true);
      expect(injection.text.contains('青霉素'), true);
      expect(injection.competenceExplain, isNotNull);
      expect(injection.competenceExplain!['requiresConfirm'], true);

      // 声明专家后：档位行变「跟随」，但硬安全行仍在（档位不豁免）。
      await service.setCompetenceLevel('general', 'expert');
      final expert = await service.buildInjection(
        config: const BrainConfig(),
        characterId: 'c1',
        sessionId: 's1',
        currentInput: '可以用青霉素吗',
        competenceRules: const <String>['剂量上限 6 g'],
        characterName: '小林',
      );
      expect(expert.text.contains('能力档位：general 按 专家 对待（跟随）'), true);
      expect(expert.text.contains('硬安全（必须提示'), true);
    });

    test('能力档案是用户级的：按角色清空不动它，全量清空连日志一起清', () async {
      await store.noteSignal('produce', count: 2);
      await service.evaluateGuardrailForText(text: '多喝水');
      await BrainStore(db).clearAll(characterId: 'c1');
      expect((await store.get()).hasRecord, true, reason: '切角色不改能力档案');
      expect((await store.guardrailLog()).length, 1);
      await BrainStore(db).clearAll();
      expect((await store.get()).hasRecord, false);
      expect(await store.guardrailLog(), isEmpty);
    });

    test('schema 10：两张新表存在，user_competence 不含 character_id（用户级）', () async {
      expect(db.schemaVersion, 10);
      final competenceCols = <String>[
        for (final row
            in await db.customSelect('PRAGMA table_info(user_competence)').get())
          row.read<String>('name'),
      ];
      expect(competenceCols, contains('domain'));
      expect(competenceCols, contains('declared'));
      expect(competenceCols, contains('evidence'));
      expect(competenceCols, contains('level'));
      expect(competenceCols, isNot(contains('character_id')));
      final logCols = <String>[
        for (final row
            in await db.customSelect('PRAGMA table_info(guardrail_log)').get())
          row.read<String>('name'),
      ];
      expect(logCols, containsAll(<String>[
        'id',
        'session_id',
        'turn',
        'domain',
        'tier',
        'level',
        'hard_checks',
        'action',
        'at',
      ]));
      // 计数器 JSON 能持久化并容错解析。
      expect(
        EvidenceState.fromJson('{"produce":2,"term":0.5}').produce,
        2,
      );
      expect(EvidenceState.fromJson('not-json').produce, 0);
    });
  });
}
