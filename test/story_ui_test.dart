import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/providers.dart';
import 'package:keepsake/core/settings.dart';
import 'package:keepsake/core/story/story_voice_fixture.dart';
import 'package:keepsake/features/story/story_settings_tile.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 文游 UI 冒烟：设置行能显示 pass rate、点「跑小齿评测」能弹出每情境判定、
/// 点开关会写 `Settings.storyModeEnabled`（开关语义由 store 单测覆盖）。
void main() {
  Future<SettingsStore> loadSettings() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    return SettingsStore.load(prefs);
  }

  Widget app(SettingsStore store) => ProviderScope(
    overrides: [settingsStoreProvider.overrideWithValue(store)],
    child: const MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(child: StorySettingsTile()),
      ),
    ),
  );

  testWidgets('设置行显示内置小齿 pass rate，点开能看到每情境判定', (
    WidgetTester tester,
  ) async {
    final SettingsStore store = await loadSettings();
    await tester.pumpWidget(app(store));
    await tester.pumpAndSettle();

    // 内置夹具：4/5 通过、15/15 判定一致（与 voice 单测一致）。
    expect(builtinWenyouVoiceReport.passRateText, '80%（4/5 情景）');
    expect(find.text('文游模式'), findsOneWidget);
    expect(find.textContaining('80%'), findsWidgets);
    expect(find.textContaining('15/15'), findsOneWidget);

    await tester.tap(find.text('跑小齿评测'));
    await tester.pumpAndSettle();

    expect(find.text('小齿评测结果'), findsOneWidget);
    expect(find.textContaining('通过 80%'), findsOneWidget);
    // 弹窗里能看到逐情境判定（首屏至少渲染第一个情境；其余可滚动）。
    expect(find.textContaining('山坡上的石头'), findsWidgets);
    expect(find.textContaining('期望 alive'), findsWidgets);

    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('小齿评测结果'), findsNothing);
  });

  testWidgets('点开关写入 Settings.storyModeEnabled', (WidgetTester tester) async {
    final SettingsStore store = await loadSettings();
    expect(store.value.storyModeEnabled, false, reason: '默认关');

    await tester.pumpWidget(app(store));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();

    expect(store.value.storyModeEnabled, true);
    // 打开后「打开文游」入口才可用（但本测试不进入文游页，避免依赖 path_provider）。
    expect(find.textContaining('已开启'), findsOneWidget);
  });
}
