import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/features/chat/widgets/mermaid_block.dart';

/// v0.4.69：图表可以点开全屏查看，支持缩放。
void main() {
  testWidgets('全屏图表页带 InteractiveViewer', (WidgetTester tester) async {
    const String svg =
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 100" '
        'width="200" height="100"><rect x="10" y="10" width="180" '
        'height="80" fill="#E7F0EA" stroke="#7A9A86"/></svg>';
    await tester.pumpWidget(
      const MaterialApp(home: MermaidViewerPage(svg: svg)),
    );
    await tester.pumpAndSettle();
    expect(find.byType(InteractiveViewer), findsOneWidget);
    expect(find.text('双指缩放 · 拖动查看 · 双击复位'), findsOneWidget);
  });
}
