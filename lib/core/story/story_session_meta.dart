/// Keepsake（留声）— 文游 v2：**叙事态会话标记**（存在 `story.json` 的 `sessions` 区）。
///
/// 语义（见 `docs/story-narrative-2026-12-10.md`）：
/// - 一个会话可以单独开关叙事态；`sessions[{session_id, story_id, cast_id, narrative, updated_at}]`。
/// - **插件关闭时零副作用**：`StoryStore.enabled == false` 时本类任何方法都不碰磁盘
///   （不解析目录、不读文件、不写文件）。
/// - 写入双保险：`story.json` 的 `sessions` 区是规范位置；同时把状态作为
///   `wy_events`（`narrative-state`）追加进 `StoryStore`，因为 `StoryStore` 的
///   JSON 序列化是封闭的（只写它认识的键），任何一次 store 写入都会丢掉未知键
///   `sessions`。**事件是持久真值**，`sessions` 是可自愈的镜像：
///   读取时先看镜像、丢了再回放事件并补回镜像。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'story_store.dart';

/// `sessions` 区里一条叙事态标记。
@immutable
class StorySessionMark {
  const StorySessionMark({
    required this.sessionId,
    required this.storyId,
    required this.castId,
    required this.narrative,
    required this.updatedAt,
  });

  final String sessionId;
  final String storyId;

  /// 绑定的演员卡（普通角色卡 id = 隔离域）；空串 = 未绑定。
  final String castId;

  /// `true` = 叙事态；`false` = 显式退出叙事态（work 态）。
  final bool narrative;
  final DateTime updatedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'session_id': sessionId,
    'story_id': storyId,
    'cast_id': castId,
    'narrative': narrative ? 1 : 0,
    'updated_at': updatedAt.toIso8601String(),
  };

  Map<String, Object?> toEventPayload() => <String, Object?>{
    'sessionId': sessionId,
    'storyId': storyId,
    'castId': castId,
    'narrative': narrative,
  };

  static StorySessionMark? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final sessionId =
        (raw['session_id'] ?? raw['sessionId'] ?? '').toString().trim();
    if (sessionId.isEmpty) return null;
    final narrativeRaw = raw['narrative'];
    final narrative =
        narrativeRaw == true || narrativeRaw == 1 || narrativeRaw == '1';
    final updatedAt = DateTime.tryParse(
      (raw['updated_at'] ?? raw['updatedAt'] ?? '').toString(),
    );
    return StorySessionMark(
      sessionId: sessionId,
      storyId: (raw['story_id'] ?? raw['storyId'] ?? '').toString().trim(),
      castId: (raw['cast_id'] ?? raw['castId'] ?? '').toString().trim(),
      narrative: narrative,
      updatedAt: updatedAt ?? DateTime.now(),
    );
  }
}

