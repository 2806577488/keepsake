import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/brain/brain_competence.dart';
import 'package:keepsake/core/brain/brain_service.dart';
import 'package:keepsake/core/brain/brain_store.dart';
import 'package:keepsake/core/brain/brain_types.dart';
import 'package:keepsake/core/db/database.dart';

void main() {
  group('能力域自动判断（纯函数）', () {
    test('只在已有域中匹配；未命中或只有 general 时回落 general', () {
      final domains = <String>['general', '中医', '法律', '健身'];
      expect(inferCompetenceDomain('最近风寒感冒，想喝点中药调理', domains).domain, '中医');
      expect(inferCompetenceDomain('这份合同对方违约了，我想起诉', domains).domain, '法律');
      expect(inferCompetenceDomain('我想增肌，卧推和深蹲怎么安排组数', domains).domain, '健身');
      expect(inferCompetenceDomain('今天天气不错，随便聊聊', domains).domain, 'general');
      expect(inferCompetenceDomain('中医', <String>[]).domain, 'general');
      expect(
        inferCompetenceDomain('中医', <String>['general']).domain,
        'general',
      );
      expect(inferCompetenceDomain('', domains).domain, 'general');
      expect(inferCompetenceDomain('   ', domains).domain, 'general');
    });

    test('没有声明的域不会被自动带出来', () {
      expect(
        inferCompetenceDomain('最近风寒感冒，想喝点中药调理', <String>[
          'general',
          '法律',
        ]).domain,
        'general',
      );
    });

    test('自定义域名字面命中；英文按词边界，不命中 trust 里的 rust', () {
      expect(
        inferCompetenceDomain('我的月季叶子发黄，园艺怎么处理', <String>['园艺']).domain,
        '园艺',
      );
      const domains = <String>['Rust'];
      expect(
        inferCompetenceDomain('rust borrow checker 报错了', domains).domain,
        'Rust',
      );
      expect(
        inferCompetenceDomain('I trust this plan', domains).domain,
        'general',
      );
      expect(
        inferCompetenceDomain('我们聊聊 trust 和rustacean', domains).domain,
        'general',
      );
    });

    test('大小写、重复域、组合域名（中医养生）与候选可解释信息', () {
      final match = inferCompetenceDomain('中医养生：风寒感冒怎么用中药调理', <String>[
        'general',
        '中医养生',
        '法律',
        '中医养生',
      ]);
      expect(match.domain, '中医养生');
      expect(match.matched, true);
      expect(match.matchedTerms, containsAll(<String>['中医养生', '中药']));
      expect(match.score > 0, true);
      expect(match.candidates.first.domain, '中医养生');
      expect(
        inferCompetenceDomain('一般问题', <String>['中医', '法律']).candidates,
        isEmpty,
      );
    });

    test('多个域都命中时语义词更多/更明确者优先，顺序不影响结果', () {
      const text = '中医说气血不足，健身教练又让我做深蹲，我该听谁的？';
      final a = inferCompetenceDomain(text, <String>['健身', '中医']);
      final b = inferCompetenceDomain(text, <String>['中医', '健身']);
      expect(a.domain, b.domain);
      expect(a.score, b.score);
    });

    test('域名自身词表：常见域有内置关键词；general 无自动匹配词', () {
      expect(competenceDomainTerms('中医'), contains('中药'));
      expect(competenceDomainTerms('中医养生'), contains('穴位'));
      expect(competenceDomainTerms('Programmer'), contains('programmer'));
      expect(competenceDomainTerms('中医养生'), isNot(contains('general')));
      expect(competenceDomainTerms('general'), <String>['general']);
    });
  });

  group('BrainService 自动按消息切换能力域', () {
    late AppDatabase db;
    late BrainService service;
    late CompetenceStore competence;

    setUp(() async {
      db = AppDatabase.memory();
      service = BrainService(db);
      competence = CompetenceStore(db);
      await db.createCharacter(name: '小林', id: 'c1');
      await service.setCompetenceLevel('general', 'practitioner');
      await service.setCompetenceLevel('中医', 'expert');
      await service.setCompetenceLevel('法律', 'novice');
    });

    tearDown(() async {
      await db.close();
    });

    test('同一会话不同消息使用不同域；不命中回落 general；每条护栏日志记录所选域', () async {
      Future<BrainInjection> inject(String text) => service.buildInjection(
        config: const BrainConfig(),
        characterId: 'c1',
        sessionId: 's1',
        currentInput: text,
        characterName: '小林',
      );

      final tcm = await inject('最近风寒感冒，想看看中药方剂调理');
      expect(tcm.text, contains('能力档位：中医 按 专家 对待（跟随）'));
      expect(tcm.text, isNot(contains('能力档位：general')));

      final law = await inject('这份合同对方违约了，我想起诉，需要找律师吗');
      expect(law.text, contains('能力档位：法律 按 新手 对待（说明）'));
      expect(law.text, isNot(contains('能力档位：中医')));

      final general = await inject('今天天气不错，随便聊聊');
      expect(general.text, contains('能力档位：general 按 熟手 对待（提示）'));

      final logs = await competence.guardrailLog();
      expect(
        logs.map((item) => '${item.domain}/${item.level}').toList(),
        <String>['general/practitioner', '法律/novice', '中医/expert'],
      );
    });

    test('显式指定域仍优先于自动判断', () async {
      final injection = await service.buildInjection(
        config: const BrainConfig(),
        characterId: 'c1',
        sessionId: 's1',
        currentInput: '最近风寒感冒，想看看中药方剂',
        competenceDomain: '法律',
        characterName: '小林',
      );
      expect(injection.text, contains('能力档位：法律 按 新手 对待（说明）'));
    });

    test('自动命中专家域也不豁免硬安全（过敏仍必须提示）', () async {
      await db
          .into(db.userProfiles)
          .insertOnConflictUpdate(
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
        currentInput: '中医能开青霉素吗',
        competenceRules: const <String>['剂量上限 6 g'],
        characterName: '小林',
      );
      expect(injection.text, contains('能力档位：中医 按 专家 对待（跟随）'));
      expect(injection.text, contains('硬安全（必须提示'));
      expect(injection.text, contains('青霉素'));
      expect(injection.competenceExplain!['requiresConfirm'], true);
    });

    test('证据按自动判断的域累积：observeTurn 的 produce 落到中医而不是 general', () async {
      await service.observeTurn(
        config: const BrainConfig(),
        characterId: 'c1',
        sessionId: 's1',
        turnMessageIds: const <String>[],
        userText: '我最近在准备中医考试',
        assistantText: '好的，祝你顺利。',
      );
      final tcm = await competence.get('中医');
      final general = await competence.get('general');
      expect(tcm.counters.produce > 0, true);
      expect(general.counters.produce, 0);
      expect(tcm.evidence > 0, true);
    });

    test('确认/否定归因到上一轮自动判断的域', () async {
      await BrainStore(db).upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '用户有风寒感冒的中医调理经验',
        kind: 'event',
        weight: 0.6,
      );
      final injection = await service.buildInjection(
        config: const BrainConfig(),
        characterId: 'c1',
        sessionId: 's1',
        currentInput: '中医调理风寒感冒有什么经验',
        characterName: '小林',
      );
      expect(injection.injectedFactIds, isNotEmpty);
      expect(service.pendingFactIds('s1'), isNotEmpty);

      final applied = await service.observeFactFeedback(
        sessionId: 's1',
        text: '对，就是这样',
      );
      expect(applied > 0, true);
      final tcm = await competence.get('中医');
      final general = await competence.get('general');
      expect(tcm.counters.confirm > 0, true);
      expect(general.counters.confirm, 0);
    });
  });
}
