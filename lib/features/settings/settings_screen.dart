/// Keepsake（留声）— 设置页。
///
/// 依据：`dart-symbols.md`（`features/settings/settings_screen.dart`：
/// `SettingsScreen` / `_SettingsScreenState` / `_AboutTile` / `_AboutTileState` /
/// `_SectionTitle` / `_system`）、`ui-strings.txt` §5/§8（全部原文文案）、
/// `next-steps.md` §2。
///
/// 分区（自上而下）：
/// 1. **AI 平台**：`ProviderSection`（增删改 / 预设 / `/models` / 当前平台）；
/// 2. **对话默认**：系统提示词、上下文预算、思考强度、深度思考、联网搜索、
///    联网方式（服务端免费 / 外部 API）；
/// 3. **用量**：`TotalUsageTile`（全局累计 + 重置）、`PerSessionUsageTile`
///    （每个对话的占用）、`BalanceTile`（DeepSeek 官方余额）、`ContextWindowTile`
///    （模型上下文窗口，用于计算对话占用率）；
/// 4. **外观**：主题（跟随系统 / 浅色 / 深色，`Settings.themeMode`）；
/// 5. **后台任务**：导入进度（`importProgressProvider`）+ 补建角色卡进度
///    （`cardBackfillProvider`）+ 清理孤立角色卡进度（`cardCleanupProvider`），
///    只显示不启动（启动按钮在「数据维护」区）；
/// 6. **数据**：「数据全部存在本机」+ 导入历史对话 + 导出备份；
/// 7. **数据维护**：修复会话数据 / 清理孤立角色卡（v3.3 §2.3，无问题时整块不显示）；
/// 8. **关于**：`Keepsake（留声）` + 版本号（package_info_plus）。
///
/// 对话页只保留「本会话」用量条（`features/chat/session_usage_bar.dart`），
/// 不再出现全局总计条。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import 'package:keepsake/core/brain/brain_service.dart';
import 'package:keepsake/core/brain/brain_competence.dart';
import 'package:keepsake/core/brain/brain_types.dart';
import 'package:keepsake/core/characters/card_backfill_task.dart';
import 'package:keepsake/core/characters/card_cleanup_task.dart';
import 'package:keepsake/core/diagnostics_log.dart';
import 'package:keepsake/core/import/import_task.dart';
import 'package:keepsake/core/providers.dart';
import 'package:keepsake/core/search/search_config.dart';
import 'package:keepsake/core/skins.dart' show Skin, keepsakeSkins, skinById;
import 'package:keepsake/core/theme.dart'
    show KeepsakeSkinColors, KeepsakeTheme;
import 'package:keepsake/core/ui/dialog_multiline_field.dart';
import 'package:keepsake/core/update/update_service.dart';
import 'package:keepsake/features/settings/export_tile.dart';
import 'package:keepsake/features/story/story_settings_tile.dart';
import 'package:keepsake/features/sessions/delete_task.dart';
import 'package:keepsake/features/settings/brain_layers_screen.dart';
import 'package:keepsake/features/settings/data_maintenance_section.dart';
import 'package:keepsake/features/settings/diagnostics_tile.dart';
import 'package:keepsake/features/settings/import_tile.dart';
import 'package:keepsake/features/settings/characters_screen.dart';
import 'package:keepsake/features/settings/provider_section.dart';
import 'package:keepsake/features/settings/usage_section.dart';
import 'package:keepsake/features/settings/usage_total_tile.dart';

import '../../core/ui/toast.dart';

