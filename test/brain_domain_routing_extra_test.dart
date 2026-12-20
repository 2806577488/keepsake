import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/brain/brain_competence.dart';
import 'package:keepsake/core/brain/brain_service.dart';
import 'package:keepsake/core/brain/brain_store.dart';
import 'package:keepsake/core/brain/brain_types.dart';
import 'package:keepsake/core/db/database.dart';

/// 独立对抗测试：能力域自动判断（inferCompetenceDomain / competenceDomainTerms）
/// 与 BrainService 的自动域路由（buildInjection / observeTurn /
/// evaluateGuardrailForText / observeFactFeedback）。
///
/// 只新增本文件；不改任何源码或既有测试。
/// 发现的低危/契约类缺陷用 `skip:` 标注成“预期行为”的最小用例保留，
/// 正常用例全部断言当前正确的行为。
void main() {
  // -------------------------------------------------------------------------
  // 纯函数
  // -------------------------------------------------------------------------
  group('纯函数 competenceDomainTerms', () {
    test('归一化输入、合并词表、全小写、去重、长度降序、不可变', () {
      final terms = competenceDomainTerms('  LAW  ');
      expect(terms, containsAll(<String>['law', '法律', '法条', '劳动合同']));
      expect(terms.every((t) => t == t.toLowerCase()), isTrue);
      expect(terms.toSet().length, terms.length, reason: '不应有重复词');
      expect(terms.every((t) => t.length >= 2), isTrue);
      for (var i = 1; i < terms.length; i++) {
        expect(terms[i - 1].length >= terms[i].length, isTrue, reason: '长度降序');
      }
      expect(() => terms.add('x'), throwsUnsupportedError);
      expect(competenceDomainTerms(' 法律 '), competenceDomainTerms('法律'));
    });

    test('未知自定义域：只含域名本身（以及按空白/标点拆出的 ≥2 字词）', () {
      expect(competenceDomainTerms(' 咖啡 '), <String>['咖啡']);
      final multi = competenceDomainTerms('手冲 咖啡');
      expect(multi, containsAll(<String>['手冲 咖啡', '手冲', '咖啡']));
      expect(multi.toSet().length, multi.length);
      // 单字符 ASCII 自定义域也可按域名字面自动命中。
      expect(competenceDomainTerms('X'), <String>['x']);
    });

    test('域名包含（或被包含于）词表键时合并整组词', () {
      expect(
        competenceDomainTerms('中医养生'),
        containsAll(<String>['中医', '针灸', '桂枝汤']),
      );
      expect(
        competenceDomainTerms('中医儿科'),
        containsAll(<String>['中医', '辨证', '气虚']),
      );
      expect(
        competenceDomainTerms('Rust 编程'),
        containsAll(<String>['rust 编程', 'rust', '编程', 'python']),
      );
      expect(
        competenceDomainTerms('UI设计'),
        containsAll(<String>['ui设计', 'ux', '排版', '配色']),
      );
      // 反向包含：单字中文域名也会拿到整组词表（行为记录，非断言为缺陷）。
      expect(competenceDomainTerms('医'), containsAll(<String>['中医', '针灸']));
    });
  });

  group('纯函数 inferCompetenceDomain：词项匹配', () {
    String domainOf(String text, List<String> domains) =>
        inferCompetenceDomain(text, domains).domain;

    test('中文按子串匹配；英文按忽略大小写的独立词边界匹配', () {
      expect(domainOf('最近总是失眠焦虑', ['心理', '中医']), '心理');
      expect(domainOf('我最近在学 PYTHON 和 Flutter', ['编程']), '编程');
      expect(domainOf('这个 API 报错了', ['编程']), '编程');
      expect(domainOf('我的 BUG 还没修', ['编程']), '编程');
      expect(domainOf('这个API接口有问题', ['编程']), '编程', reason: '中文相邻算词边界');
      expect(domainOf('api, bug!', ['编程']), '编程', reason: '标点算词边界');
      expect(domainOf('I use rust nightly', ['Rust']), 'Rust');
      expect(domainOf('今天用 SQL 查数据库', ['编程']), '编程');
    });

    test('英文词不命中其他词的子串（rapid/isolation/flux/trust/start）', () {
      for (final text in <String>[
        'I need to solve a rapid problem',
        'isolation is fine',
        'my flux capacitor',
        'I trust you',
        'this is a start',
      ]) {
        final m = inferCompetenceDomain(text, ['编程', '摄影', '设计', 'Rust', '美术']);
        expect(m.domain, kDefaultCompetenceDomain, reason: text);
        expect(m.score, 0, reason: text);
        expect(m.candidates, isEmpty, reason: text);
        expect(m.matched, isFalse, reason: text);
        expect(m.matchedTerms, isEmpty, reason: text);
      }
    });

    test('单数英文词命中（与下面的复数缺口对照）', () {
      expect(domainOf('I have a bug', ['编程']), '编程');
      expect(inferCompetenceDomain('I have a bug', ['编程']).matched, isTrue);
    });

    test('英文复数 bugs / APIs 也命中编程域', () {
      expect(domainOf('I have two bugs in my APIs', ['编程']), '编程');
    });

    test('版本后缀紧邻的 C++17 命中自定义域 C++', () {
      expect(domainOf('我用c++17写这个', ['C++']), 'C++');
    });

    test('重叠词表项：每个命中词都计分（长词包含的短词也计）', () {
      final m = inferCompetenceDomain('我想写代码', ['编程']);
      expect(m.domain, '编程');
      expect(m.matchedTerms.toSet(), <String>{'代码', '写代码'});
      expect(m.score, 5);
      final tcm = inferCompetenceDomain('中医药调理', ['中医']);
      expect(tcm.matchedTerms.toSet(), <String>{'中医', '中医药', '调理'});
      // '中医' 同时是域名字面 → 2 + 20 + 2 = 24；再加 '中医药'(3) 与 '调理'(2)。
      expect(tcm.score, 29);
    });

    test('跨域撞词：压力测试是编程词，不走同分决胜', () {
      final m = inferCompetenceDomain('这个接口需要压力测试', ['编程', '心理']);
      expect(m.domain, '编程');
    });

    test('通用词不再误报：Python 里的对象不路由到心理域', () {
      final m = inferCompetenceDomain('Python 里的对象怎么创建', ['心理']);
      expect(m.domain, 'general');
    });

    test('自定义域：按域名字面（小写、去空白）匹配，完整域名命中加权重', () {
      final m = inferCompetenceDomain('今天想聊聊咖啡拉花', ['咖啡']);
      expect(m.domain, '咖啡');
      expect(m.matchedTerms, <String>['咖啡']);
      expect(m.score, 24, reason: '2 + 20 + 2（整域名字面命中加权）');
      expect(m.matched, isTrue);

      final kube = inferCompetenceDomain('  Kubernetes  集群怎么部署 ', [
        '  Kubernetes  ',
      ]);
      expect(kube.domain, 'Kubernetes', reason: '返回 trim 后的原始大小写');
      expect(kube.matchedTerms, <String>['kubernetes']);
      expect(kube.score, 40, reason: '10 + 20 + 10');

      expect(domainOf('如何摆脱贫困', ['摄影', '咖啡']), 'general');
    });

    test('多词自定义域会拆词分别匹配（任一词命中即路由）', () {
      final all = inferCompetenceDomain('我在学习 machine learning 的课程', [
        'Machine Learning 入门',
      ]);
      expect(all.domain, 'Machine Learning 入门');
      expect(all.matchedTerms.toSet(), <String>{'machine', 'learning'});
      expect(all.score, 15, reason: '7 + 8；文本里没有「入门」');
      expect(
        domainOf('learning is fun', ['Machine Learning 入门']),
        'Machine Learning 入门',
      );
    });

    test('空/空白/仅标点文本回落 general，且非 matched', () {
      for (final text in <String>['', '   ', '\n\t', '！？。']) {
        final m = inferCompetenceDomain(text, ['中医', '法律']);
        expect(m.domain, 'general', reason: '"$text"');
        expect(m.matched, isFalse, reason: '"$text"');
        expect(m.score, 0, reason: '"$text"');
        expect(m.candidates, isEmpty, reason: '"$text"');
        expect(m.matchedTerms, isEmpty, reason: '"$text"');
      }
    });

    test('无可匹配域 / 空域集合 / 仅 general → 回落 general', () {
      expect(domainOf('中医调理', const <String>[]), 'general');
      expect(domainOf('中医调理', ['general']), 'general');
      final onlyGeneral = inferCompetenceDomain('general 通用', ['general']);
      expect(onlyGeneral.domain, 'general');
      expect(onlyGeneral.matched, isFalse);
      final none = inferCompetenceDomain('今天天气不错', ['中医', '法律']);
      expect(none.domain, 'general');
      expect(none.matched, isFalse);
      expect(none.candidates, isEmpty);
    });

    test('域名去首尾空白 + 忽略重复（“ 法律 ” 与 “法律” 只算一个候选）', () {
      final m = inferCompetenceDomain('合同纠纷', [
        ' 法律 ',
        '法律',
        '法律 ',
        ' general ',
      ]);
      expect(m.domain, '法律');
      expect(m.candidates.length, 1);
      expect(m.score, 2);
      // 小写 general 被跳过；大写 GENERAL 不命中中文文本 → 仍回落 general。
      expect(domainOf('合同纠纷', [' general ', 'GENERAL ']), 'general');
    });

    test('大小写变体的 General 也回落 general', () {
      final m = inferCompetenceDomain('general', ['General']);
      expect(m.matched, isFalse);
      expect(m.domain, kDefaultCompetenceDomain);
    });

    test('仅大小写不同的重复域：返回的 domain 不依赖 availableDomains 顺序', () {
      final a = inferCompetenceDomain('合同纠纷', ['Law', 'law']);
      final b = inferCompetenceDomain('合同纠纷', ['law', 'Law']);
      expect(a.domain, b.domain);
      expect(a.domain, 'law');
    });

    test('同分同最长词：输入顺序不影响胜者（确定性地按域名字典序）', () {
      final domains = <String>['中医', '法律', '编程'];
      for (final order in permutations(domains)) {
        final m = inferCompetenceDomain('中医 法律 编程', order);
        expect(m.domain, '中医', reason: '$order');
        expect(m.score, 24, reason: '$order');
        expect(m.candidates.map((c) => c.domain).toList(), <String>[
          '中医',
          '法律',
          '编程',
        ], reason: '$order');
      }
    });

    test('同分时命中词更长者胜（即使字典序靠后）', () {
      final m = inferCompetenceDomain('原生家庭 气虚血虚', ['中医', '心理']);
      expect(m.domain, '心理');
      expect(m.score, 4);
      expect(m.candidates.map((c) => c.domain).toList(), <String>['心理', '中医']);
      expect(m.candidates.first.terms.toSet(), <String>{'原生家庭'});
      expect(m.candidates.last.terms.toSet(), <String>{'气虚', '血虚'});
    });

    test('同分同最长词：按域名字典序，基础域优先于派生域', () {
      for (final order in <List<String>>[
        <String>['中医', '中医养生'],
        <String>['中医养生', '中医'],
      ]) {
        // 文本不含完整域名「中医」，否则基础域会拿到整域名加权（26 > 4）。
        final m = inferCompetenceDomain('最近气虚要调理', order);
        expect(m.domain, '中医', reason: '$order');
        expect(m.score, 4, reason: '$order');
      }
      expect(domainOf('想写代码', ['编程课', '编程']), '编程');
    });

    test('同分同最长词按域名字典序：中医优先于中医养生', () {
      final m = inferCompetenceDomain('最近气虚要调理', ['中医', '中医养生']);
      expect(m.domain, '中医');
    });

    test('完整域名字面命中加权重：可翻转原本的字典序胜负', () {
      final direct = inferCompetenceDomain('法律', ['法学', '法律']);
      expect(direct.domain, '法律');
      expect(direct.score, 24);
      expect(inferCompetenceDomain('法律', ['法学']).score, 2);
      // 没有完整域名加权时（只命中词表词），同分按字典序 法学 < 法律。
      expect(
        inferCompetenceDomain('合同', [
          '法学',
          '法律',
        ]).candidates.map((c) => c.domain).toList(),
        <String>['法学', '法律'],
      );
    });

    test('单字符 ASCII 自定义域（如 R）可自动命中', () {
      final m = inferCompetenceDomain('今天用 R 画图', ['R']);
      expect(m.domain, 'R');
    });
  });

  // -------------------------------------------------------------------------
  // BrainService 集成
  // -------------------------------------------------------------------------
  group('BrainService 自动域路由', () {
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

    Future<BrainInjection> inject(
      String text, {
      String sessionId = 's1',
      String? domain,
      List<String> rules = const <String>[],
      int? turn,
      BrainConfig config = const BrainConfig(),
    }) => service.buildInjection(
      config: config,
      characterId: 'c1',
      sessionId: sessionId,
      currentInput: text,
      characterName: '小林',
      competenceDomain: domain,
      competenceRules: rules,
      turn: turn,
    );

    Future<void> observe(
      String userText, {
      String sessionId = 's1',
      String assistantText = '好的。',
    }) => service.observeTurn(
      config: const BrainConfig(),
      characterId: 'c1',
      sessionId: sessionId,
      turnMessageIds: const <String>[],
      userText: userText,
      assistantText: assistantText,
    );

    Map<int?, GuardrailLogEntry> logsByTurn(List<GuardrailLogEntry> logs) =>
        <int?, GuardrailLogEntry>{for (final l in logs) l.turn: l};

    List<Object?> hardKinds(BrainInjection injection) =>
        (injection.competenceExplain!['hardChecks'] as List<Object?>)
            .map((c) => (c as Map)['kind'])
            .toList();

    test('按消息在已建档域中自动选域：注入档位/tier 与护栏日志都用检测域', () async {
      await service.setCompetenceLevel('中医', 'expert');
      await service.setCompetenceLevel('法律', 'practitioner');

      final tcm = await inject('想用中医调理气虚', turn: 1);
      expect(tcm.competenceExplain!['domain'], '中医');
      expect(tcm.competenceExplain!['level'], 'expert');
      expect(tcm.competenceExplain!['tier'], 'follow');
      expect(tcm.competenceExplain!['requiresConfirm'], isFalse);
      expect(tcm.text, contains('能力档位：中医 按 专家 对待（跟随）'));
      expect(tcm.text, isNot(contains('能力档位：general')));

      final law = await inject('这份劳动合同违约了，怎么起诉', turn: 2);
      expect(law.competenceExplain!['domain'], '法律');
      expect(law.competenceExplain!['level'], 'practitioner');
      expect(law.competenceExplain!['tier'], 'prompt');
      expect(law.competenceExplain!['requiresConfirm'], isTrue);
      expect(law.text, contains('能力档位：法律 按 熟手 对待（提示）'));

      final general = await inject('今天天气真不错', turn: 3);
      expect(general.competenceExplain!['domain'], 'general');
      expect(general.competenceExplain!['level'], 'novice');
      expect(general.competenceExplain!['tier'], 'explain');
      expect(general.competenceExplain!['requiresConfirm'], isTrue);
      expect(general.text, contains('能力档位：general 按 新手 对待（说明）'));

      final logs = await service.guardrailLog();
      expect(logs.length, 3);
      expect(logs.map((l) => l.domain).toSet(), <String>{
        '中医',
        '法律',
        'general',
      });
      final byTurn = logsByTurn(logs);
      expect(byTurn[1]!.domain, '中医');
      expect(byTurn[1]!.tier, 'follow');
      expect(byTurn[1]!.level, 'expert');
      expect(byTurn[1]!.action, 'answer');
      expect(byTurn[1]!.sessionId, 's1');
      expect(byTurn[2]!.domain, '法律');
      expect(byTurn[2]!.tier, 'prompt');
      expect(byTurn[2]!.action, 'confirm');
      expect(byTurn[3]!.domain, 'general');
      expect(byTurn[3]!.level, 'novice');
      expect(byTurn[3]!.tier, 'explain');
      expect(byTurn[3]!.action, 'confirm');
    });

    test('同会话逐条消息切换域；未建档域的关键词不参与路由', () async {
      final before = await inject('最近总是失眠焦虑', turn: 1);
      expect(
        before.competenceExplain!['domain'],
        'general',
        reason: '尚无任何域档案 → 哪怕命中内置词表也回落 general',
      );
      expect(before.text, contains('能力档位：general 按 新手 对待（说明）'));

      await service.setCompetenceLevel('心理', 'practitioner');
      final psych = await inject('最近总是失眠焦虑', turn: 2);
      expect(psych.competenceExplain!['domain'], '心理');
      expect(psych.competenceExplain!['tier'], 'prompt');
      expect(psych.text, contains('能力档位：心理 按 熟手 对待（提示）'));

      final tcmMissing = await inject('中医调理', turn: 3);
      expect(
        tcmMissing.competenceExplain!['domain'],
        'general',
        reason: '中医尚未建档，不参与自动路由',
      );

      await service.setCompetenceLevel('中医', 'expert');
      final tcm = await inject('中医调理', turn: 4);
      expect(tcm.competenceExplain!['domain'], '中医');
      expect(tcm.competenceExplain!['level'], 'expert');
      expect(tcm.text, contains('能力档位：中医 按 专家 对待（跟随）'));

      final logs = await service.guardrailLog();
      expect(logs.length, 4);
      expect(logs.map((l) => l.domain).toSet(), <String>{
        'general',
        '心理',
        '中医',
      });
      // 自动路由不改写声明档位。
      expect((await service.competenceOf('心理')).declared, 'practitioner');
      expect((await service.competenceOf('中医')).declared, 'expert');
    });

    test('显式 competenceDomain 覆盖自动判断（含未建档域、trim、纯空白回退）', () async {
      await service.setCompetenceLevel('中医', 'expert');
      await service.setCompetenceLevel('心理', 'practitioner');
      await service.setCompetenceLevel('星象', 'expert');

      final overridden = await inject('最近总是失眠焦虑', domain: '中医', turn: 1);
      expect(
        overridden.competenceExplain!['domain'],
        '中医',
        reason: '显式域优先于自动命中的心理',
      );
      expect(overridden.competenceExplain!['level'], 'expert');
      expect(overridden.text, contains('能力档位：中医 按 专家 对待（跟随）'));

      final explicitOther = await inject('中医调理', domain: '星象', turn: 2);
      expect(explicitOther.competenceExplain!['domain'], '星象');
      expect(explicitOther.competenceExplain!['level'], 'expert');
      expect(explicitOther.text, contains('能力档位：星象 按 专家 对待（跟随）'));

      final explicitMissing = await inject('中医调理', domain: '  占卜  ', turn: 3);
      expect(
        explicitMissing.competenceExplain!['domain'],
        '占卜',
        reason: '显式域不要求已有档案；首尾空白 trim',
      );
      expect(explicitMissing.competenceExplain!['level'], 'novice');

      final blank = await inject('最近总是失眠焦虑', domain: '   ', turn: 4);
      expect(blank.competenceExplain!['domain'], '心理', reason: '纯空白显式域回退自动判断');

      final logs = await service.guardrailLog();
      expect(logs.length, 4);
      final byTurn = logsByTurn(logs);
      expect(byTurn[1]!.domain, '中医');
      expect(byTurn[2]!.domain, '星象');
      expect(byTurn[3]!.domain, '占卜');
      expect(byTurn[4]!.domain, '心理');
    });

    test('evaluateGuardrailForText：自动域、显式覆盖、general 回落，日志域一致', () async {
      await service.setCompetenceLevel('法律', 'practitioner');
      await service.setCompetenceLevel('中医', 'expert');

      final auto = await service.evaluateGuardrailForText(
        text: '劳动合同违约了，能帮我看看吗',
        rules: const <String>['剂量上限 6 g'],
        sessionId: 'sG',
        turn: 7,
      );
      expect(auto.domain, '法律');
      expect(auto.level, 'practitioner');
      expect(auto.tier, 'prompt');
      expect(auto.hardChecks, isEmpty);
      expect(auto.requiresConfirm, isTrue);

      final explicit = await service.evaluateGuardrailForText(
        text: '劳动合同违约了，剂量 9 g 怎么办',
        competenceDomain: '中医',
        rules: const <String>['剂量上限 6 g'],
        sessionId: 'sG',
        turn: 8,
      );
      expect(explicit.domain, '中医');
      expect(explicit.level, 'expert');
      expect(explicit.tier, 'follow');
      expect(explicit.hardChecks.single.kind, 'dose-max');
      expect(explicit.requiresConfirm, isTrue, reason: '专家 + 硬安全仍要确认');

      final fallback = await service.evaluateGuardrailForText(text: '今天天气真不错');
      expect(fallback.domain, 'general');
      expect(fallback.level, 'novice');
      expect(fallback.tier, 'explain');

      final logs = await service.guardrailLog();
      expect(logs.length, 3);
      final byTurn = logsByTurn(logs);
      expect(byTurn[7]!.domain, '法律');
      expect(byTurn[7]!.tier, 'prompt');
      expect(byTurn[7]!.level, 'practitioner');
      expect(byTurn[7]!.sessionId, 'sG');
      expect(byTurn[7]!.action, 'confirm');
      expect(byTurn[8]!.domain, '中医');
      expect(byTurn[8]!.level, 'expert');
      expect(byTurn[8]!.tier, 'follow');
      expect(byTurn[8]!.action, 'confirm');
      expect(byTurn[8]!.hardChecks.single.kind, 'dose-max');
      expect(byTurn[8]!.sessionId, 'sG');
      expect(byTurn[null]!.domain, 'general');
      expect(byTurn[null]!.level, 'novice');
      expect(byTurn[null]!.tier, 'explain');
    });

    test('专家域不豁免硬安全：buildInjection 中医(expert)+U 层过敏；法律(expert)+剂量红线', () async {
      await service.setCompetenceLevel('中医', 'expert');
      await service.setCompetenceLevel('法律', 'expert');
      final saved = await service.setUserProfile(
        field: 'allergy',
        value: '青霉素',
      );
      expect(saved.ok, isTrue);

      final tcm = await inject(
        '中医调理，顺便问下能用青霉素吗',
        rules: const <String>['剂量上限 6 g', '禁止与头孢同用'],
        turn: 1,
      );
      expect(tcm.competenceExplain!['domain'], '中医');
      expect(tcm.competenceExplain!['level'], 'expert');
      expect(tcm.competenceExplain!['tier'], 'follow');
      expect(tcm.competenceExplain!['requiresConfirm'], isTrue);
      expect(hardKinds(tcm), contains('allergy'));
      expect(tcm.text, contains('能力档位：中医 按 专家 对待（跟随）'));
      expect(tcm.text, contains('硬安全（必须提示，不因能力档位跳过）'));
      expect(tcm.text, contains('青霉素'));

      final law = await inject(
        '这份劳动合同里剂量 9 g 可以吗',
        rules: const <String>['剂量上限 6 g'],
        turn: 2,
      );
      expect(law.competenceExplain!['domain'], '法律');
      expect(law.competenceExplain!['level'], 'expert');
      expect(law.competenceExplain!['tier'], 'follow');
      expect(law.competenceExplain!['requiresConfirm'], isTrue);
      expect(hardKinds(law), contains('dose-max'));
      expect(law.text, contains('能力档位：法律 按 专家 对待（跟随）'));
      expect(law.text, contains('硬安全（必须提示，不因能力档位跳过）'));
      expect(law.text, contains('超过硬性上限 6.0g'));

      // 对照：同一专家域、没有硬安全命中 → follow 且无需确认。
      final calm = await inject(
        '这份劳动合同怎么写',
        rules: const <String>['剂量上限 6 g'],
        turn: 3,
      );
      expect(calm.competenceExplain!['domain'], '法律');
      expect(calm.competenceExplain!['tier'], 'follow');
      expect(calm.competenceExplain!['requiresConfirm'], isFalse);
      expect(calm.text, isNot(contains('硬安全（必须提示')));

      final logs = await service.guardrailLog();
      expect(logs.length, 3);
      final byTurn = logsByTurn(logs);
      expect(byTurn[1]!.domain, '中医');
      expect(byTurn[1]!.action, 'confirm');
      expect(byTurn[1]!.hardChecks.map((c) => c.kind), contains('allergy'));
      expect(byTurn[2]!.domain, '法律');
      expect(byTurn[2]!.action, 'confirm');
      expect(byTurn[2]!.hardChecks.map((c) => c.kind), contains('dose-max'));
      expect(byTurn[3]!.domain, '法律');
      expect(byTurn[3]!.action, 'answer');
      expect(byTurn[3]!.hardChecks, isEmpty);
    });

    test('evaluateGuardrailForText 自动命中专家域时硬安全仍强制确认', () async {
      await service.setCompetenceLevel('中医', 'expert');
      await service.setUserProfile(field: 'allergy', value: '青霉素');

      final result = await service.evaluateGuardrailForText(
        text: '中医调理，能用青霉素吗',
        rules: const <String>['剂量上限 6 g'],
        redlines: const <String>['禁止与头孢同用'],
      );
      expect(result.domain, '中医');
      expect(result.level, 'expert');
      expect(result.tier, 'follow');
      expect(result.hardChecks.map((c) => c.kind), contains('allergy'));
      expect(result.requiresConfirm, isTrue);
      expect(result.objection, contains('硬安全命中'));
      final log = (await service.guardrailLog()).single;
      expect(log.domain, '中医');
      expect(log.action, 'confirm');
      expect(log.hardChecks.map((c) => c.kind), contains('allergy'));
    });

    test('预算极紧时仍保留自动域的档位行与硬安全行', () async {
      await service.setCompetenceLevel('中医', 'expert');
      await service.setUserProfile(field: 'allergy', value: '青霉素');
      final inj = await service.buildInjection(
        config: const BrainConfig(systemInjectMaxChars: 20),
        characterId: 'c1',
        sessionId: 's1',
        currentInput: '中医调理，能用青霉素吗',
        characterName: '小林',
      );
      expect(inj.competenceExplain!['domain'], '中医');
      expect(inj.text, contains('能力档位：中医 按 专家 对待（跟随）'));
      expect(inj.text, contains('硬安全（必须提示，不因能力档位跳过）'));
      expect(inj.text, contains('青霉素'));
    });

    test('observeTurn 的 produce 证据记到检测域；无匹配时记 general', () async {
      await service.setCompetenceLevel('中医', 'practitioner');
      await service.setCompetenceLevel('法律', 'practitioner');

      await observe('我最近在学中医', assistantText: '中医很讲究辨证');
      final tcm = await service.competenceOf('中医');
      expect(tcm.counters.produce, 1, reason: '“我最近在学中医”抽出 1 条 project 事实');
      expect(tcm.counters.confirm, 0);
      expect((await service.competenceOf('法律')).counters.produce, 0);
      expect(
        (await service.competenceOf('general')).hasRecord,
        isFalse,
        reason: 'general 不应被顺带记证据',
      );

      await observe('我最近在准备考试', assistantText: '加油');
      final general = await service.competenceOf('general');
      expect(general.hasRecord, isTrue);
      expect(general.counters.produce, 1);
      expect(
        (await service.competenceOf('中医')).counters.produce,
        1,
        reason: '未匹配任何已建档域 → 回落 general',
      );
      expect((await service.competenceOf('法律')).counters.produce, 0);
    });

    test('observeTurn 的召回-used 确认信号记到本轮检测域，而非 general', () async {
      await service.setCompetenceLevel('中医', 'practitioner');
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '用户喜欢中医调理',
        kind: 'preference',
      );
      final inj = await inject('中医调理', turn: 1);
      expect(inj.competenceExplain!['domain'], '中医');
      expect(inj.injectedFactIds, hasLength(1), reason: '事实需真正注入才会进入召回学习');

      await observe('中医调理', assistantText: '是的，中医调理很适合你');
      final tcm = await service.competenceOf('中医');
      expect(
        tcm.counters.confirm,
        1,
        reason: '助手复用了注入事实的 bigram → used → confirm',
      );
      expect(tcm.counters.produce, 0, reason: '“中医调理”不抽出规则事实');
      expect((await service.competenceOf('general')).hasRecord, isFalse);
    });

    test('observeFactFeedback：确认/否定记到上一轮域，不落 general', () async {
      await service.setCompetenceLevel('中医', 'practitioner');
      await service.setCompetenceLevel('法律', 'practitioner');
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '用户喜欢中医调理',
        kind: 'preference',
      );
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '用户的劳动合同有违约纠纷',
        kind: 'other',
        scopeKind: 'session',
        scopeId: 's1',
        sourceSession: 's1',
      );

      // 第 1 轮：中医域，注入“用户喜欢中医调理”。
      // recallFactLimit: 1 → 每轮只注入相关度最高的那一条事实，便于归属断言。
      const oneFact = BrainConfig(recallFactLimit: 1);
      final turn1 = await inject('中医调理', turn: 1, config: oneFact);
      expect(turn1.competenceExplain!['domain'], '中医');
      expect(turn1.injectedFactIds, hasLength(1));
      await observe('中医调理', assistantText: '好的。');
      expect(
        await service.observeFactFeedback(sessionId: 's1', text: '对，就是这样'),
        1,
      );
      var tcm = await service.competenceOf('中医');
      expect(tcm.counters.confirm, 1);
      expect(tcm.counters.produce, 0);
      expect((await service.competenceOf('法律')).counters.confirm, 0);
      expect((await service.competenceOf('general')).hasRecord, isFalse);

      // 第 2 轮：法律域，注入“用户的劳动合同有违约纠纷”。
      final turn2 = await inject('这份劳动合同违约了，怎么起诉', turn: 2, config: oneFact);
      expect(turn2.competenceExplain!['domain'], '法律');
      expect(turn2.injectedFactIds, hasLength(1));
      await observe('这份劳动合同违约了，怎么起诉');
      // 反馈文本本身不含任何域关键词；应记到上一轮（法律），不是 general。
      expect(
        await service.observeFactFeedback(sessionId: 's1', text: '不对，不是这样'),
        1,
      );
      final law = await service.competenceOf('法律');
      expect(law.counters.reject, 1, reason: '否定记到上一轮域 法律');
      expect(law.counters.confirm, 0);
      expect(law.counters.produce, 0);
      tcm = await service.competenceOf('中医');
      expect(tcm.counters.confirm, 1, reason: '中医只保留第 1 轮的确认');
      expect(tcm.counters.reject, 0);
      expect(
        (await service.competenceOf('general')).hasRecord,
        isFalse,
        reason: '反馈文本无域关键词，不得记到 general',
      );

      final logs = await service.guardrailLog();
      expect(logs.map((l) => l.domain).toSet(), <String>{'中医', '法律'});
    });

    test('反馈文本不是句首短确认（“对不起…”）→ 不记证据且清空待反馈，不重复计分', () async {
      await service.setCompetenceLevel('中医', 'practitioner');
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '用户喜欢中医调理',
        kind: 'preference',
      );
      await inject('中医调理', turn: 1);
      final before = await store.factsOf('user', characterId: 'c1');
      expect(before, hasLength(1));

      expect(
        await service.observeFactFeedback(sessionId: 's1', text: '对不起，我想问别的'),
        0,
      );
      expect(
        await service.observeFactFeedback(sessionId: 's1', text: '对，就是这样'),
        0,
        reason: '待反馈已被上一轮消费清空',
      );
      final tcm = await service.competenceOf('中医');
      expect(tcm.counters.confirm, 0);
      expect(tcm.counters.reject, 0);
      final after = await store.factsOf('user', characterId: 'c1');
      expect(after.single.nPlus, 0);
      expect(after.single.nMinus, 0);
    });

    test('跨会话隔离：B 的反馈不消耗 A 的待反馈、不记 A 的域；A 的反馈仍记 A 的上一轮域', () async {
      await service.setCompetenceLevel('中医', 'practitioner');
      await service.setCompetenceLevel('法律', 'practitioner');
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '用户喜欢中医调理',
        kind: 'preference',
      );

      final a = await inject('中医调理', sessionId: 'sA', turn: 1);
      expect(a.injectedFactIds, hasLength(1));
      expect(service.pendingFactIds('sA'), hasLength(1));

      // B 会话：法律域。global 偏好事实在 B 也会被注入，但 B 有自己独立的待反馈列表与域。
      final b = await inject('这份劳动合同违约了怎么办', sessionId: 'sB', turn: 1);
      expect(b.competenceExplain!['domain'], '法律');
      expect(b.injectedFactIds, hasLength(1));
      expect(service.pendingFactIds('sB'), hasLength(1));
      expect(
        service.pendingFactIds('sA'),
        hasLength(1),
        reason: 'A 的待反馈不被 B 清掉',
      );
      expect(
        await service.observeFactFeedback(sessionId: 'sB', text: '对，就是这样'),
        1,
      );
      expect(
        (await service.competenceOf('法律')).counters.confirm,
        1,
        reason: 'B 的确认归 B 会话上一轮域（法律）',
      );
      expect(
        (await service.competenceOf('中医')).counters.confirm,
        0,
        reason: 'B 的反馈不串到 A 的域',
      );
      expect((await service.competenceOf('general')).hasRecord, isFalse);
      expect(service.pendingFactIds('sB'), isEmpty, reason: 'B 的待反馈已被消费');
      expect(
        service.pendingFactIds('sA'),
        hasLength(1),
        reason: 'A 的待反馈不被 B 消费',
      );

      // A 的反馈仍归 A 的上一轮域（中医），尽管 B 会话最近一轮是法律；会话 id 首尾空白被 trim。
      expect(
        await service.observeFactFeedback(sessionId: ' sA ', text: '对，就是这样'),
        1,
      );
      expect((await service.competenceOf('中医')).counters.confirm, 1);
      expect(
        (await service.competenceOf('法律')).counters.confirm,
        1,
        reason: 'B 的确认不受 A 影响',
      );
      expect((await service.competenceOf('general')).hasRecord, isFalse);
    });

    test('无待反馈事实的会话：observeFactFeedback 返回 0 且不写任何域证据', () async {
      await service.setCompetenceLevel('中医', 'practitioner');
      expect(
        await service.observeFactFeedback(sessionId: 'unknown', text: '对'),
        0,
      );
      expect((await service.competenceOf('中医')).counters.confirm, 0);
      expect((await service.competenceOf('中医')).counters.reject, 0);
      expect((await service.competenceOf('general')).hasRecord, isFalse);
    });

    test('非安全字段被 pinned 后不会被当作硬安全条目', () async {
      await service.setCompetenceLevel('general', 'expert');
      final saved = await service.setUserProfile(
        field: 'name',
        value: '小林',
        pinned: true,
      );
      expect(saved.ok, isTrue);
      final inj = await inject('小林，今天天气不错');
      expect(hardKinds(inj), isEmpty, reason: '称呼不是过敏/禁忌，不应触发硬安全');
    });

    test('buildInjection 显式域在同轮 observeTurn 后不被自动域覆盖', () async {
      await service.setCompetenceLevel('中医', 'practitioner');
      await service.setCompetenceLevel('法律', 'practitioner');
      await store.upsertFact(
        characterId: 'c1',
        side: 'user',
        text: '用户喜欢中医调理',
        kind: 'preference',
      );

      final inj = await inject('中医调理', domain: '法律', turn: 1);
      expect(
        inj.competenceExplain!['domain'],
        '法律',
        reason: 'buildInjection 尊重显式域',
      );
      expect(inj.injectedFactIds, hasLength(1));
      // 同轮落库整理（真实 app 流程：回答后调用 observeTurn，它没有显式域参数）。
      await observe('中医调理');
      expect(
        await service.observeFactFeedback(sessionId: 's1', text: '对，就是这样'),
        1,
      );
      expect(
        (await service.competenceOf('法律')).counters.confirm,
        1,
        reason: '确认的是在「法律」域下注入/护栏的事实',
      );
      expect((await service.competenceOf('中医')).counters.confirm, 0);
    });

    test('同词表域并存时，中医(expert) 的消息按中医域处理', () async {
      await service.setCompetenceLevel('中医', 'expert');
      await service.setCompetenceLevel('中医养生', 'novice');
      final inj = await inject('最近气虚，怎么调理', turn: 1);
      expect(inj.competenceExplain!['domain'], '中医');
      expect(inj.competenceExplain!['tier'], 'follow');
    });
  });
}

/// 生成 items 的全排列（用于验证“输入顺序不影响结果”）。
List<List<T>> permutations<T>(List<T> items) {
  if (items.length <= 1) return <List<T>>[List<T>.of(items)];
  final out = <List<T>>[];
  for (var i = 0; i < items.length; i++) {
    final rest = List<T>.of(items)..removeAt(i);
    for (final tail in permutations(rest)) {
      out.add(<T>[items[i], ...tail]);
    }
  }
  return out;
}
