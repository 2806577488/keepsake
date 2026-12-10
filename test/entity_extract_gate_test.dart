import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/brain/entity_extract_gate.dart';

/// 实体字段抽取的自适应门控单测（纯函数）。
void main() {
  const String familiarUser = '我最近三天头晕，早上起来更明显，血压一百五。';
  const String familiarAssistant = '嗯，我记下了：三天头晕，早上更明显，血压一百五。';
  const String novelUser = '今天开始右脚踝肿了，按下去一个坑，晚上更厉害。';
  const String novelAssistant = '右脚踝肿，按下去有坑，晚上加重，我先记下这个变化。';
  const List<String> userHistory = <String>[familiarUser];
  const List<String> assistantHistory = <String>[familiarAssistant];

  test('间隔不足：too-soon', () {
    final decision = decideEntityExtraction(
      userText: novelUser,
      assistantText: novelAssistant,
      recentUserTexts: userHistory,
      recentAssistantTexts: assistantHistory,
      turnsSinceLastExtraction: 1,
      everyNRounds: 3,
    );
    expect(decision.extract, isFalse);
    expect(decision.reason, kEntityExtractReasonTooSoon);
    expect(decision.maxGap, 6);
  });

  test('user 文本太短（嗯/好的）跳过', () {
    final decision = decideEntityExtraction(
      userText: '嗯',
      assistantText: novelAssistant,
      recentUserTexts: const <String>[],
      recentAssistantTexts: const <String>[],
      turnsSinceLastExtraction: 3,
      everyNRounds: 3,
    );
    expect(decision.extract, isFalse);
    expect(decision.reason, kEntityExtractReasonTooShort);
  });

  test('复述自己：user 新颖度低 → low-novelty', () {
    final decision = decideEntityExtraction(
      userText: familiarUser,
      assistantText: novelAssistant,
      recentUserTexts: userHistory,
      recentAssistantTexts: assistantHistory,
      turnsSinceLastExtraction: 3,
      everyNRounds: 3,
    );
    expect(decision.extract, isFalse);
    expect(decision.reason, kEntityExtractReasonLowNovelty);
    expect(decision.userNovelty, lessThan(0.2));
  });

  test('新主诉：user 新颖度高 → novelty', () {
    final decision = decideEntityExtraction(
      userText: novelUser,
      assistantText: novelAssistant,
      recentUserTexts: userHistory,
      recentAssistantTexts: assistantHistory,
      turnsSinceLastExtraction: 3,
      everyNRounds: 3,
    );
    expect(decision.extract, isTrue);
    expect(decision.reason, kEntityExtractReasonNovelty);
    expect(decision.userNovelty, greaterThan(0.5));
  });

  test('以 user 为主：assistant 复述不影响结论', () {
    final decision = decideEntityExtraction(
      userText: novelUser,
      assistantText: familiarAssistant,
      recentUserTexts: userHistory,
      recentAssistantTexts: assistantHistory,
      turnsSinceLastExtraction: 3,
      everyNRounds: 3,
    );
    expect(decision.extract, isTrue);
    expect(decision.assistantNovelty, lessThan(0.2));
    expect(decision.score, greaterThanOrEqualTo(0.30));
  });

  test('最长兜底：到 2N 轮必抽（即使没新信息）', () {
    final decision = decideEntityExtraction(
      userText: familiarUser,
      assistantText: familiarAssistant,
      recentUserTexts: userHistory,
      recentAssistantTexts: assistantHistory,
      turnsSinceLastExtraction: 6,
      everyNRounds: 3,
    );
    expect(decision.extract, isTrue);
    expect(decision.reason, kEntityExtractReasonMaxGap);
  });

  test('N=0：disabled', () {
    final decision = decideEntityExtraction(
      userText: novelUser,
      assistantText: novelAssistant,
      recentUserTexts: const <String>[],
      recentAssistantTexts: const <String>[],
      turnsSinceLastExtraction: 3,
      everyNRounds: 0,
    );
    expect(decision.extract, isFalse);
    expect(decision.reason, kEntityExtractReasonDisabled);
  });

  test('配置：maxGapFor / copyWith', () {
    const config = EntityExtractGateConfig();
    expect(config.maxGapFor(3), 6);
    expect(config.maxGapFor(0), 0);
    final tighter = config.copyWith(threshold: 0.5, userWeight: 0.9);
    expect(tighter.threshold, 0.5);
    expect(tighter.userWeight, 0.9);
    expect(tighter.maxGapFor(5), 10);
    expect(tighter.minUserChars, config.minUserChars);
  });
}