/// 设置页。
class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  // -------------------------------------------------------------------------
  // 系统提示词
  // -------------------------------------------------------------------------

  Future<void> _system() async {
    final settings = ref.read(settingsProvider);
    final controller = TextEditingController(text: settings.systemPrompt);
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        // 为什么：对话框圆角与按钮高度取皮肤 token（A/H 24、E 14；按钮 38），
        // 换皮肤时弹层形态跟着变，不用改这份代码。
        final s = KeepsakeSkinColors.of(dialogContext);
        return AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: s.rSheet),
          // v0.4.62：键盘弹起时弹层整体可滚，输入框固定高度内部滚动。
          scrollable: true,
          title: const Text('系统提示词'),
          content: SizedBox(
            width: _dialogWidth(dialogContext),
            child: DialogMultilineField(
              controller: controller,
              hintText: '留空则使用默认提示词',
            ),
          ),
          actions: [
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () =>
                  Navigator.of(dialogContext).pop(controller.text.trim()),
              child: const Text('保存'),
            ),
          ],
        );
      },
    );
    // 不在这里 dispose：对话框退场动画期间 TextField 仍挂着 listener，
    // 提前 dispose 会触发 framework 断言（真机红屏）。控制器很小，交给 GC。
    if (result == null || !mounted) return;
    await ref.read(settingsProvider.notifier).setSystemPrompt(result);
    _toast(result.isEmpty ? '已恢复默认提示词' : '系统提示词已保存');
  }

  // -------------------------------------------------------------------------
  // 专业规范（v0.4.35，移植自 dsh-brain 的规范层）
  // -------------------------------------------------------------------------

  /// 弹层内容宽度：按屏幕收窄（360dp 手机上固定 520 会横向溢出）。
  double _dialogWidth(BuildContext context, {double max = 480}) {
    final available = MediaQuery.sizeOf(context).width - 56;
    if (available < 240) return 240;
    return available > max ? max : available;
  }

  Future<void> _specialty() async {
    final settings = ref.read(settingsProvider);
    final controller = TextEditingController(text: settings.specialtyRules);
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        final s = KeepsakeSkinColors.of(dialogContext);
        return AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: s.rSheet),
          // v0.4.62：键盘弹起时弹层整体可滚，输入框固定高度内部滚动。
          scrollable: true,
          title: const Text('专业规范'),
          content: SizedBox(
            width: _dialogWidth(dialogContext),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '这个领域的规矩：该做什么、不该做什么、什么时候让人去线下确认。'
                  '会追加在系统提示词之后，每条一行。',
                  style: Theme.of(dialogContext).textTheme.bodySmall,
                ),
                const SizedBox(height: 10),
                DialogMultilineField(controller: controller, hintText: '每行一条'),
                const SizedBox(height: 8),
                Text(
                  '示例：\n'
                  '- 先问清症状与病程，再谈辨证\n'
                  '- 不给具体剂量，只讲配伍思路\n'
                  '- 涉及急症一律建议就医',
                  style: Theme.of(dialogContext).textTheme.bodySmall
                      ?.copyWith(color: s.c.onV),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () =>
                  Navigator.of(dialogContext).pop(controller.text.trim()),
              child: const Text('保存'),
            ),
          ],
        );
      },
    );
    if (result == null || !mounted) return;
    await ref.read(settingsProvider.notifier).setSpecialtyRules(result);
    _toast(result.isEmpty ? '已关闭专业规范' : '专业规范已保存');
  }

  // -------------------------------------------------------------------------
  // 实体字段抽取（v0.4.39：轮数可改、0 = 关闭）
  // -------------------------------------------------------------------------

  Future<void> _entityExtract() async {
    final settings = ref.read(settingsProvider);
    final controller = TextEditingController(
      text: '${settings.entityExtractEveryRounds}',
    );
    final result = await showDialog<int>(
      context: context,
      builder: (dialogContext) {
        final s = KeepsakeSkinColors.of(dialogContext);
        return AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: s.rSheet),
          title: const Text('实体字段抽取'),
          content: SizedBox(
            width: _dialogWidth(dialogContext, max: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '每 N 轮让模型抽一次「主诉 / 辨证 / 处方」这类字段。'
                  '填 0 关闭（只保留规则抽取，不花 token）。',
                  style: Theme.of(dialogContext).textTheme.bodySmall,
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: controller,
                  autofocus: true,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '轮数（0 = 关闭）',
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(
                int.tryParse(controller.text.trim()) ??
                    settings.entityExtractEveryRounds,
              ),
              child: const Text('保存'),
            ),
          ],
        );
      },
    );
    if (result == null || !mounted) return;
    await ref
        .read(settingsProvider.notifier)
        .setEntityExtractEveryRounds(result);
    _toast(result <= 0 ? '已关闭实体字段抽取' : '每 $result 轮抽取一次');
  }

  // -------------------------------------------------------------------------
  // 上下文预算
  // -------------------------------------------------------------------------

  Future<void> _contextBudget() async {
    final settings = ref.read(settingsProvider);
    final current = settings.contextKeepRounds;
    final controller = TextEditingController(
      text: current > 0 ? '$current' : '',
    );
    final result = await showDialog<int>(
      context: context,
      builder: (dialogContext) {
        final s = KeepsakeSkinColors.of(dialogContext);
        return AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: s.rSheet),
          title: const Text('上下文预算'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: controller,
                autofocus: true,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: '保留最近 N 轮',
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (value) =>
                    Navigator.of(dialogContext).pop(_parseRounds(value)),
              ),
              const SizedBox(height: 8),
              Text(
                '填 0 表示不限制（全部历史）',
                // 为什么：说明文字是次要信息，用皮肤 onV 而不是主题默认次色。
                style: Theme.of(dialogContext).textTheme.bodySmall
                    ?.copyWith(color: s.c.onV),
              ),
            ],
          ),
          actions: [
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () =>
                  Navigator.of(dialogContext)
                      .pop(_parseRounds(controller.text)),
              child: const Text('保存'),
            ),
          ],
        );
      },
    );
    // 同上：退场动画期间不 dispose。
    if (result == null || !mounted) return;
    await ref.read(settingsProvider.notifier).setContextKeepRounds(result);
  }

  static int _parseRounds(String raw) {
    final parsed = int.tryParse(raw.trim()) ?? 0;
    return parsed < 0 ? 0 : parsed;
  }

  // -------------------------------------------------------------------------
  // 联网方式（服务端免费 / 外部 API）
  // -------------------------------------------------------------------------

  /// 打开「联网方式」弹层；保存时整包写回 [WebSearchConfig]。
  Future<void> _webSearchMode() async {
    final current = ref.read(settingsProvider).webSearch;
    final result = await showDialog<WebSearchConfig>(
      context: context,
      builder: (dialogContext) => _WebSearchDialog(initial: current),
    );
    // 和上面两个弹层一致：不在这里做任何 dispose，交给弹层自身。
    if (result == null || !mounted) return;
    await ref.read(settingsProvider.notifier).setWebSearch(result);
    _toast(result.isExternal ? '已切换到外部 API 联网' : '已切换到服务端免费联网');
  }

  /// 设置/清除可选的 GitHub PAT（只用于 GitHub 读取工具）。
  Future<void> _githubToken() async {
    final current = ref.read(settingsProvider).githubToken;
    final result = await showDialog<String>(
      context: context,
      builder: (_) => _GithubTokenDialog(initial: current),
    );
    if (result == null || !mounted) return;
    final next = result.trim();
    final hadToken = current.trim().isNotEmpty;
    await ref.read(settingsProvider.notifier).setGithubToken(next);
    _toast(
      next.isNotEmpty
          ? 'GitHub 访问令牌已保存'
          : (hadToken ? '已清除 GitHub 访问令牌' : 'GitHub 访问令牌未设置'),
    );
  }

  // -------------------------------------------------------------------------
  // 清空记忆数据（危险操作）
  // -------------------------------------------------------------------------

  Future<void> _clearMemory() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final s = KeepsakeSkinColors.of(dialogContext);
        return AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: s.rSheet),
          title: const Text('清空记忆数据'),
          content: const Text(
            '会清空整理出的记忆、情绪、人格数据，'
            '聊天原文全部保留（对话记录不受影响）。此操作不可撤销。',
          ),
          actions: [
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              // 为什么：危险操作统一用皮肤的错误容器底 + 容器前景，
              // 写死 colorScheme.error 在 E 的纸面上偏艳。
              style: FilledButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
                backgroundColor: s.c.errBg,
                foregroundColor: s.c.onErrBg,
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('清空'),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) return;
    try {
      await ref.read(brainServiceProvider).clearAll();
      _toast('记忆数据已清空');
    } catch (error) {
      _toast('清空失败：$error');
    }
  }

  // -------------------------------------------------------------------------
  // 思考强度
  // -------------------------------------------------------------------------

  Future<void> _thinkingLevel() async {
    final settings = ref.read(settingsProvider);
    final level = await showDialog<ThinkingLevel>(
      context: context,
      builder: (dialogContext) {
        // 为什么：弹层圆角走 s.rSheet（A/H 24、E 14）。
        final s = KeepsakeSkinColors.of(dialogContext);
        return SimpleDialog(
          shape: RoundedRectangleBorder(borderRadius: s.rSheet),
          title: const Text('思考强度'),
          children: [
            SimpleDialogOption(
              onPressed: () =>
                  Navigator.of(dialogContext).pop(ThinkingLevel.low),
              child: _optionRow(
                dialogContext,
                ThinkingLevel.low,
                settings.thinkingLevel == ThinkingLevel.low,
                '更快、更省，适合日常问答',
              ),
            ),
            SimpleDialogOption(
              onPressed: () =>
                  Navigator.of(dialogContext).pop(ThinkingLevel.medium),
              child: _optionRow(
                dialogContext,
                ThinkingLevel.medium,
                settings.thinkingLevel == ThinkingLevel.medium,
                '默认，平衡速度与推理',
              ),
            ),
            SimpleDialogOption(
              onPressed: () =>
                  Navigator.of(dialogContext).pop(ThinkingLevel.high),
              child: _optionRow(
                dialogContext,
                ThinkingLevel.high,
                settings.thinkingLevel == ThinkingLevel.high,
                '给更多思考预算，适合难题/写作',
              ),
            ),
          ],
        );
      },
    );
    if (level == null || !mounted) return;
    await ref.read(settingsProvider.notifier).setThinkingLevel(level);
  }

  Widget _optionRow(
    BuildContext context,
    ThinkingLevel level,
    bool selected,
    String description,
  ) {
    // 为什么：选中只换颜色（selBar / ov），图标尺寸用 s.iconSize —— 两种状态
    // 占位完全一致，行不会因为选中而位移。
    final s = KeepsakeSkinColors.of(context);
    return Row(
      children: [
        _RadioDot(selected: selected, skin: s),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                level.label,
                style: Theme.of(context).textTheme.bodyLarge
                    ?.copyWith(fontSize: s.fsBody),
              ),
              Text(
                description,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(fontSize: s.fsSub, color: s.c.onV),
              ),
            ],
          ),
        ),
      ],
    );
  }

  // -------------------------------------------------------------------------
  // 主题
  // -------------------------------------------------------------------------

  Future<void> _themeMode() async {
    final settings = ref.read(settingsProvider);
    final mode = await showDialog<ThemeMode>(
      context: context,
      builder: (dialogContext) {
        final s = KeepsakeSkinColors.of(dialogContext);
        return SimpleDialog(
          shape: RoundedRectangleBorder(borderRadius: s.rSheet),
          title: const Text('主题'),
          children: [
            _themeOption(
              dialogContext,
              ThemeMode.system,
              '跟随系统',
              settings.themeMode == ThemeMode.system,
            ),
            _themeOption(
              dialogContext,
              ThemeMode.light,
              '浅色',
              settings.themeMode == ThemeMode.light,
            ),
            _themeOption(
              dialogContext,
              ThemeMode.dark,
              '深色',
              settings.themeMode == ThemeMode.dark,
            ),
          ],
        );
      },
    );
    if (mode == null || !mounted) return;
    await ref.read(settingsProvider.notifier).setThemeMode(mode);
  }

  Widget _themeOption(
    BuildContext context,
    ThemeMode value,
    String label,
    bool selected,
  ) {
    // 为什么：分段式选中态只允许改颜色，图标尺寸两种状态一致（s.iconSize）。
    final s = KeepsakeSkinColors.of(context);
    return SimpleDialogOption(
      onPressed: () => Navigator.of(context).pop(value),
      child: Row(
        children: [
          _RadioDot(selected: selected, skin: s),
          const SizedBox(width: 12),
          Text(
            label,
            style: Theme.of(context).textTheme.bodyLarge
                ?.copyWith(fontSize: s.fsBody),
          ),
        ],
      ),
    );
  }

  void _toast(String message) {
    showTopToast(context, message);
  }

  // -------------------------------------------------------------------------
  // v2.3.5（P0.5）：U 层（设备级用户档案）
  //
  // 这是"这台设备的主人是谁 + 硬安全信息"，跨所有角色共享。
  // **自动抽取永远不写这里**；只有用户在这个页面显式填写会写。
  // 安全字段（过敏/禁忌/医疗警告/紧急联系人）强制 共享+固定注入，不能关闭。
  // -------------------------------------------------------------------------

  String _userProfileSubtitle(UserProfileEntry? entry) {
    if (entry == null || entry.value.trim().isEmpty) {
      return '未填写（点按填写）';
    }
    final flags = <String>[
      if (entry.safety == 1) '安全',
      if (entry.pinned == 1) '固定注入',
      if (entry.shareable == 1) '跨角色共享',
      if (entry.confirmed == 1) '已确认' else '推断',
    ];
    return '${entry.value}（${flags.join(' · ')}）';
  }

  Future<void> _userProfile() async {
    final service = BrainService(ref.read(databaseProvider));
    List<UserProfileEntry> rows;
    try {
      rows = await service.userProfile();
    } catch (_) {
      rows = const <UserProfileEntry>[];
    }
    if (!mounted) return;
    final byField = <String, UserProfileEntry>{
      for (final row in rows) row.field: row,
    };
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final s = KeepsakeSkinColors.of(dialogContext);
        final theme = Theme.of(dialogContext);
        return AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: s.rSheet),
          title: const Text('设备级用户档案'),
          content: SizedBox(
            width: _dialogWidth(dialogContext),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '这台设备的"你"：跨所有角色共享。'
                    '安全字段（过敏 / 禁忌 / 医疗警告 / 紧急联系人）强制共享、'
                    '固定注入，不能关闭。自动整理永远不会写入这里。',
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 8),
                  for (final field in kUserProfileFields)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(kUserProfileLabels[field] ?? field),
                      subtitle: Text(
                        _userProfileSubtitle(byField[field]),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: const Icon(Icons.edit_outlined, size: 18),
                      onTap: () async {
                        final saved = await _editUserProfileField(
                          service,
                          field,
                          byField[field],
                        );
                        if (!dialogContext.mounted) return;
                        Navigator.of(dialogContext).pop();
                        if (saved && mounted) await _userProfile();
                      },
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('关闭'),
            ),
          ],
        );
      },
    );
  }

  Future<bool> _editUserProfileField(
    BrainService service,
    String field,
    UserProfileEntry? current,
  ) async {
    final safetyField = kUserProfileSafetyFields.contains(field);
    final controller = TextEditingController(text: current?.value ?? '');
    var shareable = safetyField || (current?.shareable ?? 1) == 1;
    final result = await showDialog<({String value, bool shareable})>(
      context: context,
      builder: (dialogContext) {
        final s = KeepsakeSkinColors.of(dialogContext);
        return StatefulBuilder(
          builder: (context, setLocal) => AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: s.rSheet),
            title: Text(kUserProfileLabels[field] ?? field),
            content: SizedBox(
              width: _dialogWidth(dialogContext, max: 420),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: controller,
                    autofocus: true,
                    decoration: InputDecoration(
                      hintText: kUserProfileLabels[field] ?? field,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('记入所有角色（共享）'),
                    subtitle: Text(
                      safetyField
                          ? '安全字段强制共享，不能关闭'
                          : '关闭后只留在这台设备的档案里，不注入任何角色的对话',
                    ),
                    value: shareable,
                    onChanged: safetyField
                        ? null
                        : (value) => setLocal(() => shareable = value),
                  ),
                  if (safetyField)
                    Text(
                      '安全字段（过敏/禁忌/医疗警告/紧急联系人）会自动固定注入、'
                      '不参与预算裁剪。',
                      style: Theme.of(dialogContext).textTheme.bodySmall,
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                style: TextButton.styleFrom(
                  minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
                ),
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('取消'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
                ),
                onPressed: () => Navigator.of(dialogContext)
                    .pop((value: controller.text.trim(), shareable: shareable)),
                child: const Text('保存'),
              ),
            ],
          ),
        );
      },
    );
    if (result == null || !mounted) return false;
    if (result.value.isEmpty) {
      _toast('未填写，已跳过');
      return false;
    }
    try {
      final out = await service.setUserProfile(
        field: field,
        value: result.value,
        shareable: safetyField ? true : result.shareable,
      );
      if (!out.ok) {
        _toast('保存失败：${out.reason ?? '未知原因'}');
        return false;
      }
      _toast('已保存${kUserProfileLabels[field] ?? field}');
      return true;
    } catch (error) {
      _toast('保存失败：$error');
      return false;
    }
  }

  // -------------------------------------------------------------------------
  // v2.3.6（P0.6）：能力档案 K（用户级）+ 三级护栏
  //
  // 铁律（与设置项无关，写死在 brain 层）：硬安全（剂量上下限/配伍红线/U 层过敏禁忌）
  // 不随能力档位变；不可逆动作永远要确认；**不提供"拒绝"档**。
  // 证据只能把档位抬到"熟手"，专家必须用户在这里显式声明。
  // -------------------------------------------------------------------------

  String _competenceExplainText(CompetenceExplain explain) {
    final parts = explain.breakdown.components.entries
        .where((entry) => entry.value.abs() > 0.0001)
        .map((entry) => '${entry.key} ${entry.value.toStringAsFixed(2)}')
        .toList(growable: false);
    final declared = explain.declared ?? 'auto';
    final override = explain.overriddenByDeclaration ? ' · 声明覆盖' : '';
    return 'E=${explain.evidence.toStringAsFixed(3)} · 声明=$declared$override'
        ' · 分项：${parts.isEmpty ? '无（沉默不计分）' : parts.join('，')}'
        ' · decay=${explain.breakdown.decay.toStringAsFixed(2)}'
        '（未用 ${explain.breakdown.daysIdle.toStringAsFixed(1)} 天，半衰期 180 天）'
        ' · 术语密度=heuristic';
  }

  Future<void> _competence() async {
    final service = BrainService(ref.read(databaseProvider));
    List<CompetenceExplain> rows;
    List<GuardrailLogEntry> logs;
    try {
      rows = await service.competenceList();
      logs = await service.guardrailLog(limit: 5);
    } catch (_) {
      rows = const <CompetenceExplain>[];
      logs = const <GuardrailLogEntry>[];
    }
    if (rows.isEmpty) {
      try {
        rows = <CompetenceExplain>[await service.competenceOf()];
      } catch (_) {}
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        final s = KeepsakeSkinColors.of(dialogContext);
        final theme = Theme.of(dialogContext);
        return AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: s.rSheet),
          title: const Text('能力档位（设备级）'),
          content: SizedBox(
            width: _dialogWidth(dialogContext),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '能力是**用户级**的（不随角色卡变）。证据最多把档位抬到"熟手"，'
                    '专家只能由你声明。档位只改说明深度/是否要一句确认；'
                    '硬安全（剂量上限、配伍禁忌、过敏禁忌）与档位无关，命中一律提示；'
                    '不提供"拒绝"档。每轮按用户消息自动匹配已声明的域；'
                    '匹配不到时用 general。',
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 8),
                  for (final explain in rows)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        '${explain.domain} · ${explain.levelLabel}'
                        '（${kGuardrailTierLabels[tierOfCompetenceLevel(explain.level)] ?? ''}）',
                      ),
                      subtitle: Text(
                        _competenceExplainText(explain),
                        style: theme.textTheme.bodySmall,
                      ),
                      trailing: const Icon(Icons.tune, size: 18),
                      onTap: () async {
                        final saved = await _declareCompetence(
                          service,
                          explain.domain,
                          explain.declared,
                        );
                        if (!dialogContext.mounted) return;
                        Navigator.of(dialogContext).pop();
                        if (saved && mounted) await _competence();
                      },
                    ),
                  const Divider(height: 16),
                  TextButton.icon(
                    icon: const Icon(Icons.add, size: 18),
                    label: const Text('声明其他域的档位'),
                    onPressed: () async {
                      final saved = await _declareNewCompetenceDomain(service);
                      if (!dialogContext.mounted) return;
                      Navigator.of(dialogContext).pop();
                      if (saved && mounted) await _competence();
                    },
                  ),
                  Text('最近护栏评估', style: theme.textTheme.titleSmall),
                  const SizedBox(height: 4),
                  if (logs.isEmpty)
                    Text(
                      '还没有评估记录（每轮对话会评估一次）。',
                      style: theme.textTheme.bodySmall,
                    )
                  else
                    for (final log in logs)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 2),
                        child: Text(
                          '· ${log.domain} / ${kCompetenceLevelLabels[log.level] ?? log.level ?? '?'}'
                          '（${kGuardrailTierLabels[log.tier] ?? log.tier ?? '?'}）'
                          ' · ${log.action == 'confirm' ? '等确认' : '直接给'}'
                          '${log.hardChecks.isEmpty ? '' : ' · 硬检查 ${log.hardChecks.length} 条：${log.hardChecks.first.message}'}',
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('关闭'),
            ),
          ],
        );
      },
    );
  }

  Future<bool> _declareCompetence(
    BrainService service,
    String domain,
    String? currentDeclared,
  ) async {
    final picked = await _pickCompetenceLevel(domain, currentDeclared);
    if (picked == null) return false;
    try {
      await service.setCompetenceLevel(domain, picked);
      _toast(
        '已设置 $domain：${picked == 'auto' ? '按证据' : kCompetenceLevelLabels[picked]}',
      );
      return true;
    } catch (error) {
      _toast('设置失败：$error');
      return false;
    }
  }

  Future<bool> _declareNewCompetenceDomain(BrainService service) async {
    final controller = TextEditingController();
    final domain = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        shape: RoundedRectangleBorder(
          borderRadius: KeepsakeSkinColors.of(dialogContext).rSheet,
        ),
        title: const Text('能力域'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '例：中医 / 法律 / 健身',
            helperText: '会把消息关键词自动匹配到这个域；常用域有内置关键词',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.of(dialogContext).pop(controller.text.trim()),
            child: const Text('下一步'),
          ),
        ],
      ),
    );
    if (domain == null || domain.isEmpty || !mounted) return false;
    return _declareCompetence(service, normalizeCompetenceDomain(domain), null);
  }

  Future<String?> _pickCompetenceLevel(
    String domain,
    String? currentDeclared,
  ) async {
    final current = currentDeclared ?? 'auto';
    return showDialog<String>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        shape: RoundedRectangleBorder(
          borderRadius: KeepsakeSkinColors.of(dialogContext).rSheet,
        ),
        title: Text('$domain 按什么水平对待？'),
        children: <Widget>[
          for (final option in <({String value, String label, String hint})>[
            (value: 'auto', label: '按证据（auto）', hint: '证据最多到"熟手"'),
            (value: 'novice', label: '新手', hint: '说明档：附依据与禁忌，建议复核'),
            (value: 'practitioner', label: '熟手', hint: '提示档：标出不寻常处，等一句确认'),
            (value: 'expert', label: '专家', hint: '跟随档：直接给结论；硬安全仍不跳过'),
          ])
            SimpleDialogOption(
              onPressed: () => Navigator.of(dialogContext).pop(option.value),
              child: ListTile(
                contentPadding: EdgeInsets.zero,
                title: Row(
                  children: [
                    Expanded(child: Text(option.label)),
                    if (option.value == current)
                      const Icon(Icons.check, size: 18),
                  ],
                ),
                subtitle: Text(option.hint),
              ),
            ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------------------
  // 配色方案（皮肤注册表；加皮肤只改 core/skins.dart）
  // -------------------------------------------------------------------------

  /// 配色方案选择弹层（UI 规格 v1.1 §0）。
  ///
  /// 列表完全由 [keepsakeSkins] 渲染：色块来自 `Skin.swatches`，名称/说明来自
  /// `Skin.name` / `Skin.description` —— **这里没有写死三套**，新增皮肤 =
  /// 往注册表追加一条数据。
  Future<void> _skinPicker() async {
    final current = skinById(ref.read(settingsProvider).skinId);
    // 为什么：底部弹层只圆上两角（s.rSheetTop），底色取皮肤 surface，
    // 这样 E 的纸面与 A/H 的浅底都不会露出默认 surfaceContainerLow。
    final s = KeepsakeSkinColors.of(context);
    final picked = await showModalBottomSheet<Skin>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.5),
      isScrollControlled: true,
      backgroundColor: s.c.surface,
      shape: RoundedRectangleBorder(borderRadius: s.rSheetTop),
      builder: (sheetContext) {
        final theme = Theme.of(sheetContext);
        return SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.only(bottom: 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Center(
                  child: Container(
                    margin: const EdgeInsets.only(top: 8, bottom: 4),
                    width: 32,
                    height: 4,
                    decoration: BoxDecoration(
                      // 抓手是胶囊，圆角走 s.rPill（不再写死 2）。
                      color: s.c.ov,
                      borderRadius: s.rPill,
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 6, 20, 12),
                  child: Text(
                    '配色方案',
                    style: theme.textTheme.titleLarge?.copyWith(
                      // 标题字号 / 字重 / 字距全部来自皮肤（H 更重、E 有字距）。
                      fontSize: s.fsTitle,
                      fontWeight: s.titleWeight,
                      letterSpacing: s.titleLetterSpacing,
                      fontFamily: s.fontFamily,
                      color: s.c.onS,
                    ),
                  ),
                ),
                for (final skin in keepsakeSkins)
                  _SkinRow(
                    skin: skin,
                    selected: skin.id == current.id,
                    onTap: () => Navigator.of(sheetContext).pop(skin),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (picked == null || !mounted) return;
    await ref.read(settingsProvider.notifier).setSkinId(picked.id);
    _toast('配色方案：${picked.name}');
  }

  // -------------------------------------------------------------------------
  // 构建
  // -------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 为什么：危险色（清空记忆）与说明文字色都取皮肤 token，
    // colorScheme.error 在 E 的纸底上偏艳。
    final s = KeepsakeSkinColors.of(context);
    final settings = ref.watch(settingsProvider);
    final rounds = settings.contextKeepRounds;
    final contextLabel = rounds > 0 ? '上下文：最近 $rounds 轮' : '上下文：不限制';
    final promptPreview = settings.systemPrompt.trim();
    final specialtyPreview = settings.specialtyRules.trim();

    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.only(bottom: 32),
          children: [
            const _SectionTitle('AI 平台'),
            const ProviderSection(),

            const _SectionTitle('对话默认'),
            ListTile(
              leading: const Icon(Icons.tune),
              title: const Text('系统提示词'),
              subtitle: Text(
                promptPreview.isEmpty ? '留空则使用默认提示词' : promptPreview,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              onTap: _system,
            ),
            ListTile(
              leading: const Icon(Icons.policy_outlined),
              title: const Text('专业规范'),
              subtitle: Text(
                specialtyPreview.isEmpty
                    ? '追加在系统提示词之后；留空则不注入'
                    : specialtyPreview,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              onTap: _specialty,
            ),
            ListTile(
              leading: const Icon(Icons.psychology_outlined),
              title: const Text('大脑分层'),
              subtitle: const Text('角色定义（我是谁）· 实体档案 · 版本历史'),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const BrainLayersScreen(),
                ),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.auto_awesome_outlined),
              title: const Text('实体字段抽取'),
              subtitle: Text(
                settings.entityExtractEveryRounds <= 0
                    ? '已关闭（不调用模型，不花 token）'
                    : '每 ${settings.entityExtractEveryRounds} 轮让模型抽一次'
                          '（主诉/辨证/处方）'
                          '${settings.entityExtractAdaptive ? "；重复/没新信息会跳过" : ""}',
              ),
              onTap: _entityExtract,
            ),
            SwitchListTile(
              secondary: const Icon(Icons.filter_alt_outlined),
              title: const Text('实体抽取自适应门控'),
              subtitle: Text(
                settings.entityExtractEveryRounds <= 0
                    ? '先在上面设一个大于 0 的轮数'
                    : settings.entityExtractAdaptive
                    ? '按 user 文本新颖度跳过重复轮次；最长延迟到 '
                          '${settings.entityExtractEveryRounds * 2} 轮必抽一次'
                    : '关闭 = 严格每 ${settings.entityExtractEveryRounds} 轮抽一次',
              ),
              value: settings.entityExtractAdaptive,
              onChanged: settings.entityExtractEveryRounds <= 0
                  ? null
                  : (bool value) => ref
                        .read(settingsProvider.notifier)
                        .setEntityExtractAdaptive(value),
            ),
            ListTile(
              leading: Icon(
                s.icon(
                  filled: Icons.schedule,
                  outlined: Icons.schedule_outlined,
                ),
              ),
              title: const Text('上下文预算'),
              subtitle: Text(contextLabel),
              onTap: _contextBudget,
            ),
            ListTile(
              leading: const Icon(Icons.psychology_outlined),
              title: const Text('思考强度'),
              subtitle: Text(settings.thinkingLevel.label),
              onTap: _thinkingLevel,
            ),
            SwitchListTile(
              secondary: Icon(
                s.icon(
                  filled: Icons.lightbulb,
                  outlined: Icons.lightbulb_outline,
                ),
              ),
              title: const Text('深度思考'),
              subtitle: const Text('支持深度思考'),
              value: settings.thinkingEnabled,
              onChanged: (value) =>
                  ref.read(settingsProvider.notifier).setThinkingEnabled(value),
            ),
            SwitchListTile(
              secondary: Icon(
                s.icon(filled: Icons.language, outlined: Icons.language),
              ),
              title: const Text('联网搜索'),
              subtitle: const Text('开启后模型可联网；方式见下方“联网方式”'),
              value: settings.searchEnabled,
              onChanged: (value) =>
                  ref.read(settingsProvider.notifier).setSearchEnabled(value),
            ),
            ListTile(
              leading: Icon(
                s.icon(
                  filled: Icons.travel_explore,
                  outlined: Icons.travel_explore_outlined,
                ),
              ),
              title: const Text('联网方式'),
              // 副标题就是当前生效的方式：服务端免费 / 外部 API + 具体服务名。
              subtitle: Text(
                settings.webSearch.isExternal
                    ? '外部 API · '
                          '${searchServiceLabel(settings.webSearch.serviceId)}'
                    : '服务端（免费）· 搜索本身不计费',
              ),
              onTap: _webSearchMode,
            ),
            ListTile(
              leading: const Icon(Icons.key_outlined),
              title: const Text('GitHub 访问令牌'),
              subtitle: Text(
                settings.githubToken.trim().isEmpty
                    ? '未配置 · 公开仓库可直接读；私有库需填写 Token'
                    : '已配置 · 只存本机，只发给 api.github.com',
              ),
              onTap: _githubToken,
            ),
            SwitchListTile(
              secondary: const Icon(Icons.auto_awesome_outlined),
              title: const Text('记忆与回忆'),
              subtitle: const Text('整理对话要点，回答时自动召回相关旧内容'),
              value: settings.memoryEnabled,
              onChanged: (value) =>
                  ref.read(settingsProvider.notifier).setMemoryEnabled(value),
            ),
            SwitchListTile(
              secondary: const Icon(Icons.sentiment_satisfied_alt_outlined),
              title: const Text('情绪'),
              subtitle: const Text('让回答带上当前心情（纯本地推断）'),
              value: settings.moodEnabled,
              onChanged: (value) =>
                  ref.read(settingsProvider.notifier).setMoodEnabled(value),
            ),
            SwitchListTile(
              secondary: const Icon(Icons.psychology_alt_outlined),
              title: const Text('人格'),
              subtitle: const Text('从相处中形成表达倾向'),
              value: settings.personaEnabled,
              onChanged: (value) =>
                  ref.read(settingsProvider.notifier).setPersonaEnabled(value),
            ),
            // v2.3.5（P0.5）：U 层（设备级用户档案）——只显式填写，自动抽取永不写。
            ListTile(
              leading: const Icon(Icons.badge_outlined),
              title: const Text('设备级用户档案'),
              subtitle: const Text(
                '称呼 / 语言 / 过敏 / 禁忌 / 紧急联系人：跨所有角色共享，安全字段强制注入',
              ),
              onTap: _userProfile,
            ),
            // v2.3.6（P0.6）：能力档案 K（用户级）+ 三级护栏。
            ListTile(
              leading: const Icon(Icons.school_outlined),
              title: const Text('能力档位'),
              subtitle: const Text('用户级（不随角色变）：跟随 / 提示 / 说明；硬安全与档位无关'),
              onTap: _competence,
            ),
            // v2.3.4（P0a）：debug 时写 recall-explain 日志。
            SwitchListTile(
              secondary: const Icon(Icons.bug_report_outlined),
              title: const Text('记忆调试日志'),
              subtitle: const Text(
                '每轮写入 recall-explain（id / 评分 / 置信度 / 来源 / 能力档位）',
              ),
              value: settings.brainDebug,
              onChanged: (value) =>
                  ref.read(settingsProvider.notifier).setBrainDebug(value),
            ),
            ListTile(
              leading: Icon(Icons.delete_sweep_outlined, color: s.c.errC),
              title: Text('清空记忆数据', style: TextStyle(color: s.c.errC)),
              subtitle: const Text('只清整理出的记忆，聊天原文全部保留'),
              onTap: _clearMemory,
            ),

            // v0.4.57：**文游（独立可选插件）** —— 不属于「大脑」，数据独立存储；
            // 分区标题与插入位置由设置页负责，内容行由另一 agent 的 `StorySettingsTile` 提供。
            const _SectionTitle('文游（可选）'),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Text(
                '文游（角色扮演 / 叙事）是独立可选插件：使用独立数据，不写入大脑记忆；'
                '默认关闭，只在叙事态使用信念/词汇。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            const StorySettingsTile(),

            const _SectionTitle('用量'),
            const TotalUsageTile(),
            const PerSessionUsageTile(),
            const BalanceTile(),
            const ContextWindowTile(),

            const _SectionTitle('后台任务'),
            const _BackgroundTasksSection(),

            const _SectionTitle('外观'),
            ListTile(
              leading: const Icon(Icons.palette_outlined),
              // 配色方案：副标题由注册表反查，未知 id 已回退第一套。
              title: const Text('配色方案'),
              subtitle: Text(skinById(settings.skinId).name),
              trailing: const Icon(Icons.chevron_right),
              onTap: _skinPicker,
            ),
            ListTile(
              leading: const Icon(Icons.brightness_6_outlined),
              title: const Text('主题'),
              subtitle: Text(switch (settings.themeMode) {
                ThemeMode.light => '浅色',
                ThemeMode.dark => '深色',
                ThemeMode.system => '跟随系统',
              }),
              onTap: _themeMode,
            ),

            const _SectionTitle('数据'),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Text(
                '数据全部存在本机',
                style: theme.textTheme.bodySmall?.copyWith(color: s.c.onV),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.people_alt_outlined),
              title: const Text('角色卡'),
              subtitle: const Text('按角色隔离记忆、情绪、人格；导入时可按话题自动建卡'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const CharactersScreen(),
                ),
              ),
            ),
            const ImportHistoryTile(),
            const ExportBackupTile(),
            const DiagnosticsTile(),

            // 「数据维护」（v3.3 §2.3）：批量修复入口只在这里。区块内部自带
            // 「数据维护」分区标题，没有需要修的东西时**连标题一起消失**。
            const DataMaintenanceSection(),

            const _SectionTitle('关于'),
            const _UpdateTile(),
            const _AboutTile(),
          ],
        ),
      ),
    );
  }
}

