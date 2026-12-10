import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/story/story_extract_trigger.dart';

/// 文游「自适应抽取触发」纯函数单测。
///
/// 覆盖：bigram 归一化、新颖率、四种门槛（间隔/长度/积压/分数）、
/// 最长兜底、批量材料选择（上限/顺序/字数）。
void main() {
  // ≥ 60 字，避免默认 minChars 门槛把用例挡在 too-short。
  const String familiar =
      '她把那块石头搬回山坡，说石头想回到地面，石头自己知道路。'
      '她把那块石头搬回山坡，说石头想回到地面，石头自己知道路。'
      '她把那块石头搬回山坡，说石头想回到地面，石头自己知道路。';
  const String familiar2 =
      '她又把石头搬回山坡，说石头想回到地面，石头自己知道路。'
      '她又把石头搬回山坡，说石头想回到地面，石头自己知道路。'
      '她又把石头搬回山坡，说石头想回到地面，石头自己知道路。';
  const String novel =
      '她盯着墙上的裂缝，说那是山神留下的指印，指印会自己长成一条河。'
      '河底沉着去年的雪，雪里埋着她没说完的名字，名字一喊就会醒。'
      '她觉得河会记得这些事。';
  const String novel2 =
      '她把耳朵贴在井口，说井底有人在数她的心跳，数到第七下就停。'
      '她数过很多次，每次都是第七下，所以她说井底住着一个记性很好的人。'
      '她说井会记得。';

  group('bigram / 新颖率', () {
    test('去标点、忽略大小写', () {
      expect(textBigrams('AB，cd。'), textBigrams('abcd'));
      expect(textBigrams(' ？！ '), isEmpty);
      expect(textBigrams('a'), isEmpty);
    });

    test('没有历史 = 全新；与历史相同 = 0', () {
      expect(textNovelty(novel, const <String>[]), 1);
      expect(textNovelty(familiar, <Object?>[familiar]), 0);
    });

    test('部分重叠落在 0..1', () {
      final double value = textNovelty(novel, <Object?>[familiar]);
      expect(value, greaterThan(0));
      expect(value, lessThanOrEqualTo(1));
    });
  });

  group('触发判定', () {
    test('间隔不足：too-soon，不抽', () {
      final StoryExtractDecision decision = decideStoryExtraction(
        turns: <String>[novel],
      );
      expect(decision.extract, isFalse);
      expect(decision.reason, kStoryExtractReasonTooSoon);
    });

    test('太短：too-short，不抽', () {
      final StoryExtractDecision decision = decideStoryExtraction(
        turns: <String>['她说', '好'],
      );
      expect(decision.extract, isFalse);
      expect(decision.reason, kStoryExtractReasonTooShort);
    });

    test('待批准积压：pending-full，不抽', () {
      final StoryExtractDecision decision = decideStoryExtraction(
        turns: <String>[familiar, novel],
        pendingCount: 20,
      );
      expect(decision.extract, isFalse);
      expect(decision.reason, kStoryExtractReasonPendingFull);
    });

    test('复述自己：分数低，low-novelty', () {
      final StoryExtractDecision decision = decideStoryExtraction(
        turns: <String>[familiar, familiar2],
        recentAssistantTexts: const <String>[familiar],
      );
      expect(decision.extract, isFalse);
      expect(decision.reason, kStoryExtractReasonLowNovelty);
      expect(decision.score, lessThan(0.35));
    });

    test('新信息：novelty 触发，材料包含本轮', () {
      final StoryExtractDecision decision = decideStoryExtraction(
        turns: <String>[familiar, novel],
        recentAssistantTexts: const <String>[familiar],
      );
      expect(decision.extract, isTrue);
      expect(decision.reason, kStoryExtractReasonNovelty);
      expect(decision.score, greaterThanOrEqualTo(0.35));
      expect(decision.material, contains('山神'));
      expect(decision.selectedTurns, contains(novel));
    });

    test('最长兜底：分数低但到 maxGap 也抽', () {
      final StoryExtractDecision decision = decideStoryExtraction(
        turns: <String>[familiar, familiar, familiar, familiar, familiar],
        recentAssistantTexts: const <String>[familiar],
      );
      expect(decision.extract, isTrue);
      expect(decision.reason, kStoryExtractReasonMaxGap);
    });

    test('已有词/信念会降低新颖度', () {
      final StoryExtractDecision withKnowledge = decideStoryExtraction(
        turns: <String>[novel],
        knownTerms: const <String>['山神', '指印', '河底', '名字'],
        existingBeliefs: const <String>['她以为墙上的裂缝是山神留下的指印'],
        config: const StoryExtractTriggerConfig(minGap: 1),
      );
      final StoryExtractDecision cold = decideStoryExtraction(
        turns: <String>[novel],
        config: const StoryExtractTriggerConfig(minGap: 1),
      );
      expect(withKnowledge.novelty, lessThan(cold.novelty));
    });
  });

  group('批量材料', () {
    test('按时间顺序合并，最多 3 轮', () {
      final StoryExtractDecision material = chooseStoryExtractionMaterial(
        <String>[familiar, novel, novel2],
      );
      expect(material.selectedTurns.length, lessThanOrEqualTo(3));
      expect(
        material.selectedTurns,
        containsAll(<String>[familiar, novel, novel2]),
      );
      expect(material.material, contains('\n\n'));
    });

    test('字数上限内只保留能放下的轮次', () {
      final StoryExtractDecision material = chooseStoryExtractionMaterial(
        <String>[novel, novel2],
        config: const StoryExtractTriggerConfig(batchMaxChars: 90),
      );
      expect(material.selectedTurns.length, 1);
      expect(material.material.runes.length, lessThanOrEqualTo(90));
    });

    test('超过 maxGap 的旧轮次不参与', () {
      final StoryExtractDecision material = chooseStoryExtractionMaterial(
        <String>[novel, familiar, familiar2, novel2, familiar],
        config: const StoryExtractTriggerConfig(maxGap: 3),
      );
      expect(material.gap, 3);
      expect(material.selectedTurns, isNot(contains(novel)));
    });
  });

  group('配置 / 策略', () {
    test('copyWith 只改指定字段', () {
      const StoryExtractTriggerConfig base = StoryExtractTriggerConfig();
      final StoryExtractTriggerConfig next = base.copyWith(
        maxGap: 9,
        threshold: 0.5,
      );
      expect(next.maxGap, 9);
      expect(next.threshold, 0.5);
      expect(next.minGap, base.minGap);
      expect(next.batchMaxTurns, base.batchMaxTurns);
    });

    test('策略解析容错', () {
      expect(StoryExtractPolicy.parse('fixed'), StoryExtractPolicy.fixed);
      expect(StoryExtractPolicy.parse('自适应'), StoryExtractPolicy.adaptive);
      expect(StoryExtractPolicy.parse(null), StoryExtractPolicy.adaptive);
      expect(
        StoryExtractPolicy.parse('???', fallback: StoryExtractPolicy.fixed),
        StoryExtractPolicy.fixed,
      );
    });

    test('空轮次：no-material', () {
      expect(
        decideStoryExtraction(turns: const <String>[' ', '']).reason,
        kStoryExtractReasonNoMaterial,
      );
    });
  });
}
