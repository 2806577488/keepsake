/// Keepsake（留声）— 定向分享（微信 / QQ / 系统面板）。
///
/// 为什么不用 `share_plus` 直接开系统面板：华为等 ROM 的 Chooser 里
/// Direct Share 区域会显示「无法使用直接分享功能」，App 无法隐藏该区域。
/// 这里按包名直接拉起微信/QQ，只有「更多」才走系统 Chooser。
///
/// 原生实现见 `MainActivity.kt` 的 `keepsake/share` 通道。
library;

import 'package:flutter/services.dart';

/// 分享目标。
enum ShareTarget {
  wechat('com.tencent.mm', '微信'),
  qq('com.tencent.mobileqq', 'QQ'),
  system('', '更多');

  const ShareTarget(this.packageName, this.label);

  final String packageName;
  final String label;
}

/// 一次分享的内容（文本 / 文件至少一个）。
class SharePayload {
  const SharePayload({this.text, this.subject, this.path, this.mime});

  final String? text;
  final String? subject;
  final String? path;
  final String? mime;

  bool get isEmpty =>
      (text ?? '').trim().isEmpty && (path ?? '').trim().isEmpty;
}

/// 系统分享通道。
class ShareService {
  const ShareService._();

  static const MethodChannel _channel = MethodChannel('keepsake/share');

  /// 按 [target] 分享；目标 App 未安装时抛 `NOT_INSTALLED`。
  static Future<void> share(ShareTarget target, SharePayload payload) {
    return _channel.invokeMethod<void>('share', <String, Object?>{
      'packageName': target.packageName,
      'text': payload.text,
      'subject': payload.subject,
      'path': payload.path,
      'mime': payload.mime,
    });
  }
}