/// 「后台任务」区块：导入进度 + 补建角色卡进度 + 清理孤立角色卡进度。
///
/// - 导入：watch 现有 `importProgressProvider`（`ImportTask`），显示
///   `ImportProgress.label` + `fraction` 进度条（跑完且没失败时整行隐藏）；
/// - 补建角色卡：watch `cardBackfillProvider`（`CardBackfillTask`），
///   跑的时候显示「正在补建角色卡：done / total」+ 进度条，不跑时不显示该行；
/// - 清理孤立角色卡：watch `cardCleanupProvider`（`CardCleanupTask`），同上。
///
/// 两条角色卡任务都由「设置 › 数据维护」启动（v3.3 §2.2 把批量修复收进设置），
/// 这里只负责显示，不提供启动按钮。
class _BackgroundTasksSection extends ConsumerWidget {
  const _BackgroundTasksSection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    // 为什么：失败色 / 说明文字色取皮肤 token（E 的纸底上 colorScheme.error 偏艳）。
    final s = KeepsakeSkinColors.of(context);
    final ImportProgress? progress = ref.watch(importProgressProvider).value;
    final CardBackfillProgress backfill = ref.watch(cardBackfillProvider);
    final CardCleanupProgress cleanup = ref.watch(cardCleanupProvider);
    final DeleteTaskState deleteTask = ref.watch(deleteTaskProvider);

