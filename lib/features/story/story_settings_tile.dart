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
          subtitle: Text(
            settings.storyExtractEveryNRounds <= 0
                ? '已关闭：叙事态不会调用模型抽信念/词汇'
                : '每 ${settings.storyExtractEveryNRounds} 轮叙事抽一次（只进待批准列表，失败静默）',
          ),
          trailing: DropdownButton<int>(
            value: settings.storyExtractEveryNRounds,
            underline: const SizedBox.shrink(),
            items: const <DropdownMenuItem<int>>[
              DropdownMenuItem<int>(value: 0, child: Text('关闭')),
              DropdownMenuItem<int>(value: 3, child: Text('每 3 轮')),
              DropdownMenuItem<int>(value: 5, child: Text('每 5 轮')),
              DropdownMenuItem<int>(value: 10, child: Text('每 10 轮')),
            ],
            onChanged: enabled
                ? (int? value) {
                    if (value == null) return;
                    ref
                        .read(settingsProvider.notifier)
                        .setStoryExtractEveryNRounds(value);
                  }
                : null,
          ),
        ),
      ],
    );
  }
}
