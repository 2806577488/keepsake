import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/brain/brain_profile.dart';

/// 规范层（v0.4.35）单测：只测纯函数，不碰 DB / 网络。
///
/// v0.4.55：渲染从「整段 + 字符截断」改成「按块/按行收缩，红线永不丢」，
/// 所以这里锁定的是「不切半句、按整行丢」，而不是旧的省略号截断。
void main() {
  group('renderSpecialtySection', () {
    test('空规范不注入', () {
      expect(renderSpecialtySection(null), '');
      expect(renderSpecialtySection(''), '');
      expect(renderSpecialtySection('   \n  '), '');
    });

    test('非空规范带固定标题', () {
      final section = renderSpecialtySection('只做中医辨证，不猜西医诊断。');
      expect(section.startsWith(kSpecialtySectionTitle), true);
      expect(section.contains('只做中医辨证'), true);
    });

    test('多行条目原样保留', () {
      final section = renderSpecialtySection('- 先望闻问切\n- 不给具体剂量');
      expect(section.contains('\n- 先望闻问切\n- 不给具体剂量'), true);
    });

    test('超长正文按整行丢弃，不切半句、不加省略号', () {
      // 单行 3000 字：一行都放不下 → 整行丢（宁可不注入，也不切半句）
      final single = renderSpecialtySection('字' * 3000, maxChars: 100);
      expect(single, '');

      // 多行：预算不够时从后往前丢整行，留下的每行都必须是原文完整的一行
      final lines = List<String>.generate(
        20,
        (index) => '- 第$index条规矩：${'细节' * 10}',
      );
      final section = renderSpecialtySection(lines.join('\n'), maxChars: 200);
      expect(section.startsWith(kSpecialtySectionTitle), true);
      expect(section.endsWith('…'), false);
      final kept = section
          .split('\n')
          .skip(1)
          .where((line) => line.startsWith('- '))
          .toList();
      expect(kept.isNotEmpty, true);
      for (final line in kept) {
        expect(lines.contains(line), true, reason: '保留的必须是完整原行：$line');
      }
    });

    test('过小的 maxChars 有下限，不会渲染出空标题', () {
      final section = renderSpecialtySection('内容', maxChars: 1);
      expect(section.startsWith(kSpecialtySectionTitle), true);
      expect(section.contains('内容'), true);
    });
  });
}