    final List<Widget> rows = <Widget>[];
    if (progress != null && (progress.running || progress.hasFailures)) {
      rows.add(
        ListTile(
          leading: Icon(
            progress.running
                ? Icons.cloud_download_outlined
                : Icons.error_outline,
            color: progress.running ? null : s.c.errC,
          ),
          title: Text(
            progress.running ? progress.label : '有 ${progress.failed} 条没导上',
          ),
          subtitle: progress.running
              ? _ProgressBar(
                  fraction: progress.fraction,
                  caption: progress.currentTitle,
                )
              : null,
        ),
      );
    }
    if (backfill.running) {
      rows.add(
        ListTile(
          leading: const Icon(Icons.badge_outlined),
          title: Text(backfill.label),
          subtitle: _ProgressBar(fraction: backfill.fraction),
        ),
      );
    }
    if (cleanup.running) {
      rows.add(
        ListTile(
          leading: const Icon(Icons.cleaning_services_outlined),
          title: Text(cleanup.label),
          subtitle: _ProgressBar(fraction: cleanup.fraction),
        ),
      );
    }
    if (deleteTask.running) {
      rows.add(
        ListTile(
          leading: const Icon(Icons.delete_outline),
          title: Text(deleteTask.label),
          subtitle: _ProgressBar(fraction: deleteTask.fraction),
        ),
      );
    }

