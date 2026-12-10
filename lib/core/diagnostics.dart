/// Keepsake（留声）— 诊断包：把排障需要的信息导成一段文本。
///
/// 给用户"出问题能给你材料"用：版本、系统、脱敏后的设置、会话数、库大小。
/// **绝不包含 API Key、聊天原文、记忆内容**——只写"有没有配"和计数。
library;

import 'dart:io';

import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

import 'api/provider_models.dart';
import 'db/database.dart';
import 'diagnostics_log.dart';
import 'settings.dart';

/// 生成诊断文本（只组装内容，不落盘；纯函数便于测试覆盖格式）。
Future<String> buildDiagnosticsText({
  required AppDatabase db,
  required Settings settings,
  AiProvider? provider,
}) async {
  final buffer = StringBuffer()
    ..writeln('Keepsake 诊断信息')
    ..writeln('生成时间：${DateTime.now().toIso8601String()}')
    ..writeln();

  try {
    final info = await PackageInfo.fromPlatform();
    buffer
      ..writeln('版本：${info.version} (${info.buildNumber})')
      ..writeln('包名：${info.packageName}');
  } catch (_) {
    buffer.writeln('版本：读取失败');
  }

  buffer
    ..writeln(
      '系统：${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
    )
    ..writeln();

  buffer
    ..writeln('设置（脱敏，不含 Key）：')
    ..writeln(
      '  平台：${provider == null ? '未选中' : '${provider.presetId}（${provider.name}）'}',
    )
    ..writeln('  接口：${provider == null ? '—' : provider.effectiveBaseUrl}')
    ..writeln(
      '  Key：${provider == null ? '—' : (provider.apiKey.trim().isEmpty ? '未配置' : '已配置')}',
    )
    ..writeln('  模型：${settings.defaultModel}')
    ..writeln(
      '  思考：${settings.thinkingEnabled ? '开' : '关'} / '
      '${settings.thinkingLevel.wireName}',
    )
    ..writeln('  联网：${settings.searchEnabled ? '开' : '关'}')
    ..writeln(
      '  记忆/情绪/人格：${_on(settings.memoryEnabled)}/'
      '${_on(settings.moodEnabled)}/${_on(settings.personaEnabled)}',
    )
    ..writeln(
      '  实体字段抽取：'
      '${settings.entityExtractEveryRounds <= 0 ? '关' : '每 ${settings.entityExtractEveryRounds} 轮'}',
    )
    ..writeln(
      '  上下文：'
      '${settings.contextKeepRounds <= 0 ? '不限制' : '最近 ${settings.contextKeepRounds} 轮'}'
      ' / 窗口 ${settings.contextWindowTokens} tokens',
    )
    ..writeln(
      '  语音：音色 ${settings.ttsVoice.trim().isEmpty ? '默认' : settings.ttsVoice}'
      ' / 语速 ${settings.ttsSpeed.toStringAsFixed(2)}',
    )
    ..writeln(
      '  病例锚/事实作用域：${_on(settings.caseAnchorEnabled)}/'
      '${_on(settings.factScopeFilter)}',
    )
    ..writeln(
      '  文游模式：${_on(settings.storyModeEnabled)}'
      '${settings.storyModeEnabled ? '（${settings.storyExtractPolicy.name}）' : ''}',
    )
    ..writeln();

  buffer.writeln('运行环境：');
  buffer.writeln('  语言：${Platform.localeName}');
  try {
    final notification = await Permission.notification.status;
    final microphone = await Permission.microphone.status;
    buffer
      ..writeln('  通知权限：${_permission(notification)}')
      ..writeln('  麦克风权限：${_permission(microphone)}');
  } catch (_) {
    buffer.writeln('  权限：读取失败（非 Android 或插件不可用）');
  }
  buffer.writeln();

  try {
    final sessions = await db.allSessions();
    buffer.writeln('会话数：${sessions.length}');
  } catch (_) {
    buffer.writeln('会话数：读取失败');
  }

  buffer.writeln('数据量（只计数，不含内容）：');
  final counts = <String, String>{
    '消息': 'messages',
    '附件': 'attachments',
    '角色卡': 'characters',
    '记忆': 'memory_facts',
    '实体': 'entities',
    '实体要点': 'entity_facts',
    '护栏日志': 'guardrail_log',
  };
  for (final entry in counts.entries) {
    final count = await _tableCount(db, entry.value);
    buffer.writeln('  ${entry.key}：${count ?? '读取失败'}');
  }
  buffer.writeln();

  try {
    final dir = await getApplicationSupportDirectory();
    final file = File('${dir.path}${Platform.pathSeparator}keepsake.sqlite');
    if (file.existsSync()) {
      final sizeKb = file.lengthSync() / 1024;
      final wal = File('${file.path}-wal');
      final walKb = wal.existsSync() ? wal.lengthSync() / 1024 : 0.0;
      buffer.writeln('数据库：${file.path}（${sizeKb.toStringAsFixed(1)} KB）');
      buffer.writeln('WAL：${walKb.toStringAsFixed(1)} KB');
      try {
        final version = await db
            .customSelect('PRAGMA user_version')
            .getSingle();
        buffer.writeln('schema_version：${version.data['user_version']}');
        final check = await db.customSelect('PRAGMA quick_check').getSingle();
        buffer.writeln('完整性：${check.data['quick_check']}');
      } catch (error) {
        buffer.writeln('数据库检查：失败（$error）');
      }
    }
  } catch (_) {
    // 路径读不到就跳过，不影响其它信息。
  }

  buffer
    ..writeln()
    ..writeln('最近错误（最多 ${DiagnosticsLog.maxEntries} 条，已脱敏）：');
  if (DiagnosticsLog.isEmpty) {
    buffer.writeln('  无');
  } else {
    for (final entry in DiagnosticsLog.snapshot()) {
      buffer.writeln('  ${entry.line}');
    }
  }

  return buffer.toString();
}

String _on(bool value) => value ? '开' : '关';

String _permission(PermissionStatus status) {
  if (status.isGranted) return '已允许';
  if (status.isPermanentlyDenied) return '永久拒绝';
  if (status.isDenied) return '未允许';
  if (status.isRestricted) return '受限';
  if (status.isLimited) return '部分允许';
  return '未知';
}

Future<int?> _tableCount(AppDatabase db, String table) async {
  try {
    final row = await db
        .customSelect('SELECT COUNT(*) AS c FROM $table')
        .getSingle();
    return row.read<int>('c');
  } catch (_) {
    return null;
  }
}

/// 写进临时目录并返回文件（分享用）。
Future<File> exportDiagnosticsFile({
  required AppDatabase db,
  required Settings settings,
  AiProvider? provider,
}) async {
  final text = await buildDiagnosticsText(
    db: db,
    settings: settings,
    provider: provider,
  );
  final dir = await getTemporaryDirectory();
  final file = File(
    '${dir.path}${Platform.pathSeparator}'
    'keepsake-diagnostics-${DateTime.now().millisecondsSinceEpoch}.txt',
  );
  await file.writeAsString(text);
  return file;
}
