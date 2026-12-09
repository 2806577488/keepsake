import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/story/story_session_meta.dart';
import 'package:keepsake/core/story/story_store.dart';

/// v0.4.57：对话页「+」里的叙事态开关，底层就是 `StorySessionMeta.setNarrative`。
/// 这里守两件事（对应 docs/story-device-checklist.md 里可自动化的项）：
/// 1. 开关往返正确：true → 读回 true → false → 读回 false；
/// 2. 插件关闭时零副作用：不写文件、读回永远是 false。
void main() {
  test('叙事态开关往返：开 → 读回开 → 关 → 读回关', () async {
    final Directory dir = await Directory.systemTemp.createTemp('story_on_');
    addTearDown(() async {
      if (dir.existsSync()) await dir.delete(recursive: true);
    });
    final StoryStore store = StoryStore(
      enabled: true,
      directory: () async => dir,
    );
    final StorySessionMeta meta = StorySessionMeta(store: store, clock: () => DateTime(2026, 12, 10));

    expect(await meta.isNarrative('s1'), isFalse);
    expect(await meta.setNarrative('s1', enabled: true), isTrue);
    expect(await meta.isNarrative('s1'), isTrue);
    expect(await meta.setNarrative('s1', enabled: false), isTrue);
    expect(await meta.isNarrative('s1'), isFalse);
  });

  test('文游关闭：setNarrative 返回 false 且不落文件', () async {
    final Directory dir = await Directory.systemTemp.createTemp('story_off_');
    addTearDown(() async {
      if (dir.existsSync()) await dir.delete(recursive: true);
    });
    final StoryStore store = StoryStore(
      enabled: false,
      directory: () async => dir,
    );
    final StorySessionMeta meta = StorySessionMeta(store: store);

    expect(await meta.setNarrative('s1', enabled: true), isFalse);
    expect(await meta.isNarrative('s1'), isFalse);
    expect(dir.listSync(), isEmpty);
  });
}
