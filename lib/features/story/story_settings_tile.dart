/// Keepsake（留声）— 设置页「文游（可选）」分区的入口行。
///
/// 文游是 **App 里的独立可选插件**（见 `docs/story-plugin-2026-12-10.md`）：
/// - 默认关；关闭时零副作用（不建文件、不读写 brain）；
/// - 数据独立存储（`<应用支持目录>/wenyou/story.json`），只读 brain 的窄接口；
/// - 只在叙事态使用信念/词汇，不把角色说法当事实写进大脑。
///
/// 本 widget 只负责三件事（设置页分区标题与插入位置由设置页负责）：
///   1. 「文游模式」开关：读写 [Settings.storyModeEnabled]（现有 Settings 机制）；
///   2. 「打开文游」入口：进入 `StoryScreen`（关闭时置灰）；
///   3. 「跑小齿评测」入口：显示内置夹具的 pass rate（5 情境 × 3 候选首句）。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:keepsake/core/settings.dart';
import 'package:keepsake/core/story/story_extract_trigger.dart';
import 'package:keepsake/core/story/story_voice.dart';
import 'package:keepsake/core/story/story_voice_fixture.dart';

import 'story_screen.dart';

/// 设置页「文游（可选）」一行的入口（开关 + 打开文游 + 小齿评测）。
class StorySettingsTile extends ConsumerWidget {
  const StorySettingsTile({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final Settings settings = ref.watch(settingsProvider);
    final bool enabled = settings.storyModeEnabled;
    final WenyouFixtureReport report = builtinWenyouVoiceReport;
    final String teethSummary =
        '${report.passRateText} · 判定一致 ${report.matched}/${report.candidates}';

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        SwitchListTile(
          secondary: const Icon(Icons.theater_comedy_outlined),
          title: const Text('文游模式'),
          subtitle: Text(
            enabled
                ? '已开启：数据存在独立目录（wenyou/story.json），只读大脑、不回写'
                : '默认关闭：不建文件、不读大脑；打开后才会启用剧情/信念/词汇',
          ),
          value: enabled,
          onChanged: (bool value) =>
              ref.read(settingsProvider.notifier).setStoryModeEnabled(value),
        ),
        ListTile(
          leading: const Icon(Icons.movie_filter_outlined),
          title: const Text('打开文游'),
          subtitle: Text(
            enabled ? '剧情列表 / 演员卡 / 信念 / 词汇 / 声音检查' : '先在上一行打开「文游模式」',
          ),
          trailing: const Icon(Icons.chevron_right),
          enabled: enabled,
          onTap: enabled
              ? () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (BuildContext context) => const StoryScreen(),
                  ),
                )
              : null,
        ),
        ListTile(
          leading: const Icon(Icons.science_outlined),
          title: const Text('跑小齿评测'),
          subtitle: Text('内置夹具：$teethSummary'),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => showWenyouTeethDialog(context, report),
        ),
        ListTile(
          leading: const Icon(Icons.auto_awesome_outlined),
          title: const Text('自动抽取候选'),
          subtitle: Text(_extractSubtitle(settings)),
          trailing: DropdownButton<String>(
            value: _extractModeKey(settings),
            underline: const SizedBox.shrink(),
            items: <DropdownMenuItem<String>>[
              for (final MapEntry<String, String> entry in _extractModeItems(
                settings,
              ).entries)
                DropdownMenuItem<String>(
                  value: entry.key,
                  child: Text(entry.value),
                ),
            ],
            onChanged: enabled
                ? (String? value) {
                    if (value == null) return;
                    _applyExtractMode(ref, value);
                  }
                : null,
          ),
        ),
      ],
    );
  }
}

/// 当前「自动抽取候选」下拉值：`off` / `fixed5` / `adaptive5`。
String _extractModeKey(Settings settings) {
  final int rounds = settings.storyExtractEveryNRounds;
  if (rounds <= 0) return 'off';
  final String prefix = settings.storyExtractPolicy == StoryExtractPolicy.fixed
      ? 'fixed'
      : 'adaptive';
  return '$prefix$rounds';
}

/// 下拉里出现的轮数：常用 3/5/10 + 当前值（兼容旧数据里的任意 1..20）。
List<int> _extractRounds(Settings settings) {
  final Set<int> values = <int>{
    3,
    5,
    10,
    if (settings.storyExtractEveryNRounds > 0)
      settings.storyExtractEveryNRounds,
  };
  return values.toList()..sort();
}

/// 下拉项：关闭 + 固定轮数 + 自适应（轮数 = 最长兜底间隔）。
Map<String, String> _extractModeItems(Settings settings) {
  final Map<String, String> items = <String, String>{'off': '关闭'};
  for (final int rounds in _extractRounds(settings)) {
    items['fixed$rounds'] = '固定 $rounds 轮';
  }
  for (final int rounds in _extractRounds(settings)) {
    items['adaptive$rounds'] = '自适应 $rounds 轮';
  }
  return items;
}

String _extractSubtitle(Settings settings) {
  final int rounds = settings.storyExtractEveryNRounds;
  if (rounds <= 0) return '已关闭：叙事态不会调用模型抽信念/词汇';
  if (settings.storyExtractPolicy == StoryExtractPolicy.fixed) {
    return '固定：每 $rounds 轮叙事抽一次（只进待批准列表，失败静默）';
  }
  return '自适应：按信息新颖度触发（最短隔 2 轮、最长 $rounds 轮兜底）；'
      '候选只进待批准列表';
}

void _applyExtractMode(WidgetRef ref, String key) {
  final SettingsController controller = ref.read(settingsProvider.notifier);
  if (key == 'off') {
    controller.setStoryExtractEveryNRounds(0);
    return;
  }
  final bool fixed = key.startsWith('fixed');
  final int rounds =
      int.tryParse(key.replaceFirst(RegExp(r'^(fixed|adaptive)'), '')) ?? 5;
  controller.setStoryExtractPolicy(
    fixed ? StoryExtractPolicy.fixed : StoryExtractPolicy.adaptive,
  );
  controller.setStoryExtractEveryNRounds(rounds);
}