    if (rows.isEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
        child: Text(
          '没有正在运行的后台任务',
          style: theme.textTheme.bodySmall?.copyWith(color: s.c.onV),
        ),
      );
    }
    // M1（轻量版）：没有前台服务，国产 ROM 会冻结/杀掉后台任务；明示可续跑，
    // 避免用户以为卡死（进度条不动 ≠ 数据丢了）。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        ...rows,
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
          child: Text(
            '切到后台可能被系统暂停，回到 App 会自动续跑',
            style: theme.textTheme.labelSmall?.copyWith(color: s.c.onV),
          ),
        ),
      ],
    );
  }
}

/// 一行细进度条 + 可选说明文字（当前导入的会话标题）。
class _ProgressBar extends StatelessWidget {
  const _ProgressBar({required this.fraction, this.caption});

  final double? fraction;
  final String? caption;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 为什么：进度条是胶囊形，圆角走 s.rPill；说明文字用皮肤次要字色。
    final s = KeepsakeSkinColors.of(context);
    final text = caption;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 6),
        LinearProgressIndicator(
          value: fraction,
          minHeight: 3,
          borderRadius: s.rPill,
        ),
        if (text != null && text.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(color: s.c.onV),
            ),
          ),
      ],
    );
  }
}

/// 分区标题（`_SectionTitle`，符号表精确）。
class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 为什么：分组标题的字重 / 字距由皮肤决定（A 600、E/H 700，E 还带 1% 字距）。
    final s = KeepsakeSkinColors.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 6),
      child: Text(
        title,
        style: theme.textTheme.labelLarge?.copyWith(
          color: theme.colorScheme.primary,
          fontWeight: s.titleWeight,
          letterSpacing: s.titleLetterSpacing,
          fontFamily: s.fontFamily,
        ),
      ),
    );
  }
}

/// 「关于」行：应用名 + 版本号 + 数据位置说明。
class _AboutTile extends StatefulWidget {
  const _AboutTile();

  @override
  State<_AboutTile> createState() => _AboutTileState();
}

class _AboutTileState extends State<_AboutTile> {
  String? _version;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (!mounted) return;
      final build = info.buildNumber.trim();
      setState(() {
        _version = build.isEmpty ? info.version : '${info.version}（$build）';
      });
    } catch (_) {
      // 取不到版本号（桌面/测试环境）时静默降级。
    }
  }

  @override
  Widget build(BuildContext context) {
    // 为什么：头像底/前景与圆角/图标尺寸都用皮肤 token —— E 是方角描边、
    // A/H 是正圆，写死 CircleAvatar 会让 E 变成圆头像。
    final s = KeepsakeSkinColors.of(context);
    final version = _version;
    return ListTile(
      leading: Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(color: s.c.avBg, borderRadius: s.rAvatar),
        child: Icon(Icons.album_outlined, size: s.iconSize, color: s.c.avFg),
      ),
      title: const Text('Keepsake（留声）'),
      subtitle: Text(version == null ? '数据全部存在本机' : '版本 $version · 数据全部存在本机'),
    );
  }
}

/// 「检查更新」行：显示当前版本；检查到新版本时右侧点亮红点（不弹窗打扰）。
///
/// 点击 → 检查 → 有新版弹对话框（版本号 + 发布说明尾部几行）→「下载并安装」→
/// 下载进度对话框 → 交给系统安装器。没有更新时 toast「已是最新版本」。
class _UpdateTile extends StatefulWidget {
  const _UpdateTile();

  @override
  State<_UpdateTile> createState() => _UpdateTileState();
}

class _UpdateTileState extends State<_UpdateTile> {
  /// 当前安装版本（读不到时为 null，行内显示占位文案）。
  String? _current;

