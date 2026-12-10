import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/db/database.dart';
import 'package:keepsake/features/settings/character_picker_sheet.dart';

/// v0.4.64：3000+ 角色卡时，大脑分层不再渲染全部 chips；
/// 选择弹层必须虚拟化 + 可搜索。
void main() {
  CharacterRow card(int index) => CharacterRow(
    id: 'c$index',
    name: '角色 $index',
    prompt: '',
    description: null,
    emoji: '🤖',
    source: 'import',
    definition: '',
    definitionVersion: 0,
    definitionSource: '',
    definitionEvidence: 0,
    createdAt: DateTime(2026, 1, 1),
    updatedAt: DateTime(2026, 1, 1),
  );

  List<CharacterRow> manyCards() => <CharacterRow>[
    for (var i = 0; i < 3000; i++) card(i),
  ];

  testWidgets('3000 张卡只构建可见行（虚拟列表）', (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CharacterPickerSheet(cards: manyCards(), selectedId: 'c0'),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('切换角色（3000）'), findsOneWidget);
    // 虚拟化：屏幕上不可能同时挂 3000 个 ListTile。
    expect(find.byType(ListTile).evaluate().length, lessThan(50));
    expect(find.text('角色 0'), findsOneWidget);
  });

  testWidgets('搜索按名字过滤', (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: CharacterPickerSheet(cards: manyCards())),
      ),
    );
    await tester.pump();

    await tester.enterText(find.byType(TextField), '角色 2999');
    await tester.pump();

    expect(find.text('显示 1'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(ListTile),
        matching: find.text('角色 2999'),
      ),
      findsOneWidget,
    );
    expect(find.byType(ListTile).evaluate().length, 1);
  });

  testWidgets('点一行返回选中的卡', (WidgetTester tester) async {
    CharacterRow? picked;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (BuildContext context) => Center(
              child: TextButton(
                onPressed: () async {
                  picked = await showCharacterPicker(
                    context,
                    cards: manyCards(),
                    selectedId: 'c0',
                  );
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text('切换角色（3000）'), findsOneWidget);

    await tester.tap(find.text('角色 1'));
    await tester.pumpAndSettle();
    expect(picked?.id, 'c1');
  });
}
