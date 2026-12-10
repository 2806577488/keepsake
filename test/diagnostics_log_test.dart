import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/diagnostics_log.dart';

/// v0.4.68：错误环形缓冲 + 脱敏。
void main() {
  setUp(DiagnosticsLog.clear);
  tearDown(DiagnosticsLog.clear);

  test('只保留最近 N 条', () {
    for (var i = 0; i < DiagnosticsLog.maxEntries + 5; i += 1) {
      DiagnosticsLog.record('事件 $i');
    }
    final snapshot = DiagnosticsLog.snapshot();
    expect(snapshot.length, DiagnosticsLog.maxEntries);
    expect(snapshot.first.event, '事件 5');
    expect(snapshot.last.event, '事件 ${DiagnosticsLog.maxEntries + 4}');
  });

  test('Key / Bearer / token 会被脱敏', () {
    DiagnosticsLog.record(
      '请求失败',
      error: Exception(
        'Authorization: Bearer abc.def.ghi api_key=sk-1234567890abcdef token=xyz',
      ),
    );
    final line = DiagnosticsLog.snapshot().single.line;
    expect(line.contains('sk-1234567890abcdef'), false);
    expect(line.contains('Bearer abc.def.ghi'), false);
    expect(line.contains('token=xyz'), false);
    expect(line.contains('api_key=***'), true);
    expect(line.contains('Bearer ***'), true);
  });

  test('空日志处理', () {
    expect(DiagnosticsLog.isEmpty, true);
    expect(DiagnosticsLog.snapshot(), isEmpty);
  });
}
