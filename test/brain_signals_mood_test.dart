import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/brain/brain_profile.dart';
import 'package:keepsake/core/brain/mood.dart';
import 'package:keepsake/core/brain/signals.dart';

/// v0.4.55 移植回归（对齐 dsh-brain v2.3.1）：
/// 信号否定词 / 好感度渐近与回落 / 精力下限 / 域角色红线保护。
///
/// 全部是纯函数单测：不碰 DB、不碰网络、不依赖当前时间（`now` 显式传入）。
void main() {
  // ---------------------------------------------------------------------------
  // 信号：否定前缀 + 逐次命中 + ASCII 词边界 + question 不再算「吧」
  // ---------------------------------------------------------------------------
  group('signals 否定词', () {
    test('否定前缀不会把「不累 / 不困 / 不加班」判成累', () {
      expect(analyzeUserText('我不累').tired, false);
      expect(analyzeUserText('不困').tired, false);
      expect(analyzeUserText('今天不加班了').tired, false);
      expect(analyzeUserText('今天不太累').tired, false);
      expect(analyzeUserText('并不太累').tired, false);
      // 正向仍然成立
      expect(analyzeUserText('太累了').tired, true);
      expect(analyzeUserText('特别累').tired, true, reason: '「特别」不算否定前缀');
      expect(analyzeUserText('加班到很晚，好累').tired, true);
    });

    test('否定前缀不会把「不开心 / 不爽」判成开心', () {
      expect(analyzeUserText('不开心').joy, false);
      expect(analyzeUserText('并不爽').joy, false);
      expect(analyzeUserText('一点也不开心').joy, false);
      expect(analyzeUserText('今天很开心').joy, true);
      expect(analyzeUserText('不错').joy, true, reason: '「不错」本身是正向词，不是否定');
    });

    test('负面/道谢/关系词同样走否定判定', () {
      expect(analyzeUserText('不难受').sad, false);
      expect(analyzeUserText('我没失败').frustrated, false);
      expect(analyzeUserText('不辛苦').thanks, false);
      expect(analyzeUserText('辛苦了').thanks, true);
      expect(analyzeUserText('不喜欢你').affection, false);
      expect(analyzeUserText('喜欢你').affection, true);
    });

    test('「别」不算否定前缀（祈使语气仍是真实情绪）', () {
      expect(analyzeUserText('别烦我').frustrated, true);
      expect(analyzeUserText('别废话，直接说').directStyle, true);
    });

    test('英文词要词边界', () {
      expect(analyzeUserText('emoji 表情').sad, false);
      expect(analyzeUserText('I am emo').sad, true);
      expect(analyzeUserText('thanksgiving').thanks, false);
      expect(analyzeUserText('thx').thanks, true);
    });

    test('问句：好吧不是提问，吗/呢/嘛/？仍是', () {
      expect(analyzeUserText('好吧').question, false);
      expect(analyzeUserText('好的吧').question, false);
      expect(analyzeUserText('好吧，那就这样').question, false);
      expect(analyzeUserText('是吗').question, true);
      expect(analyzeUserText('这样合适吗？').question, true);
      expect(analyzeUserText('干嘛呢').question, true);
      expect(analyzeUserText('好嘛').question, true);
    });
  });

  // ---------------------------------------------------------------------------
  // 情绪：好感度渐近 + 回落、精力下限、changed 语义、衰减不空转
  // ---------------------------------------------------------------------------
  group('mood v2.3.1', () {
    final t0 = DateTime(2026, 12, 9, 12, 0, 0);

    MoodState initial() => MoodState.initial(t0);

    /// 连打 [count] 轮同一句话（同一时刻，不触发时间衰减）。
    MoodState run(MoodState state, String text, int count) {
      var next = state;
      for (var index = 0; index < count; index += 1) {
        next = applyMoodTurn(next, userText: text, now: t0).state;
      }
      return next;
    }

    test('好感度渐近：10 轮谢谢也到不了 1.0', () {
      final state = run(initial(), '谢谢你', 10);
      expect(state.affection, lessThan(1.0));
      expect(state.affection, greaterThan(kMoodBaselineAffection));
      // 渐近公式：a10 = 1 - 0.55 × 0.94^10 ≈ 0.7038
      expect(state.affection, closeTo(0.7038, 0.002));
    });

    test('好感度会回落：10 轮谢谢后 5 轮难过必须下降', () {
      final afterThanks = run(initial(), '谢谢你', 10);
      final afterSad = run(afterThanks, '今天好难过', 5);
      expect(afterSad.affection, lessThan(afterThanks.affection));
      expect(afterSad.affection, greaterThanOrEqualTo(0));
      // 每轮最多 -0.01：5 轮 ≈ -0.05
      expect(afterThanks.affection - afterSad.affection, closeTo(0.05, 0.001));
    });

    test('精力扣减有下限（连续疲劳不会到 0）', () {
      final tiredOnce = run(initial(), '好累', 1);
      expect(tiredOnce.energy, lessThan(kMoodBaselineEnergy));
      final tiredMany = run(initial(), '好累', 40);
      expect(tiredMany.energy, greaterThanOrEqualTo(0.05 - 1e-9));
      expect(tiredMany.energy, lessThanOrEqualTo(kMoodBaselineEnergy));
    });

    test('changed：数值没变就为 false，变了才为 true', () {
      final state = initial();
      // 17 字、无任何信号、非长非短 → 中性
      final idle = applyMoodTurn(
        state,
        userText: '今天的会议时间改到了明天下午三点钟',
        now: t0,
      );
      expect(idle.changed, false, reason: '数值没变，不应写轨迹行');
      expect(idle.state.affection, state.affection);

      final praised = applyMoodTurn(state, userText: '谢谢你', now: t0);
      expect(praised.changed, true);
      expect(praised.state.affection, greaterThan(state.affection));
    });

    test('时间衰减：数值没变化时不刷新 updatedAt（不空转）', () {
      final state = initial();
      final later = t0.add(const Duration(hours: 3)); // 15:00，非深夜
      final decayed = applyMoodDecay(state, now: later);
      expect(identical(decayed, state), true);
      expect(decayed.updatedAt, state.updatedAt);
    });

    test('深夜惩罚只压助手自己这一侧的状态（本层只有助手侧）', () {
      final night = DateTime(2026, 12, 9, 3, 0, 0);
      final before = MoodState.initial(
        night.subtract(const Duration(hours: 4)),
      ).copyWith(valence: 0.8, energy: 0.8, affection: 0.6);
      final after = applyMoodDecay(before, now: night);
      expect(after.energy, lessThan(before.energy));
      expect(after.valence, lessThan(before.valence));
      // affection 深夜不扣：只做回归
      expect(after.affection, lessThan(before.affection));
    });

    test('describeMood 只返回值，不带「当前心情：」标签', () {
      final text = describeMood(initial());
      expect(text.startsWith('当前心情：'), false);
      expect(text.contains('心情'), true);
    });
  });

  // ---------------------------------------------------------------------------
  // 域角色：超预算时红线 / 红线段永不丢，且不切半句
  // ---------------------------------------------------------------------------
  group('brain_profile 红线保护', () {
    String clip(String text, {int maxChars = kSpecialtyMaxChars}) =>
        renderSpecialtySection(text, maxChars: maxChars);

    test('超预算先丢画像，红线整块保留', () {
      final lines = <String>[
        '【用户画像】',
        for (var index = 0; index < 6; index += 1)
          '- 偏好$index：${'画像细节' * 8}',
        '【专业规范】',
        for (var index = 0; index < 6; index += 1)
          '- 规范$index：${'规范细节' * 8}',
        '【红线】',
        '- 不给儿童剂量',
        '- 不承诺疗效',
      ];
      final section = clip(lines.join('\n'), maxChars: 200);
      expect(section.contains('【红线】'), true);
      expect(section.contains('不给儿童剂量'), true);
      expect(section.contains('不承诺疗效'), true);
      expect(section.contains('【用户画像】'), false, reason: '预算不够先丢画像');
      expect(section.endsWith('…'), false, reason: '不做字符级截断');
      // 输出里出现的每一行都必须是原文完整的一行（没有被切半句）
      final inputLines = lines.toSet();
      for (final line in section.split('\n')) {
        if (line == kSpecialtySectionTitle) continue;
        expect(inputLines.contains(line), true, reason: '不能出现被切半的行：$line');
      }
    });

    test('只有红线且超预算：允许超出，红线一个字都不能少', () {
      final redlineBody = '红线细节' * 60;
      final section = clip('【红线】\n- $redlineBody', maxChars: 60);
      expect(section.contains(redlineBody), true);
      expect(section.endsWith('…'), false);
      expect(section.length > 60, true, reason: '红线不吃预算，允许超出');
    });

    test('「红线：」行内形式也算红线，不会随规范一起被丢', () {
      final section = clip(
        '【专业规范】\n- 先辨证再议方${'细节' * 40}\n红线：不给具体剂量',
        maxChars: 60,
      );
      expect(section.contains('不给具体剂量'), true);
    });

    test('Markdown 标题（## 红线）同样受保护', () {
      final section = clip('## 红线\n- 不给剂量', maxChars: 60);
      expect(section.contains('## 红线'), true);
      expect(section.contains('- 不给剂量'), true);
    });

    test('默认预算下普通文本行为不变', () {
      final section = renderSpecialtySection('只做中医辨证，不猜西医诊断。');
      expect(section.startsWith(kSpecialtySectionTitle), true);
      expect(section.contains('只做中医辨证'), true);
    });
  });
}