  /// 已确认可用的新版本；为空表示没有更新。
  UpdateInfo? _pending;

  /// 已经下载好、等用户去系统设置里开「允许安装」的包。
  ///
  /// 用户点「去授权」跳到系统设置，回来时如果什么都不记得，只能重新点
  /// 「下载并安装」从头下一遍。这里把路径留着，回来点「继续安装」直接装。
  String? _pendingApk;

  bool _checking = false;

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  /// 首帧后：先拿本机版本号，再做一次静默检查（只点亮红点）。
  Future<void> _bootstrap() async {
    try {
      final current = await UpdateService.currentVersion();
      if (mounted) setState(() => _current = current);
    } on UpdateException catch (error) {
      // 读不到版本不该打断设置页，但原因要留痕。
      debugPrint('读取本机版本失败：${error.message}');
    }
    await _check(silent: true);
  }

  Future<void> _check({required bool silent}) async {
    if (_checking || !mounted) return;
    setState(() => _checking = true);
    try {
      final info = await UpdateService.check();
      if (!mounted) return;
      setState(() {
        _current = info.current;
        _pending = info.hasUpdate ? info : null;
      });
      if (silent) return;
      if (!info.hasUpdate) {
        _toast('已是最新版本');
        return;
      }
      await _confirm(info);
    } on UpdateException catch (error) {
      DiagnosticsLog.record('检查更新失败', error: error);
      debugPrint('检查更新失败（silent=$silent）：${error.message}');
      // H3：不再只 toast 一句「请求超时」——失败对话框里给「在浏览器打开」。
      if (!silent && mounted) {
        await _showFailureDialog(error.message, manualUrl: error.manualUrl);
      }
    } catch (error) {
      DiagnosticsLog.record('检查更新异常', error: error, stack: StackTrace.current);
      debugPrint('检查更新异常（silent=$silent）：$error');
      if (!silent && mounted) {
        await _showFailureDialog('检查更新失败：$error');
      }
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  /// 点「检查更新」：**已有缓存结果就直接弹确认框**，不重新查网络。
  ///
  /// v0.4.37：进设置页时已经静默查过一次（`_bootstrap`），以前点开还要再查一遍，
  /// 用户看到的是「点一下 → 转几秒圈 → 才出更新界面」。现在直接用缓存：
  /// 点开即弹对话框；只有缓存为空（首次进入、或上次静默检查失败）才去查。
  Future<void> _onTapUpdate() async {
    final cached = _pending;
    if (cached != null) {
      await _confirm(cached);
      return;
    }
    await _check(silent: false);
  }

  /// 失败对话框：文案 + 「在浏览器打开」（H3/H4 兜底）。
  ///
  /// [manualUrl] 为空时退回 [UpdateService.manualUrl]（Release 页）；
  /// 这样下载阶段的网络失败也能落到手动下载。
  Future<void> _showFailureDialog(String message, {String? manualUrl}) async {
    if (!mounted) return;
    final String url = manualUrl ?? UpdateService.manualUrl;
    final bool? open = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final s = KeepsakeSkinColors.of(dialogContext);
        return AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: s.rSheet),
          title: const Text('更新没有走通'),
          content: Text(message),
          actions: <Widget>[
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('知道了'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('在浏览器打开'),
            ),
          ],
        );
      },
    );
    if (open == true) await _openInBrowser(url);
  }

  /// 用系统浏览器打开 [url]；没有可用浏览器时明确提示（不静默失败）。
  Future<void> _openInBrowser(String url) async {
    try {
      final opened = await launchUrl(
        Uri.parse(url),
        mode: LaunchMode.externalApplication,
      );
      if (!opened && mounted) _toast('没有可用的浏览器，请手动打开：$url');
    } catch (error) {
      if (mounted) _toast('打开浏览器失败：$error');
    }
  }

  /// 有新版时的确认对话框：版本号 + 发布说明尾部几行。
  Future<void> _confirm(UpdateInfo info) async {
    final notes = _userNotes(info.notes);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final theme = Theme.of(dialogContext);
        final s = KeepsakeSkinColors.of(dialogContext);
        return AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: s.rSheet),
          title: Text('发现新版本 ${info.latest}'),
          content: SizedBox(
            width: 420,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '当前版本 ${info.current}',
                  style: theme.textTheme.bodySmall?.copyWith(color: s.c.onV),
                ),
                if (notes.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 180),
                    child: SingleChildScrollView(
                      child: Text(
                        notes,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: s.c.onV,
                        ),
                      ),
                    ),
                  ),
                ],
                if (info.patch != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    '本次支持差分更新：只下载 ${_size(info.patchDownloadSize)} 的变化部分，'
                    '失败会自动改用完整安装包。',
                    style: theme.textTheme.bodySmall?.copyWith(color: s.c.onV),
                  ),
                ],
                if (info.apkUrl == null) ...[
                  const SizedBox(height: 8),
                  Text(
                    '这个版本没有附带 APK，请到 Release 页面手动下载。',
                    style: theme.textTheme.bodySmall?.copyWith(color: s.c.errC),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('稍后'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: _pendingApk != null
                  ? () {
                      Navigator.of(dialogContext).pop(false);
                      _installPending();
                    }
                  : info.apkUrl == null
                  ? null
                  : () => Navigator.of(dialogContext).pop(true),
              child: Text(_pendingApk != null ? '继续安装' : '下载并安装'),
            ),
          ],
        );
      },
    );
    if (confirmed != true || !mounted) return;
    await _downloadAndInstall(info);
  }

  /// 下载（进度对话框）→ 打开系统安装器；缺权限时跳系统设置。
  Future<void> _downloadAndInstall(UpdateInfo info) async {
    if (info.apkUrl == null) {
      _toast('这个版本没有 APK 安装包');
      return;
    }
    // 进度对话框的值：fraction 为 null 表示总长度未知（转圈）。
    final fraction = ValueNotifier<double?>(0);
    final status = ValueNotifier<String>('准备下载…');
    final navigator = Navigator.of(context, rootNavigator: true);

    // 不 await：先让对话框挂上去，再靠 navigator.pop 收起。
    unawaited(
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) {
          final s = KeepsakeSkinColors.of(dialogContext);
          return AlertDialog(
            shape: RoundedRectangleBorder(borderRadius: s.rSheet),
            title: const Text('下载更新'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ValueListenableBuilder<double?>(
                  valueListenable: fraction,
                  builder: (context, value, child) => LinearProgressIndicator(
                    value: value,
                    minHeight: 4,
                    // 为什么：进度条是胶囊形，圆角走 s.rPill。
                    borderRadius: s.rPill,
                  ),
                ),
                const SizedBox(height: 12),
                ValueListenableBuilder<String>(
                  valueListenable: status,
                  builder: (context, value, child) => Text(
                    value,
                    style: Theme.of(dialogContext).textTheme.bodySmall
                        ?.copyWith(color: s.c.onV),
                  ),
                ),
              ],
            ),
            actions: const <Widget>[],
          );
        },
      ),
    );

    var closed = false;
    void closeProgress() {
      if (closed) return;
      closed = true;
      navigator.pop();
    }

    var downloadedPath = '';
    try {
      // 优先差分补丁：UpdateService.update 内部在补丁不可用/合并失败时
      // 自动回退到完整包下载，所以这里只按「一条链路」写 UI 就行。
      final file = await UpdateService.update(
        info,
        onStage: (stage) {
          // 阶段文案（下载补丁 / 合并 / 回退全量）直接顶到进度框下面。
          status.value = stage;
        },
        onProgress: (received, total) {
          if (total > 0) {
            fraction.value = (received / total).clamp(0.0, 1.0);
            status.value =
                '已下载 ${_size(received)} / ${_size(total)}'
                '（${(received * 100 / total).toStringAsFixed(0)}%）';
          } else {
            fraction.value = null;
            status.value = '已处理 ${_size(received)}';
          }
        },
      );
      downloadedPath = file.path;
      status.value = '下载完成，正在打开安装器…';
      closeProgress();
      await UpdateService.installApk(file.path);
      if (mounted) _toast('已打开系统安装器，按提示完成安装');
    } on NeedInstallPermission catch (error) {
      closeProgress();
      // 包已经下好了，记下路径：用户去系统设置开完权限回来，点「继续安装」
      // 直接装，不用重新下载。
      if (mounted && downloadedPath.isNotEmpty) {
        setState(() => _pendingApk = downloadedPath);
      }
      // H4：安装被拦时不再只 toast 一句 —— 按厂商讲清关在哪，再给两个出口。
      final String? action = await _showInstallBlockedDialog(error.message);
      if (action == 'settings') {
        await UpdateService.openInstallSettings();
      } else if (action == 'browser') {
        await _openInBrowser(error.manualUrl ?? UpdateService.manualUrl);
      }
    } on UpdateException catch (error) {
      DiagnosticsLog.record('下载更新失败', error: error);
      closeProgress();
      await _showFailureDialog(error.message, manualUrl: error.manualUrl);
    } catch (error) {
      DiagnosticsLog.record('下载更新异常', error: error, stack: StackTrace.current);
      closeProgress();
      await _showFailureDialog('下载更新失败：$error');
    } finally {
      // 退场动画期间 ValueListenableBuilder 仍挂着监听，这里不 dispose（交给 GC），
      // 与上面 TextEditingController 的处理保持一致。
      closeProgress();
    }
  }

  /// 安装已经下载好的包：不再下载，直接拉起安装器。
  ///
  /// 权限仍被系统拦住时继续走「去设置」对话框；安装器一打开就清掉待装路径，
  /// 避免下次检查更新时误显示「继续安装」。
  Future<void> _installPending() async {
    final path = _pendingApk;
    if (path == null) return;
    try {
      await UpdateService.installApk(path);
      if (mounted) {
        setState(() => _pendingApk = null);
        _toast('已打开系统安装器，按提示完成安装');
      }
    } on NeedInstallPermission catch (error) {
      final String? action = await _showInstallBlockedDialog(error.message);
      if (action == 'settings') {
        await UpdateService.openInstallSettings();
      } else if (action == 'browser') {
        await _openInBrowser(error.manualUrl ?? UpdateService.manualUrl);
      }
    } on UpdateException catch (error) {
      if (mounted) setState(() => _pendingApk = null);
      await _showFailureDialog(error.message, manualUrl: error.manualUrl);
    } catch (error) {
      if (mounted) setState(() => _pendingApk = null);
      await _showFailureDialog('安装失败：$error');
    }
  }

  /// 安装被拦（H4）：按厂商说明关什么，再给「去设置 / 在浏览器打开」。
  /// 返回 `'settings'` / `'browser'` / null（取消）。
  Future<String?> _showInstallBlockedDialog(String message) async {
    if (!mounted) return null;
    return showDialog<String>(
      context: context,
      builder: (dialogContext) {
        final s = KeepsakeSkinColors.of(dialogContext);
        return AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: s.rSheet),
          title: const Text('安装被系统拦住了'),
          content: Text(message),
          actions: <Widget>[
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('取消'),
            ),
            TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () => Navigator.of(dialogContext).pop('settings'),
              child: const Text('去设置'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
              ),
              onPressed: () => Navigator.of(dialogContext).pop('browser'),
              child: const Text('在浏览器打开'),
            ),
          ],
        );
      },
    );
  }

  void _toast(String message) {
    showTopToast(context, message);
  }

  /// 发布说明给用户看的版本：去掉 Markdown 标记和技术性段落。
  ///
  /// Release body 是给工程核对的（含 `###` 标题、代码块、签名证书、
  /// SHA256、patches.json 这些内容）。之前直接把它塞进更新弹窗，真机上就
  /// 出现了「### 签名证书…」「```」这种裸符号——弹窗是给用户看的，
  /// 安装提示和差分提示这里另有固定文案，技术信息一律过滤。
  static String _userNotes(String notes, {int maxLines = 6}) {
    final out = <String>[];
    var inFence = false;
    for (final raw in notes.replaceAll('\r\n', '\n').split('\n')) {
      final trimmed = raw.trim();
      if (trimmed.startsWith('```')) {
        inFence = !inFence;
        continue;
      }
      if (inFence) continue;
      final lower = trimmed.toLowerCase();
      if (lower.contains('sha256') ||
          lower.contains('cert-') ||
          lower.contains('签名证书') ||
          lower.contains('patches.json') ||
          lower.contains('arm64.apk') ||
          lower.contains('-arm.apk') ||
          lower.contains('universal.apk') ||
          lower.contains('资产')) {
        continue;
      }
      final text = trimmed
          .replaceAll(RegExp(r'^#{1,6}\s*'), '')
          .replaceAll(RegExp(r'^\s*[-*+]\s+'), '· ')
          .replaceAll('**', '')
          .replaceAll('`', '')
          .trim();
      if (text.isEmpty) continue;
      out.add(text);
      if (out.length >= maxLines) break;
    }
    return out.join('\n');
  }

  static String _size(int bytes) {
    if (bytes < 1024) return '$bytes B';
    final kb = bytes / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(0)} KB';
    return '${(kb / 1024).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    // 为什么：有新版的红点用皮肤错误色（errC），不写死 colorScheme.error。
    final s = KeepsakeSkinColors.of(context);
    final current = _current;
    final pending = _pending;
    final subtitle = current == null
        ? '正在读取当前版本…'
        : (pending != null ? '发现新版本 ${pending.latest}' : '当前版本 $current');

    return ListTile(
      leading: const Icon(Icons.system_update_alt),
      title: const Text('检查更新'),
      subtitle: Text(subtitle),
      trailing: _checking
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : pending != null
          ? Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                color: s.c.errC,
                shape: BoxShape.circle,
              ),
            )
          : const Icon(Icons.chevron_right),
      onTap: _checking ? null : _onTapUpdate,
    );
  }
}

