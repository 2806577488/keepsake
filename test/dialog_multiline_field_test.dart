import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/ui/dialog_multiline_field.dart';

/// v0.4.62：弹层多行输入必须是固定高度 + 内部滚动，
/// 长文本/键盘不能把文字挤到框外。
void main() {
  Widget host(TextEditingController controller) => MaterialApp(
    home: Builder(
      builder: (BuildContext context) => Scaffold(
        body: Center(
          child: SizedBox(
            width: 320,
            child: DialogMultilineField(
              controller: controller,
              hintText: '每行一条',
            ),
          ),
        ),
      ),
    ),
  );

  testWidgets('固定高度：长文本不把输入框撑破', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final controller = TextEditingController(
      text: List<String>.generate(40, (int i) => '第 $i 条规范：先问症状再辨证').join('\n'),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(host(controller));
    await tester.pump();

    expect(tester.takeException(), isNull);
    final Size size = tester.getSize(find.byType(DialogMultilineField));
    expect(size.height, lessThanOrEqualTo(200));
    expect(size.height, greaterThanOrEqualTo(120));
    // 内容在框内滚动，而不是把父级撑高。
    final Size field = tester.getSize(find.byType(TextField));
    expect(field.height, size.height);
  });

  testWidgets('矮屏/键盘下仍不超过上限', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 480);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final controller = TextEditingController(text: '短文本');
    addTearDown(controller.dispose);

    await tester.pumpWidget(host(controller));
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(
      tester.getSize(find.byType(TextField)).height,
      lessThanOrEqualTo(200),
    );
  });
}
