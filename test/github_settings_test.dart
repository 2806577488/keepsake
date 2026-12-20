import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/diagnostics_log.dart';
import 'package:keepsake/core/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const token = 'ghp_1234567890abcdefghijklmnopqrstuvwxyz';

  test('Settings.githubToken：默认空、copyWith/清空、JSON 往返、相等性与 hashCode', () {
    const defaults = Settings();
    expect(defaults.githubToken, '');

    final withToken = defaults.copyWith(githubToken: token);
    expect(withToken.githubToken, token);
    expect(withToken, isNot(defaults));
    expect(withToken.hashCode, isNot(defaults.hashCode));

    final decoded = jsonDecode(jsonEncode(withToken.toJson())) as Map;
    final restored = Settings.fromJson(Map<String, Object?>.from(decoded));
    expect(restored.githubToken, token);
    expect(restored, withToken);
    expect(restored.hashCode, withToken.hashCode);

    final cleared = withToken.copyWith(githubToken: '');
    expect(cleared.githubToken, '');
    expect(cleared, defaults);

    // toString 绝不能包含 token（诊断/日志会打印它）。
    expect(withToken.toString(), isNot(contains(token)));
  });

  test('旧版设置 JSON 缺少 github_token：默认空，不崩', () {
    final legacy = Settings.fromJson(<String, Object?>{
      'provider_id': 'p1',
      'default_model': 'deepseek-flash',
    });
    expect(legacy.githubToken, '');

    final fromCamel = Settings.fromJson(<String, Object?>{
      'githubToken': '  $token  ',
    });
    expect(fromCamel.githubToken, token);
  });

  test('SettingsController.setGithubToken：trim、落盘、可清除', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    final prefs = await SharedPreferences.getInstance();
    final store = await SettingsStore.load(prefs);
    final container = ProviderContainer(
      overrides: [settingsStoreProvider.overrideWithValue(store)],
    );
    addTearDown(container.dispose);

    expect(container.read(settingsProvider).githubToken, '');
    await container
        .read(settingsProvider.notifier)
        .setGithubToken('  $token  ');
    expect(store.value.githubToken, token);
    expect(prefs.getString(SettingsStore.prefsKey), contains('"github_token"'));

    // 重新从 SharedPreferences 加载：Token 保留。
    final reloaded = await SettingsStore.load(prefs);
    expect(reloaded.value.githubToken, token);

    await container.read(settingsProvider.notifier).setGithubToken('');
    expect(store.value.githubToken, '');
    final cleared = await SettingsStore.load(prefs);
    expect(cleared.value.githubToken, '');
  });

  test('DiagnosticsLog.redact 遮盖 classic / fine-grained GitHub Token', () {
    final classic = DiagnosticsLog.redact('Bearer $token and token=$token');
    expect(classic, isNot(contains(token)));
    expect(classic, contains('Bearer ***'));

    const fine = 'github_pat_11ABCDEFG_0123456789abcdefghijklmnopqrstuv';
    final fineRedacted = DiagnosticsLog.redact('use $fine here');
    expect(fineRedacted, isNot(contains(fine)));
    expect(fineRedacted, contains('***'));
  });
}