/// 叙事态会话标记的读写器（`story.json` 的 `sessions` 区 + `wy_events` 真值）。
class StorySessionMeta {
  StorySessionMeta({required this.store, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final StoryStore store;
  final DateTime Function() _clock;

  /// `wy_events` 里叙事态状态事件的 kind。
  static const String stateEventKind = 'narrative-state';

  /// 读取一条会话标记：关闭/不存在/解析失败 → `null`。
  ///
  /// 先读 `story.json` 的 `sessions` 镜像；镜像丢了（被 store 写入覆盖）就回放
  /// `wy_events` 里的 `narrative-state`，取最新一条。
  Future<StorySessionMark?> markOf(String sessionId) async {
    final id = sessionId.trim();
    if (id.isEmpty) return null;
    if (!store.enabled) return null;
    final mirror = await _readMirror();
    for (final mark in mirror) {
      if (mark.sessionId == id) return mark;
    }
    final recovered = await _replayEvents(id);
    if (recovered != null) {
      // 自愈：把事件里的状态补回 sessions 镜像（失败静默）。
      await _patchMirror(recovered);
    }
    return recovered;
  }

  /// 便捷：是否叙事态（插件关闭/未标记 → false，零副作用）。
  Future<bool> isNarrative(String sessionId) async {
    final mark = await markOf(sessionId);
    return mark?.narrative ?? false;
  }

  /// 设置/清除叙事态。
  ///
  /// - 插件关闭 → 直接 `false`，不碰磁盘、不追加事件；
  /// - 开启时先追加持久事件（真值），再更新 `sessions` 镜像（规范位置）；
  /// - `storyId` / `castId` 为空时尝试用当前故事/演员卡补全（读已有数据，不新建）。
  Future<bool> setNarrative(
    String sessionId, {
    String storyId = '',
    String castId = '',
    required bool enabled,
  }) async {
    final id = sessionId.trim();
    if (id.isEmpty || !store.enabled) return false;
    var resolvedStory = storyId.trim();
    var resolvedCast = castId.trim();
    if (resolvedStory.isEmpty || resolvedCast.isEmpty) {
      try {
        final snapshot = await store.load();
        final story = snapshot.currentStory;
        if (resolvedStory.isEmpty) resolvedStory = story?.id ?? '';
        if (resolvedCast.isEmpty) {
          resolvedCast = snapshot.castOf(resolvedStory)?.characterId ?? '';
        }
      } catch (_) {
        // 读不到就保持空；叙事态仍可标记，只是没有可注入的演员卡。
      }
    }
    final mark = StorySessionMark(
      sessionId: id,
      storyId: resolvedStory,
      castId: resolvedCast,
      narrative: enabled,
      updatedAt: _clock(),
    );
    // 1) 持久真值：追加事件（store 自己的格式，不会被它后续写入清掉）。
    try {
      await store.appendEvent(
        kind: stateEventKind,
        sessionId: id,
        payload: mark.toEventPayload(),
      );
    } catch (_) {
      // 事件写失败仍尝试镜像（内存/单测场景）。
    }
    // 2) 规范位置：story.json 的 sessions 镜像（只改这一个键）。
    await _patchMirror(mark);
    return true;
  }

  /// 把事件里的状态补回 `sessions` 镜像（供一轮写事件后调用，防止镜像丢失）。
  Future<void> ensureMirror(String sessionId) async {
    final id = sessionId.trim();
    if (id.isEmpty || !store.enabled) return;
    final mark = await markOf(id);
    if (mark != null) await _patchMirror(mark);
  }

  /// 全部标记（只读；关闭时为空）。
  Future<List<StorySessionMark>> allMarks() async {
    if (!store.enabled) return const <StorySessionMark>[];
    return _readMirror();
  }

  // --- 内部：JSON 文件镜像 ------------------------------------------------

  Future<Map<String, Object?>> _readDoc(File file) async {
    try {
      if (!await file.exists()) return <String, Object?>{};
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.cast<String, Object?>();
      }
    } catch (_) {
      // 坏文件按空起步（store 侧也会这样处理）。
    }
    return <String, Object?>{};
  }

  Future<List<StorySessionMark>> _readMirror() async {
    final file = await store.file();
    if (file == null) return const <StorySessionMark>[];
    final doc = await _readDoc(file);
    final raw = doc['sessions'];
    if (raw is! List) return const <StorySessionMark>[];
    final marks = <StorySessionMark>[];
    for (final entry in raw) {
      final mark = StorySessionMark.fromJson(entry);
      if (mark != null) marks.add(mark);
    }
    return marks;
  }

  Future<void> _patchMirror(StorySessionMark mark) async {
    final file = await store.file();
    if (file == null) return;
    try {
      final doc = await _readDoc(file);
      final raw = doc['sessions'];
      final rows = <Object?>[
        if (raw is List) ...raw,
      ];
      final next = <Object?>[
        for (final entry in rows)
          if (entry is Map &&
              (entry['session_id'] ?? entry['sessionId'] ?? '')
                      .toString()
                      .trim() !=
                  mark.sessionId)
            entry,
        mark.toJson(),
      ];
      doc['sessions'] = next;
      await file.parent.create(recursive: true);
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(
        const JsonEncoder.withIndent('  ').convert(doc),
        flush: true,
      );
      await tmp.rename(file.path);
    } catch (_) {
      // 镜像失败不影响真值（事件已写入）。
    }
  }

  Future<StorySessionMark?> _replayEvents(String sessionId) async {
    try {
      final events = await store.events(limit: 200);
      // events 已按 id 倒序（最新在前）。
      for (final event in events) {
        if (event.kind != stateEventKind) continue;
        final payload = event.payload;
        final id = (payload['sessionId'] ?? payload['session_id'] ?? '')
            .toString()
            .trim();
        if (id != sessionId) continue;
        return StorySessionMark.fromJson(<String, Object?>{
          'session_id': sessionId,
          'story_id': payload['storyId'],
          'cast_id': payload['castId'],
          'narrative': payload['narrative'],
          'updated_at': event.createdAt.toIso8601String(),
        });
      }
    } catch (_) {
      // 读失败按未标记处理。
    }
    return null;
  }
}
