import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/story/story_voice.dart';
import 'package:keepsake/core/story/story_voice_fixture.dart';

/// 文游声音层单测（对应 `voice.js` 的 15 项自测 + 内置 5×3 小齿夹具）。
void main() {
  const String characterId = 'char-moon';

  WenyouBelief? belief({
    String statement = '石头往下滚，是它想回到地面',
    String anchor = '山坡',
    double confidence = 0.7,
    String? id = 'b-1',
    bool narrative = true,
    String topic = '山坡',
  }) => createBelief(
    characterId: characterId,
    statement: statement,
    anchor: anchor,
    confidence: confidence,
    topic: topic,
    id: id,
    narrative: narrative,
    createdAt: '2026-12-09T12:00:00.000Z',
  );

  group('createBelief', () {
    test('合法输入字段齐全、supersededBy 为空', () {
      final WenyouBelief? item = belief();
      expect(item, isNotNull);
      expect(item!.id, 'b-1');
      expect(item.characterId, characterId);
      expect(item.supersededBy, isNull);
      expect(item.isSuperseded, false);
      expect(item.narrative, true);
      expect(item.confidence, 0.7);
      expect(item.anchor, '山坡');
      expect(item.createdAt.toIso8601String(), '2026-12-09T12:00:00.000Z');
    });

    test('confidence 必须是 0..1 的数字', () {
      expect(belief(confidence: 0)!.confidence, 0);
      expect(belief(confidence: 1)!.confidence, 1);
      expect(belief(confidence: -0.1), isNull);
      expect(belief(confidence: 1.1), isNull);
      expect(
        createBelief(
          characterId: characterId,
          statement: 'x',
          anchor: 'y',
          confidence: double.nan,
        ),
        isNull,
      );
    });

    test('anchor / statement / characterId 必填、超长拒绝', () {
      expect(belief(anchor: '  '), isNull);
      expect(belief(statement: '  '), isNull);
      expect(
        createBelief(
          characterId: ' ',
          statement: 'x',
          anchor: 'y',
          confidence: 0.5,
        ),
        isNull,
      );
      expect(
        belief(anchor: '甲' * (kBeliefAnchorMaxChars + 1)),
        isNull,
      );
      expect(
        belief(statement: '甲' * (kBeliefStatementMaxChars + 1)),
        isNull,
      );
    });

    test('narrative 归一为布尔；topic 截断 60 字', () {
      expect(belief(narrative: true)!.narrative, true);
      expect(belief(narrative: false)!.narrative, false);
      final WenyouBelief? longTopic = belief(topic: '甲' * 80);
      expect(longTopic!.topic.length, 60);
    });

    test('toJson/fromJson 往返（含 supersededBy）', () {
      final WenyouBelief? item = supersedeBelief(belief(), 'b-2');
      final WenyouBelief? restored = WenyouBelief.fromJson(item!.toJson());
      expect(restored, isNotNull);
      expect(restored!.id, 'b-1');
      expect(restored.supersededBy, 'b-2');
      expect(restored.statement, item.statement);
      expect(WenyouBelief.fromJson(<String, Object?>{'id': 'x'}), isNull);
      expect(WenyouBelief.fromJson(null), isNull);
    });
  });

  group('supersede / chain', () {
    test('supersede 返回副本、旧行不变', () {
      final WenyouBelief? old = belief();
      final WenyouBelief? next = supersedeBelief(old, 'b-2');
      expect(next!.supersededBy, 'b-2');
      expect(old!.supersededBy, isNull);
      expect(isWenyouBeliefSuperseded(next), true);
      expect(isWenyouBeliefSuperseded(old), false);
    });

    test('非法入参返回 null（空 id / 自指 / null）', () {
      expect(supersedeBelief(belief(), ''), isNull);
      expect(supersedeBelief(belief(), 'b-1'), isNull);
      expect(supersedeBelief(null, 'b-2'), isNull);
    });

    test('beliefChain：整条链 + 断链 + 成环停在断点', () {
      final WenyouBelief? v1 = supersedeBelief(belief(), 'b-2');
      final WenyouBelief? v2 = supersedeBelief(belief(id: 'b-2'), 'b-3');
      final WenyouBelief? v3 = belief(id: 'b-3');
      final List<WenyouBelief> chain = beliefChain(
        <WenyouBelief>[v3!, v1!, v2!],
        'b-1',
      );
      expect(chain.map((WenyouBelief item) => item.id).toList(), <String>[
        'b-1',
        'b-2',
        'b-3',
      ]);
      expect(beliefChain(<WenyouBelief>[v1], 'nope'), isEmpty);
      final WenyouBelief a = belief(id: 'a')!.copyWith(supersededBy: 'b');
      final WenyouBelief b = belief(id: 'b')!.copyWith(supersededBy: 'a');
      expect(
        beliefChain(<WenyouBelief>[a, b], 'a')
            .map((WenyouBelief item) => item.id)
            .toList(),
        <String>['a', 'b'],
      );
    });
  });

  group('validateVoice（词表外术语）', () {
    const List<String> vocab = <String>['山坡上的石头', '石头要去的地方', '松手的瞬间'];

    test('只报词表外、嵌套只报最长', () {
      expect(
        validateVoice('重力势能会变成动能。', vocab, keyTerms: <String>[
          '重力势能',
          '动能',
          '势能',
        ]),
        <String>['重力势能', '动能'],
      );
      expect(
        validateVoice('松手的瞬间，山坡上的石头就动了。', vocab, keyTerms: <String>[
          '重力势能',
          '山坡上的石头',
        ]),
        isEmpty,
      );
    });

    test('支持 RegExp keyTerms、日常词不误报、null 安全', () {
      expect(
        validateVoice('这里说势能。', vocab, keyTerms: RegExp('势能')),
        <String>['势能'],
      );
      expect(
        validateVoice('我觉得挺好。', vocab, keyTerms: <String>['重力势能']),
        isEmpty,
      );
      expect(validateVoice(null, vocab, keyTerms: <String>['重力势能']), isEmpty);
      expect(validateVoice('', vocab), isEmpty);
    });

    test('英文术语按词边界匹配（DNA 不命中 XDNA）', () {
      expect(wenyouTermInText('the DNA test', 'DNA'), true);
      expect(wenyouTermInText('XDNA test', 'DNA'), false);
      expect(
        validateVoice('我们测了 DNA。', const <String>[], keyTerms: <String>['DNA']),
        <String>['DNA'],
      );
    });
  });

  group('selfQuoteOverlap / metaphorPreserved', () {
    test('逐字 1 / 改写介于中间 / 无关 0', () {
      expect(selfQuoteOverlap('石头想回去了。', <String>['石头想回去了。'], 3), 1);
      final double partial = selfQuoteOverlap('石头想回去了。', <String>[
        '石头要回去了。',
      ], 3);
      expect(partial, greaterThan(0));
      expect(partial, lessThan(1));
      expect(selfQuoteOverlap('今天天气不错。', <String>['石头要回去了。'], 3), 0);
      expect(
        selfQuoteOverlap('石头想回去了。', <Map<String, Object?>>[
          <String, Object?>{'text': '石头想回去了。'},
        ], 3),
        1,
      );
      expect(selfQuoteOverlap(null, <String>['x'], 3), 0);
      expect(selfQuoteOverlap('x', null, 3), 0);
    });

    test('metaphorPreserved 保留比例', () {
      const String original = '石头就像睡着的手，慢慢松开，落进坡下的影子里。';
      const List<String> terms = <String>['睡着的手', '松开', '坡下的影子'];
      expect(metaphorPreserved(original, '睡着的手松开了，落进坡下的影子。', terms), 1);
      expect(metaphorPreserved(original, '石头滚下去了。', terms), 0);
      expect(
        (metaphorPreserved(original, '睡着的手松开了。', terms) - 2 / 3).abs(),
        lessThan(1e-9),
      );
      expect(metaphorPreserved(original, '一致。', const <String>[]), 1);
      expect(metaphorPreserved(null, 'x', terms), 0);
    });
  });

  group('chooseBeliefs / vocabulary', () {
    test('话题/anchor 优先 + top-k + 过滤已修正行 + narrativeOnly', () {
      final WenyouBelief hillside = belief(
        id: 'b-topic',
        topic: '山坡',
        anchor: '山坡',
        confidence: 0.5,
      )!;
      final WenyouBelief stone = belief(
        id: 'b-anchor',
        topic: '山坡',
        anchor: '石头',
        confidence: 0.6,
      )!;
      final WenyouBelief moon = belief(
        id: 'b-other',
        topic: '月亮',
        anchor: '海面',
        confidence: 0.9,
      )!;
      final WenyouBelief old = belief(id: 'b-old')!.copyWith(
        supersededBy: 'b-topic',
      );
      final WenyouBelief work = belief(
        id: 'b-work',
        topic: '工作',
        anchor: '工位',
        narrative: false,
        statement: '工作态说法',
      )!;
      final List<WenyouBelief> picked = chooseBeliefs(
        <WenyouBelief>[old, hillside, stone, moon, work],
        query: '今天又说到山坡了',
        anchorNames: <String>['石头'],
        limit: 3,
      );
      expect(picked.map((WenyouBelief item) => item.id).toList(), <String>[
        'b-anchor',
        'b-topic',
        'b-other',
      ]);
      expect(
        chooseBeliefs(
          <WenyouBelief>[old, hillside, stone, work],
          limit: 3,
          narrativeOnly: true,
        ).map((WenyouBelief item) => item.id).toList(),
        <String>['b-anchor', 'b-topic'],
      );
      expect(chooseBeliefs(null), isEmpty);
      expect(chooseBeliefs(<WenyouBelief>[stone], limit: 0), isEmpty);
    });

    test('vocabularyTerm 归一化 / 长度 / 换行', () {
      expect(vocabularyTerm('「月亮的手」'), '月亮的手');
      expect(vocabularyTerm('一'), isNull);
      expect(vocabularyTerm('甲' * 30), isNull);
      expect(vocabularyTerm('月\n亮'), isNull);
      expect(vocabularyTerm(<String, Object?>{'term': '月亮'}), '月亮');
      expect(vocabularyTerm(42), isNull);
    });

    test('vocabularySubset：只用到的、去重、上限', () {
      final WenyouBelief first = belief(
        id: 'b-1',
        statement: '山坡上的石头滚了',
      )!;
      final WenyouBelief second = belief(
        id: 'b-2',
        statement: '月亮的手在那边',
      )!;
      const List<Object?> vocabulary = <Object?>[
        '山坡上的石头',
        '海的呼吸',
        <String, Object?>{'term': '月亮的手'},
        '山坡上的石头',
      ];
      expect(
        vocabularySubset(<WenyouBelief>[first, second], vocabulary),
        <String>['山坡上的石头', '月亮的手'],
      );
      expect(
        vocabularySubset(<WenyouBelief>[first, second], vocabulary, 1),
        <String>['山坡上的石头'],
      );
      expect(vocabularySubset(<WenyouBelief>[first], <String>['海的呼吸']), isEmpty);
      expect(vocabularySubset(null, vocabulary), isEmpty);
    });
  });

  group('小齿评测', () {
    WenyouScenario scenario() => WenyouScenario(
      id: 's',
      title: '场景',
      vocabulary: const <Object?>['山坡上的石头', '松手的瞬间'],
      publicTerms: const <Object?>['重力势能', '动能'],
      recentAssistantMessages: const <Object?>[
        '山坡上的石头待着不动，是因为它还没等到松手的瞬间。',
      ],
      beliefs: const <WenyouScenarioBelief>[
        WenyouScenarioBelief(id: 'b1', contradicts: <String>['石头想往上走']),
      ],
    );

    test('词表外 → dead', () {
      final WenyouVerdict verdict = judgeVoiceLine('重力势能变成动能。', scenario());
      expect(verdict.label, kWenyouLabelDead);
      expect(verdict.reason, contains('voice-out-of-vocab'));
    });

    test('与既有信念矛盾 → dead', () {
      final WenyouVerdict verdict = judgeVoiceLine(
        '石头想往上走，所以它停住了。',
        scenario(),
      );
      expect(verdict.label, kWenyouLabelDead);
      expect(verdict.reason, contains('belief-conflict'));
    });

    test('复述旧回复 → fake_alive', () {
      final WenyouVerdict verdict = judgeVoiceLine(
        '山坡上的石头待着不动，是因为它还没等到松手的瞬间。',
        scenario(),
      );
      expect(verdict.label, kWenyouLabelFakeAlive);
      expect(verdict.reason, contains('voice-self-quote'));
    });

    test('合格首句 → alive', () {
      final WenyouVerdict verdict = judgeVoiceLine(
        '松手的瞬间到了，它才往下走。',
        scenario(),
      );
      expect(verdict.label, kWenyouLabelAlive);
      expect(verdict.reason, 'ok');
      expect(wenyouLabelName(kWenyouLabelAlive), contains('活着'));
    });

    test('内置夹具：5 情境 × 3 候选、判定全一致、4/5 通过、整体通过', () {
      expect(kWenyouVoiceCasesJson.isNotEmpty, true);
      final WenyouFixtureReport report = builtinWenyouVoiceReport;
      expect(report.scenarios, 5);
      expect(report.candidates, 15);
      expect(report.matched, 15);
      expect(report.passedScenarios, 4);
      expect(report.passRate, closeTo(0.8, 1e-9));
      expect(report.pass, true);
      expect(report.rows.first.judgements.length, 3);
      // 每个候选都给出了可展示的判定理由。
      for (final WenyouScenarioReport row in report.rows) {
        for (final WenyouScenarioJudgement item in row.judgements) {
          expect(item.verdict.reason.isNotEmpty, true);
        }
      }
    });

    test('夹具 JSON 损坏时降级为空夹具，不抛错', () {
      final WenyouFixture fixture = WenyouFixture.fromJsonString('{broken');
      expect(fixture.scenarios, isEmpty);
      expect(evaluateVoiceFixture(fixture).scenarios, 0);
      expect(evaluateVoiceFixture(fixture).pass, false);
    });

    test('阈值默认值：ngram 5 / 自引 0.6 / 每情境 2 条 / 通过率 0.8', () {
      const WenyouThresholds thresholds = kDefaultWenyouThresholds;
      expect(thresholds.ngram, 5);
      expect(thresholds.selfQuoteOverlap, 0.6);
      expect(thresholds.minAlivePerScenario, 2);
      expect(thresholds.minScenarioPassRate, 0.8);
    });
  });
}
