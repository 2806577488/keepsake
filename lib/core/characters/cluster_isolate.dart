/// Keepsake（留声）— 把**话题聚类**放到后台 isolate 跑（v0.4.59）。
///
/// 背景：`clusterSessions` 是 O(n²) 两两比较。3587 个会话约 640 万对，
/// 全量跑在 UI isolate 上会把主线程占满（进度条不动、页面点不了）。
/// 这里只换**执行线程**，算法与结果完全不变：
/// - 小批量（<= [kClusterInlineLimit]）直接同步跑，省掉起 isolate 的成本；
/// - 大批量 `Isolate.spawn`，主 isolate 只收进度和结果，UI 不再卡死；
/// - 进度消息每 16 行发一次（聚类本身每行回调，避免消息风暴）。
///
/// isolate 之间只传 Map/List/String（不传自定义对象），避免跨版本的可发送性坑。
library;

import 'dart:async';
import 'dart:isolate';

import 'character_clustering.dart';

/// 少于等于这个数量就在当前 isolate 同步跑（起 isolate 比算一次还贵）。
const int kClusterInlineLimit = 64;

/// 后台聚类：语义与 [clusterSessions] 完全一致，只是不占 UI 线程。
///
/// [onProgress] 在主 isolate 上回调（来自 isolate 消息），可以直接更新 UI。
Future<List<SessionCluster>> clusterSessionsInBackground(
  List<SessionPreview> sessions, {
  double threshold = kClusterThreshold,
  void Function(int done, int total)? onProgress,
}) async {
  if (sessions.length <= kClusterInlineLimit) {
    return clusterSessions(
      sessions,
      threshold: threshold,
      onProgress: onProgress,
    );
  }

  final ReceivePort receive = ReceivePort();
  final Completer<List<SessionCluster>> done =
      Completer<List<SessionCluster>>();
  Isolate? worker;
  try {
    worker = await Isolate.spawn<Map<String, Object?>>(
      _clusterWorker,
      <String, Object?>{
        'port': receive.sendPort,
        'threshold': threshold,
        'sessions': <Map<String, Object?>>[
          for (final SessionPreview preview in sessions) _previewToMap(preview),
        ],
      },
      onError: receive.sendPort,
      onExit: receive.sendPort,
      errorsAreFatal: true,
    );
  } catch (error) {
    receive.close();
    rethrow;
  }

  receive.listen((Object? message) {
    if (message is Map) {
      switch (message['type']) {
        case 'progress':
          final int? at = message['done'] as int?;
          final int? total = message['total'] as int?;
          if (at != null && total != null) onProgress?.call(at, total);
        case 'done':
          if (!done.isCompleted) {
            final List<Object?> rows =
                (message['clusters'] as List<Object?>?) ?? const <Object?>[];
            done.complete(<SessionCluster>[
              for (final Object? row in rows)
                if (row is Map) _clusterFromMap(row),
            ]);
          }
          receive.close();
        case 'error':
          if (!done.isCompleted) {
            done.completeError(StateError('聚类失败：${message['error']}'));
          }
          receive.close();
      }
      return;
    }
    // onExit / onError 会发 null 或 [error, stack]；没有 done 说明 worker 异常退出。
    if (message is List && message.isNotEmpty) {
      if (!done.isCompleted) {
        done.completeError(StateError('聚类 isolate 异常：${message.first}'));
      }
    } else if (!done.isCompleted) {
      done.completeError(StateError('聚类 isolate 提前退出'));
    }
    receive.close();
  });

  try {
    return await done.future;
  } finally {
    worker.kill(priority: Isolate.immediate);
    receive.close();
  }
}

/// isolate 入口：只做反序列化 → 调纯函数 → 回传结果。
void _clusterWorker(Map<String, Object?> request) {
  final SendPort port = request['port']! as SendPort;
  try {
    final List<SessionPreview> previews = <SessionPreview>[
      for (final Object? row in (request['sessions'] as List<Object?>))
        if (row is Map) _previewFromMap(row),
    ];
    final List<SessionCluster> clusters = clusterSessions(
      previews,
      threshold:
          (request['threshold'] as num?)?.toDouble() ?? kClusterThreshold,
      onProgress: (int done, int total) {
        if (done % 16 != 0 && done != total) return;
        port.send(<String, Object?>{
          'type': 'progress',
          'done': done,
          'total': total,
        });
      },
    );
    port.send(<String, Object?>{
      'type': 'done',
      'clusters': <Map<String, Object?>>[
        for (final SessionCluster cluster in clusters) _clusterToMap(cluster),
      ],
    });
  } catch (error) {
    port.send(<String, Object?>{'type': 'error', 'error': '$error'});
  }
}

Map<String, Object?> _previewToMap(SessionPreview preview) => <String, Object?>{
  'id': preview.sessionId,
  'title': preview.title,
  'users': preview.userTexts,
  'assistant': preview.assistantText,
  'count': preview.messageCount,
};

SessionPreview _previewFromMap(Map<Object?, Object?> row) => SessionPreview(
  sessionId: (row['id'] ?? '').toString(),
  title: (row['title'] ?? '').toString(),
  userTexts: <String>[
    for (final Object? value
        in (row['users'] as List<Object?>? ?? const <Object?>[]))
      value.toString(),
  ],
  assistantText: (row['assistant'] ?? '').toString(),
  messageCount: (row['count'] as num?)?.toInt() ?? 0,
);

Map<String, Object?> _clusterToMap(SessionCluster cluster) => <String, Object?>{
  'ids': cluster.sessionIds,
  'title': cluster.title,
  'terms': cluster.topicTerms,
};

SessionCluster _clusterFromMap(Map<Object?, Object?> row) => SessionCluster(
  sessionIds: <String>[
    for (final Object? value
        in (row['ids'] as List<Object?>? ?? const <Object?>[]))
      value.toString(),
  ],
  title: (row['title'] ?? '').toString(),
  topicTerms: <String>[
    for (final Object? value
        in (row['terms'] as List<Object?>? ?? const <Object?>[]))
      value.toString(),
  ],
);
