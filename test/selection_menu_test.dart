import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/ui/selection_menu.dart';

/// v0.4.53：输入框长按要能粘贴（之前菜单里只有复制/分享/全选）。
void main() {
  testWidgets('输入框长按菜单包含「粘贴」', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 300,
              child: TextField(contextMenuBuilder: keepsakeContextMenu),
            ),
          ),
        ),
      ),
    );
    final field = find.byType(TextField);
    await tester.tap(field);
    await tester.enterText(field, 'hello world');
    await tester.pump();

    // 按在文字上（不是输入框的空白中心），长按才会选中单词并弹出菜单。
    final topLeft = tester.getTopLeft(field);
    await tester.longPressAt(topLeft + const Offset(24, 24));
    await tester.pumpAndSettle();

    expect(find.text('粘贴'), findsOneWidget);
    expect(find.text('复制'), findsOneWidget);
    expect(find.text('全选'), findsOneWidget);
  });
}
