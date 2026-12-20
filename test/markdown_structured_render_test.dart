import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/features/chat/widgets/markdown_view.dart';
import 'package:keepsake/features/chat/widgets/mermaid_block.dart';

Widget _host(String markdown) => MaterialApp(
  home: Scaffold(
    body: SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: KeepsakeMarkdown(data: markdown),
    ),
  ),
);

void main() {
  group('模型结构化输出渲染', () {
    testWidgets('GFM 表格渲染为表格单元格', (tester) async {
      const markdown = '''
| 项目 | 预算 | 说明 |
| --- | ---: | --- |
| 交通 | 500 | 往返 |
| 住宿 | 800 | 两晚 |

合计 **1300 元**。
''';
      await tester.pumpWidget(_host(markdown));
      await tester.pump();
      expect(find.byType(Table), findsOneWidget);
      expect(find.text('交通'), findsOneWidget);
      expect(find.text('800'), findsOneWidget);
      expect(find.textContaining('合计'), findsOneWidget);
    });

    testWidgets('Markdown 清单/列表/引用渲染为对应富文本', (tester) async {
      const markdown = '''
- 第一项
- 第二项

1. 步骤一
2. 步骤二

> 注意事项
''';
      await tester.pumpWidget(_host(markdown));
      await tester.pump();
      expect(find.textContaining('第一项'), findsOneWidget);
      expect(find.textContaining('第二项'), findsOneWidget);
      expect(find.textContaining('步骤一'), findsOneWidget);
      expect(find.textContaining('注意事项'), findsOneWidget);
    });

    testWidgets('mermaid 代码块进入 MermaidBlock 的待渲染态（不自动启动 WebView）', (
      tester,
    ) async {
      const markdown = '''
做一个流程图：

```mermaid
graph TD
  A[开始] --> B[结束]
```
''';
      await tester.pumpWidget(_host(markdown));
      await tester.pump();
      expect(find.byType(MermaidBlock), findsOneWidget);
      expect(find.text('Mermaid 图表'), findsOneWidget);
      expect(find.text('渲染图表'), findsOneWidget);
      expect(find.textContaining('graph TD'), findsOneWidget);
      // 没有点「渲染图表」：不应出现渲染中/失败态。
      expect(find.text('Mermaid 图表渲染中…'), findsNothing);
      expect(find.text(kMermaidErrorText), findsNothing);
    });

    testWidgets('普通代码块不是 MermaidBlock；行内代码和表格互不干扰', (tester) async {
      const markdown = '''
`inline_code()` 和：

```sql
SELECT region, SUM(amount) AS total
FROM orders
GROUP BY region;
```

| region | total |
| --- | ---: |
| east | 12 |
''';
      await tester.pumpWidget(_host(markdown));
      await tester.pump();
      expect(find.byType(MermaidBlock), findsNothing);
      expect(find.byType(Table), findsOneWidget);
      expect(
        find.textContaining('SELECT region', findRichText: true),
        findsOneWidget,
      );
    });
  });
}
