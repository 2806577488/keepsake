import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/api/chat_backend.dart' show ChatTurn;
import 'package:keepsake/core/chat/context_builder.dart';

/// 当前日期注入（v0.4.46）：
///
/// 模型的知识停在训练截止那天，问「今年」会答成截止年份。system 里给一行
/// 设备本地日期；只到「年月日 + 星期」，同一天内逐字节不变，前缀缓存友好。
void main() {
  final history = <ChatTurn>[ChatTurn.user('今年是哪一年？')];

  String systemOf(ContextBuilder builder, {DateTime? now}) =>
      builder.buildContext(history: history, now: now).system?.content ?? '';

  test('system 注入设备本地日期与星期', () {
    final system = systemOf(const ContextBuilder(), now: DateTime(2026, 12, 9));
    expect(system.contains('当前日期'), isTrue);
    expect(system.contains('2026年12月9日'), isTrue);
    // 2026-12-09 是星期三。
    expect(system.contains('星期三'), isTrue);
    expect(system.contains('不要因为知识截止'), isTrue);
  });

  test('同一天内多次构建完全一致（不掺时分秒，保住前缀缓存）', () {
    final morning = systemOf(
      const ContextBuilder(),
      now: DateTime(2026, 12, 9, 0, 1),
    );
    final night = systemOf(
      const ContextBuilder(),
      now: DateTime(2026, 12, 9, 23, 59),
    );
    expect(morning, night);
    expect(RegExp(r'\d{1,2}:\d{2}').hasMatch(morning), isFalse);
  });

  test('跨天会变：换一天日期跟着换', () {
    final today = systemOf(const ContextBuilder(), now: DateTime(2026, 12, 9));
    final tomorrow = systemOf(
      const ContextBuilder(),
      now: DateTime(2026, 12, 10),
    );
    expect(today.contains('12月9日'), isTrue);
    expect(tomorrow.contains('12月10日'), isTrue);
    expect(today == tomorrow, isFalse);
  });

  test('不传 now 时用设备当前日期（生产路径）', () {
    final system = systemOf(const ContextBuilder());
    final now = DateTime.now();
    expect(system.contains('${now.year}年${now.month}月${now.day}日'), isTrue);
  });

  test('摘要仍然拼在日期之后', () {
    final result = const ContextBuilder().buildContext(
      history: history,
      summary: '之前聊过天气。',
      now: DateTime(2026, 12, 9),
    );
    final system = result.system?.content ?? '';
    final dateAt = system.indexOf('当前日期');
    final summaryAt = system.indexOf(kContextSummaryPrefix);
    expect(dateAt, greaterThan(0));
    expect(summaryAt, greaterThan(dateAt));
  });
}