/// 「外观 › 配色方案」里的一行：三个色块 + 名称 + 说明 + 选中态。
///
/// 数据全部来自 `core/skins.dart` 的 [keepsakeSkins]：
/// 色块顺序 = `Skin.swatches`（用户气泡底 / 发送键 / 列表头像），
/// 名称/说明 = `Skin.name` / `Skin.description` —— 新增皮肤不需要改这里。
class _SkinRow extends StatelessWidget {
  const _SkinRow({
    required this.skin,
    required this.selected,
    required this.onTap,
  });

  final Skin skin;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 为什么：整行外观（高度 / 字号 / 圆角 / 图标尺寸 / 选中色）都来自当前皮肤
    // token —— 三套皮肤共用这一份代码，只在弹层里就地预览各自的色块。
    final s = KeepsakeSkinColors.of(context);
    final swatches = skin.swatches;
    return Material(
      // 选中只改底色与左侧竖条，不改 margin / padding / 行高 / 字号 / 图标尺寸，
      // 所以选中不会让标题和说明发生位移。
      color: selected ? s.selectionBg : Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: KeepsakeTheme.settingsRowHeight,
          child: Row(
            children: <Widget>[
              // 选中竖条：两种状态都占 3 宽，未选中时透明（不改变排布）。
              Container(
                width: 3,
                color: selected ? s.selectionBar : Colors.transparent,
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 17,
                    vertical: 10,
                  ),
                  child: Row(
                    children: <Widget>[
                      // 色块预览：宽 56 = 3×16 + 2×4 间距。
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          for (var i = 0; i < swatches.length; i++)
                            Container(
                              width: 16,
                              height: 20,
                              margin: EdgeInsets.only(
                                right: i == swatches.length - 1 ? 0 : 4,
                              ),
                              decoration: BoxDecoration(
                                // 色块来自注册表（已按新 token），圆角走 s.rCb。
                                color: swatches[i],
                                borderRadius: s.rCb,
                                border: Border.all(color: s.c.ov),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              skin.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyLarge?.copyWith(
                                fontSize: s.fsTitle,
                                fontWeight: s.titleWeight,
                                letterSpacing: s.titleLetterSpacing,
                                fontFamily: s.fontFamily,
                                color: s.c.onS,
                              ),
                            ),
                            Text(
                              skin.description,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontFamily: s.metaFontFamily,
                                fontSize: s.fsSub,
                                color: s.c.onV,
                              ),
                            ),
                          ],
                        ),
                      ),
                      // 勾选位：两种状态都占位（s.iconSize 见方），只换可见性，
                      // 所以选中时标题不会因为多出一个图标而左移。
                      SizedBox(
                        width: s.iconSize,
                        height: s.iconSize,
                        child: selected
                            ? Icon(
                                Icons.check,
                                size: s.iconSize,
                                color: s.c.onS,
                              )
                            : null,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 单选圆点（SPEC §4.7）：固定 20，两种状态都占同一位，行不会因为选中而位移。
///
/// 设计明确否掉 Material 的「整块实心 + 白勾」，要的是：
/// - 未选：2px outline 外环；
/// - 已选：2px selBar 外环 + 中心 8dp 实心点，中间留白。
///
/// 2026-11-24 模拟器实测发现主题/思考强度弹窗还在用 `Icons.check_circle`（实心+勾），
/// 与设计不符，这里统一成自绘圆点。
class _RadioDot extends StatelessWidget {
  const _RadioDot({required this.selected, required this.skin});

  final bool selected;
  final KeepsakeSkinColors skin;

  /// 外环直径（SPEC §4.7：20）。
  static const double _size = 20;

  /// 中心实心点直径（SPEC §4.7：8）。
  static const double _dot = 8;

  @override
  Widget build(BuildContext context) {
    // 圆也走 token（rPill = 999），不写 BoxShape.circle。
    final BorderRadius r = skin.rPill;
    return SizedBox(
      width: _size,
      height: _size,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: r,
          border: Border.all(
            color: selected ? skin.c.selBar : skin.c.ov,
            width: 2,
          ),
        ),
        child: Center(
          child: selected
              ? Container(
                  width: _dot,
                  height: _dot,
                  decoration: BoxDecoration(
                    color: skin.c.selBar,
                    borderRadius: r,
                  ),
                )
              : null,
        ),
      ),
    );
  }
}

/// 「联网方式」弹层：服务端免费 / 外部 API 二选一；选外部时再选搜索服务
/// （DeepSeek / Tavily / 博查 / Brave / 自定义），并填地址、Key、条数。
///
/// 契约在 `core/search/search_config.dart`（只读）：保存时整包回传
/// [WebSearchConfig]，由 `_SettingsScreenState._webSearchMode` 调 `setWebSearch`。
/// 语义沿用契约本身：**非自定义服务不存地址**（baseUrl 存空串 = 用该服务的
/// [kSearchServiceDefaultBase] 默认地址）、Key 留空 = 复用当前聊天平台的 Key
/// （只有 DeepSeek 官方正确）、条数留空/非数字 = 8（夹在 1–50）。
class _WebSearchDialog extends StatefulWidget {
  const _WebSearchDialog({required this.initial});

  /// 打开弹层时的当前配置（取消不改它，保存只在其上 copyWith）。
  final WebSearchConfig initial;

  @override
  State<_WebSearchDialog> createState() => _WebSearchDialogState();
}

class _WebSearchDialogState extends State<_WebSearchDialog> {
  /// 下拉里可选的服务（顺序 = 契约里的常量顺序 + 自定义收尾）。
  static const List<String> _serviceIds = <String>[
    kSearchServiceDeepSeek,
    kSearchServiceTavily,
    kSearchServiceBocha,
    kSearchServiceBrave,
    kSearchServiceCustom,
  ];

  late WebSearchMode _mode;
  late String _serviceId;
  late final TextEditingController _baseUrlController;
  late final TextEditingController _apiKeyController;
  late final TextEditingController _countController;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    _mode = initial.mode;
    _serviceId = initial.serviceId;
    _baseUrlController = TextEditingController(text: initial.baseUrl);
    _apiKeyController = TextEditingController(text: initial.apiKey);
    _countController = TextEditingController(text: '${initial.count}');
  }

  @override
  void dispose() {
    // 这三个控制器属于弹层自身（不像系统提示词的 controller 建在弹层外面），
    // 随 State 释放是安全的。
    _baseUrlController.dispose();
    _apiKeyController.dispose();
    _countController.dispose();
    super.dispose();
  }

  /// 保存：serviceId 用下拉选中项；**非自定义服务把地址存空串**（= 用默认地址），
  /// 自定义服务才保存输入框内容；Key 留空保持空串，条数夹到 1–50。
  void _save() {
    final parsed = int.tryParse(_countController.text.trim()) ?? 8;
    Navigator.of(context).pop(
      widget.initial.copyWith(
        mode: _mode,
        serviceId: _serviceId,
        baseUrl: _serviceId == kSearchServiceCustom
            ? _baseUrlController.text.trim()
            : '',
        apiKey: _apiKeyController.text.trim(),
        count: parsed.clamp(1, 50).toInt(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    // 为什么：标题/说明字号与次要字色都取皮肤 token，换皮肤不用改这份代码。
    final s = KeepsakeSkinColors.of(context);
    final external = _mode == WebSearchMode.external;
    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: s.rSheet),
      title: const Text('联网方式'),
      content: SizedBox(
        width: 520,
        // 手机横屏 / 小屏时外部表单可能超出一屏，整个内容区可滚动。
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              RadioListTile<WebSearchMode>(
                value: WebSearchMode.server,
                groupValue: _mode,
                onChanged: (value) =>
                    setState(() => _mode = value ?? WebSearchMode.server),
                contentPadding: EdgeInsets.zero,
                title: Text(
                  '服务端（免费）',
                  style: theme.textTheme.bodyLarge?.copyWith(
                    fontSize: s.fsBody,
                  ),
                ),
                subtitle: Text(
                  '搜索本身不计费；当前轮输入限 32768 tokens',
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontSize: s.fsSub,
                    color: s.c.onV,
                  ),
                ),
              ),
              RadioListTile<WebSearchMode>(
                value: WebSearchMode.external,
                groupValue: _mode,
                onChanged: (value) =>
                    setState(() => _mode = value ?? WebSearchMode.external),
                contentPadding: EdgeInsets.zero,
                title: Text(
                  '外部 API',
                  style: theme.textTheme.bodyLarge?.copyWith(
                    fontSize: s.fsBody,
                  ),
                ),
                subtitle: Text(
                  '外部搜索服务，按次计费；大文档也能联网',
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontSize: s.fsSub,
                    color: s.c.onV,
                  ),
                ),
              ),
              if (external) ...[
                const SizedBox(height: 8),
                // 搜索服务：文案全部来自契约的 searchServiceLabel，
                // 以后新增/改名服务不用改这份 UI。
                DropdownButtonFormField<String>(
                  initialValue: _serviceId,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: '搜索服务',
                    border: OutlineInputBorder(),
                  ),
                  items: <DropdownMenuItem<String>>[
                    for (final id in _serviceIds)
                      DropdownMenuItem<String>(
                        value: id,
                        child: Text(
                          searchServiceLabel(id),
                          style: theme.textTheme.bodyLarge?.copyWith(
                            fontSize: s.fsBody,
                          ),
                        ),
                      ),
                  ],
                  onChanged: (value) => setState(
                    () => _serviceId = value ?? kSearchServiceDeepSeek,
                  ),
                ),
                const SizedBox(height: 12),
                // 自定义才给地址输入框；其它服务只显示契约里的默认地址。
                if (_serviceId == kSearchServiceCustom)
                  TextField(
                    controller: _baseUrlController,
                    keyboardType: TextInputType.url,
                    decoration: const InputDecoration(
                      labelText: '服务地址',
                      hintText: 'https://...',
                      border: OutlineInputBorder(),
                    ),
                  )
                else
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Text(
                      '默认地址：${kSearchServiceDefaultBase[_serviceId] ?? ''}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontSize: s.fsSub,
                        color: s.c.onV,
                      ),
                    ),
                  ),
                const SizedBox(height: 12),
                TextField(
                  controller: _apiKeyController,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: 'API Key',
                    // 只有 DeepSeek 官方能复用平台 Key，其它服务要填自己的。
                    hintText: _serviceId == kSearchServiceDeepSeek
                        ? '留空则复用当前平台 Key'
                        : '建议填自己的 Key',
                    border: const OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _countController,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '条数',
                    hintText: '默认 8（可选 1–50）',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                // 说明：非 DeepSeek 服务用自己的 Key；自定义服务要兼容 DeepSeek
                // Search/Fetch 形状。
                Text(
                  '非 DeepSeek 服务需要填自己的 Key；自定义服务需兼容 '
                  'DeepSeek Search/Fetch 形状'
                  '（见 docs/web-search-guide-2026-11-25.md）。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontSize: s.fsSub,
                    color: s.c.onV,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
          ),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
          ),
          onPressed: _save,
          child: const Text('保存'),
        ),
      ],
    );
  }
}

