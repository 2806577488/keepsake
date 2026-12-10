import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/providers.dart';
import 'package:keepsake/core/settings.dart';
import 'package:keepsake/features/story/story_settings_tile.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 文游 UI 冒烟：点开关会写 `Settings.storyModeEnabled`（开关语义由 store 单测覆盖）。
/// v0.4.63：内置小齿评测入口已从 UI 移除，夹具回归在 `story_voice_test.dart`。
void main() {
  Future<SettingsStore> loadSettings() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    return SettingsStore.load(prefs);
  }

  Widget app(SettingsStore store) => ProviderScope(
    overrides: [settingsStoreProvider.overrideWithValue(store)],
    child: const MaterialApp(
      home: Scaffold(body: SingleChildScrollView(child: StorySettingsTile())),
    ),
  );

  testWidgets('设置页不再出现小齿评测入口', (WidgetTester tester) async {
    final SettingsStore store = await loadSettings();
    await tester.pumpWidget(app(store));
    await tester.pumpAndSettle();
    expect(find.text('跑小齿评测'), findsNothing);
    expect(find.textContaining('小齿评测'), findsNothing);
    expect(find.text('文游模式'), findsOneWidget);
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
