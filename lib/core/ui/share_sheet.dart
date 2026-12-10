/// Keepsake（留声）— 自绘分享面板（微信 / QQ / 更多）。
///
/// v0.4.67：系统 Chooser 在华为上会显示「无法使用直接分享功能」的 Direct Share
/// 占位，App 无法隐藏；这里只对微信/QQ 走包名直达，其它才退回系统面板。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:keepsake/core/diagnostics_log.dart';
import 'package:keepsake/core/share/share_service.dart';
import 'package:keepsake/core/theme.dart';
import 'package:keepsake/core/ui/toast.dart';

/// 打开分享面板；[payload] 为空时直接返回。
Future<void> showShareSheet(
  BuildContext context, {
  required SharePayload payload,
}) async {
  if (payload.isEmpty) return;
  final ShareTarget? target = await showModalBottomSheet<ShareTarget>(
    context: context,
    useSafeArea: true,
    showDragHandle: true,
    builder: (BuildContext sheetContext) => _ShareSheet(),
  );
  if (target == null || !context.mounted) return;

  try {
    await ShareService.share(target, payload);
  } on PlatformException catch (error) {
    DiagnosticsLog.record('分享失败（${target.label}）', error: error);
    if (!context.mounted) return;
    if (error.code == 'NOT_INSTALLED' && target != ShareTarget.system) {
      showTopToast(context, '未安装${target.label}，已打开系统分享');
      try {
        await ShareService.share(ShareTarget.system, payload);
      } on PlatformException catch (fallback) {
        if (context.mounted) showTopToast(context, '分享失败：${fallback.message}');
      }
      return;
    }
    showTopToast(context, '分享失败：${error.message ?? error.code}');
  }
}

class _ShareSheet extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final s = KeepsakeSkinColors.of(context);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text('分享至', style: theme.textTheme.titleMedium),
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: <Widget>[
                _ShareOption(
                  label: '微信好友',
                  icon: Icons.chat_bubble_outline,
                  color: const Color(0xFF07C160),
                  onTap: () => Navigator.of(context).pop(ShareTarget.wechat),
                ),
                _ShareOption(
                  label: 'QQ 好友',
                  icon: Icons.forum_outlined,
                  color: const Color(0xFF12B7F5),
                  onTap: () => Navigator.of(context).pop(ShareTarget.qq),
                ),
                _ShareOption(
                  label: '更多',
                  icon: Icons.more_horiz,
                  color: s.c.selBar,
                  onTap: () => Navigator.of(context).pop(ShareTarget.system),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ShareOption extends StatelessWidget {
  const _ShareOption({
    required this.label,
    required this.icon,
    required this.color,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            CircleAvatar(
              radius: 26,
              backgroundColor: color,
              child: Icon(icon, color: Colors.white, size: 26),
            ),
            const SizedBox(height: 8),
            Text(label, style: theme.textTheme.bodySmall),
          ],
        ),
      ),
    );
  }
}