/// 可选的 GitHub 访问令牌弹层：输入框默认遮挡，可点眼睛显示。
///
/// Token 只存本机设置，只发给 `api.github.com`；不会进入聊天消息或模型上下文。
class _GithubTokenDialog extends StatefulWidget {
  const _GithubTokenDialog({required this.initial});

  final String initial;

  @override
  State<_GithubTokenDialog> createState() => _GithubTokenDialogState();
}

class _GithubTokenDialogState extends State<_GithubTokenDialog> {
  late final TextEditingController _controller;
  bool _obscure = true;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initial);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _openGitHubTokens() async {
    final ok = await launchUrl(
      Uri.parse('https://github.com/settings/tokens'),
      mode: LaunchMode.externalApplication,
    );
    if (!ok && mounted) {
      showTopToast(context, '打不开浏览器，请手动访问 github.com/settings/tokens');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final s = KeepsakeSkinColors.of(context);
    final available = MediaQuery.sizeOf(context).width - 56;
    final width = available < 240
        ? 240.0
        : (available > 480 ? 480.0 : available);
    final hasSaved = widget.initial.trim().isNotEmpty;
    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: s.rSheet),
      title: const Text('GitHub 访问令牌'),
      content: SizedBox(
        width: width,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              TextField(
                controller: _controller,
                obscureText: _obscure,
                maxLines: 1,
                textInputAction: TextInputAction.done,
                enableSuggestions: false,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: 'GitHub PAT',
                  hintText: 'ghp_… 或 github_pat_…',
                  helperText: hasSaved ? '留空保存 = 清除已保存的令牌' : '可选；公开仓库可以不填',
                  border: const OutlineInputBorder(),
                  suffixIcon: IconButton(
                    tooltip: _obscure ? '显示' : '隐藏',
                    icon: Icon(
                      _obscure ? Icons.visibility_off : Icons.visibility,
                    ),
                    onPressed: () => setState(() => _obscure = !_obscure),
                  ),
                ),
                onSubmitted: (value) => Navigator.of(context).pop(value.trim()),
              ),
              const SizedBox(height: 12),
              Text(
                '公开仓库不需要 Token。私有仓库：经典 PAT 勾选 repo；'
                'fine-grained PAT 给目标仓库 Contents: Read-only。'
                '令牌只保存在本机，只发送给 api.github.com，'
                '不会发给聊天模型——不要在聊天里粘贴 Token。',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontSize: s.fsSub,
                  color: s.c.onV,
                ),
              ),
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  style: TextButton.styleFrom(
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(64, 32),
                  ),
                  icon: const Icon(Icons.open_in_new, size: 18),
                  label: const Text('去 GitHub 创建 Token'),
                  onPressed: _openGitHubTokens,
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
          ),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            minimumSize: const Size(64, KeepsakeTheme.sheetButtonHeight),
          ),
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
          child: const Text('保存'),
        ),
      ],
    );
  }
}
