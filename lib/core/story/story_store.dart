/// Keepsake（留声）— 文游插件：**独立存储**（JSON 文件，不碰 brain 的 drift 库）。
///
/// 定位（见 `docs/story-plugin-2026-12-10.md` 与 `story-work/wenyou/DESIGN-wenyou-plugin.md`）：
/// - 文游是 App 里的**独立可选插件，默认关**；数据独立于大脑（不建 brain 表、不写 brain 行）。
/// - 开关关闭时**零副作用**：本类在 `enabled == false` 时既不解析目录、也不读/写文件
///   （连目录都不创建）；所有读返回空、所有写返回 `null` / `false`。
/// - 开启后懒加载：第一次 `load()` 才读 `<应用支持目录>/wenyou/story.json`；
///   第一次写才创建目录与文件。
/// - 表语义对齐设计文档的 `wy_*`（story / cast_binding / belief / vocabulary / object /
///   felt / events），字段用 snake_case 持久化，方便与参考实现/夹具对读。
/// - **不 import drift / database.dart**：存储层与大脑完全解耦；关联只存 `character_id`
///   字符串引用（普通角色卡 id = 隔离域），不建外键、不读写 brain 表。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../settings.dart';
import 'story_voice.dart';

/// 当前存储格式版本（本插件自己的版本，与 brain schema 无关）。
const int kStoryStoreSchemaVersion = 1;

/// 默认文件名（放在 `<应用支持目录>/wenyou/` 下）。
const String kStoryStoreFileName = 'story.json';

/// Story 持久化目录解析器（App 用 `path_provider`；测试注入临时目录）。
typedef StoryDirectoryResolver = Future<Directory> Function();

/// 一段时间戳工具（测试可注入固定时钟）。
typedef StoryClock = DateTime Function();

// ---------------------------------------------------------------------------
// 数据模型
// ---------------------------------------------------------------------------

/// 一部「剧情」（文游工作区）：绑定一张普通角色卡作为隔离域。
///
/// 剧情本身只存叙事设定（`scene`），**不存任何记忆/事实**；记忆仍只读 brain。
@immutable
class StoryDoc {
  const StoryDoc({
    required this.id,
    required this.title,
    required this.scene,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String title;

  /// 当前叙事场景/设定（自由文本，用户可改）。
  final String scene;
  final DateTime createdAt;
  final DateTime updatedAt;

  StoryDoc copyWith({String? title, String? scene, DateTime? updatedAt}) =>
      StoryDoc(
        id: id,
        title: title ?? this.title,
        scene: scene ?? this.scene,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'title': title,
    'scene': scene,
    'created_at': createdAt.toIso8601String(),
    'updated_at': updatedAt.toIso8601String(),
  };

  static StoryDoc? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = (raw['id'] ?? '').toString().trim();
    if (id.isEmpty) return null;
    final createdAt = DateTime.tryParse(
      (raw['created_at'] ?? raw['createdAt'] ?? '').toString(),
    );
    final updatedAt = DateTime.tryParse(
      (raw['updated_at'] ?? raw['updatedAt'] ?? '').toString(),
    );
    return StoryDoc(
      id: id,
      title: (raw['title'] ?? '').toString(),
      scene: (raw['scene'] ?? '').toString(),
      createdAt: createdAt ?? DateTime.now(),
      updatedAt: updatedAt ?? createdAt ?? DateTime.now(),
    );
  }
}

/// 演员卡绑定：剧情 → 普通角色卡（brain 的隔离域，**只读**）。
@immutable
class StoryCastBinding {
  const StoryCastBinding({
    required this.storyId,
    required this.characterId,
    required this.roleName,
    required this.createdAt,
  });

  final String storyId;
  final String characterId;

  /// 在本剧情里给这张卡起的称呼（空 = 用卡自己的名字）。
  final String roleName;
  final DateTime createdAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'story_id': storyId,
    'character_id': characterId,
    'role_name': roleName,
    'created_at': createdAt.toIso8601String(),
  };

  static StoryCastBinding? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final storyId = (raw['story_id'] ?? raw['storyId'] ?? '').toString().trim();
    final characterId = (raw['character_id'] ?? raw['characterId'] ?? '')
        .toString()
        .trim();
    if (storyId.isEmpty || characterId.isEmpty) return null;
    return StoryCastBinding(
      storyId: storyId,
      characterId: characterId,
      roleName: (raw['role_name'] ?? raw['roleName'] ?? '').toString(),
      createdAt:
          DateTime.tryParse(
            (raw['created_at'] ?? raw['createdAt'] ?? '').toString(),
          ) ??
          DateTime.now(),
    );
  }
}

/// 叙事里的「物」（anchor 可引用；最小 registry）。
@immutable
class StoryObject {
  const StoryObject({
    required this.characterId,
    required this.name,
    required this.description,
    required this.createdAt,
  });

  final String characterId;
  final String name;
  final String description;
  final DateTime createdAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'character_id': characterId,
    'name': name,
    'description': description,
    'created_at': createdAt.toIso8601String(),
  };

  static StoryObject? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final characterId = (raw['character_id'] ?? raw['characterId'] ?? '')
        .toString()
        .trim();
    final name = (raw['name'] ?? '').toString().trim();
    if (characterId.isEmpty || name.isEmpty) return null;
    return StoryObject(
      characterId: characterId,
      name: name,
      description: (raw['description'] ?? '').toString(),
      createdAt:
          DateTime.tryParse(
            (raw['created_at'] ?? raw['createdAt'] ?? '').toString(),
          ) ??
          DateTime.now(),
    );
  }
}

/// 即时体验 felt（每轮 X；只影响措辞，不注入为事实）。
@immutable
class StoryFelt {
  const StoryFelt({
    required this.sessionId,
    required this.turnId,
    required this.valence,
    required this.arousal,
    required this.focus,
    required this.createdAt,
  });

  final String sessionId;
  final String turnId;
  final double? valence;
  final double? arousal;
  final String focus;
  final DateTime createdAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'session_id': sessionId,
    'turn_id': turnId,
    'valence': valence,
    'arousal': arousal,
    'focus': focus,
    'created_at': createdAt.toIso8601String(),
  };

  static StoryFelt? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final sessionId = (raw['session_id'] ?? raw['sessionId'] ?? '')
        .toString()
        .trim();
    final turnId = (raw['turn_id'] ?? raw['turnId'] ?? '').toString().trim();
    if (sessionId.isEmpty || turnId.isEmpty) return null;
    return StoryFelt(
      sessionId: sessionId,
      turnId: turnId,
      valence: (raw['valence'] as num?)?.toDouble(),
      arousal: (raw['arousal'] as num?)?.toDouble(),
      focus: (raw['focus'] ?? '').toString(),
      createdAt:
          DateTime.tryParse(
            (raw['created_at'] ?? raw['createdAt'] ?? '').toString(),
          ) ??
          DateTime.now(),
    );
  }
}

/// 观测事件（append-only；与 brain 的日志分离）。
@immutable
class StoryEvent {
  const StoryEvent({
    required this.id,
    required this.sessionId,
    required this.kind,
    required this.payload,
    required this.createdAt,
  });

  final int id;
  final String? sessionId;

  /// `voice-out-of-vocab` / `voice-self-quote` / `belief-rejected` /
  /// `episode-metaphor-flattened` / `belief-conflict-unaware` / `voice-work-leak`
  /// 等（见设计 §5）。
  final String kind;
  final Map<String, Object?> payload;
  final DateTime createdAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'session_id': sessionId,
    'kind': kind,
    'payload': payload,
    'created_at': createdAt.toIso8601String(),
  };

  static StoryEvent? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final kind = (raw['kind'] ?? '').toString().trim();
    if (kind.isEmpty) return null;
    final payload = raw['payload'];
    return StoryEvent(
      id: raw['id'] is num ? (raw['id'] as num).toInt() : 0,
      sessionId: (raw['session_id'] ?? raw['sessionId'])?.toString(),
      kind: kind,
      payload: payload is Map
          ? payload.map((key, value) => MapEntry(key.toString(), value))
          : const <String, Object?>{},
      createdAt:
          DateTime.tryParse(
            (raw['created_at'] ?? raw['createdAt'] ?? '').toString(),
          ) ??
          DateTime.now(),
    );
  }
}

/// 模型抽取出的、等用户批准的候选（belief 或 vocabulary）。
///
/// 未批准前**不进注入**；批准时转换成正式信念/词条并删除候选。
@immutable
class StoryPendingCandidate {
  const StoryPendingCandidate({
    required this.id,
    required this.storyId,
    required this.characterId,
    required this.kind,
    required this.createdAt,
    this.topic = '',
    this.statement = '',
    this.anchor = '',
    this.confidence = 0.5,
    this.term = '',
    this.definition = '',
    this.origin = 'model_proposed',
  });

  final String id;
  final String storyId;
  final String characterId;

  /// `belief` | `vocabulary`。
  final String kind;
  final DateTime createdAt;

  // belief 字段
  final String topic;
  final String statement;
  final String anchor;
  final double confidence;

  // vocabulary 字段
  final String term;
  final String definition;
  final String origin;

  bool get isBelief => kind == 'belief';

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'story_id': storyId,
    'character_id': characterId,
    'kind': kind,
    'topic': topic,
    'statement': statement,
    'anchor': anchor,
    'confidence': confidence,
    'term': term,
    'definition': definition,
    'origin': origin,
    'created_at': createdAt.toIso8601String(),
  };

  static StoryPendingCandidate? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = (raw['id'] ?? '').toString().trim();
    final storyId = (raw['story_id'] ?? raw['storyId'] ?? '').toString().trim();
    final kind = (raw['kind'] ?? '').toString().trim();
    if (id.isEmpty || storyId.isEmpty) return null;
    if (kind != 'belief' && kind != 'vocabulary') return null;
    final confidence = raw['confidence'];
    return StoryPendingCandidate(
      id: id,
      storyId: storyId,
      characterId: (raw['character_id'] ?? raw['characterId'] ?? '')
          .toString()
          .trim(),
      kind: kind,
      createdAt:
          DateTime.tryParse(
            (raw['created_at'] ?? raw['createdAt'] ?? '').toString(),
          ) ??
          DateTime.now(),
      topic: (raw['topic'] ?? '').toString(),
      statement: (raw['statement'] ?? '').toString(),
      anchor: (raw['anchor'] ?? '').toString(),
      confidence: confidence is num ? confidence.toDouble() : 0.5,
      term: (raw['term'] ?? '').toString(),
      definition: (raw['definition'] ?? '').toString(),
      origin: (raw['origin'] ?? 'model_proposed').toString(),
    );
  }
}

/// 一次读取的只读快照（UI 直接 watch 它，不暴露可变内部结构）。
@immutable
class StorySnapshot {
  const StorySnapshot({
    required this.stories,
    required this.currentStoryId,
    required this.castBindings,
    required this.beliefs,
    required this.vocabulary,
    required this.objects,
    required this.felt,
    required this.events,
    this.pending = const <StoryPendingCandidate>[],
  });

  static const StorySnapshot empty = StorySnapshot(
    stories: <StoryDoc>[],
    currentStoryId: null,
    castBindings: <StoryCastBinding>[],
    beliefs: <WenyouBelief>[],
    vocabulary: <({String characterId, WenyouVocabulary entry})>[],
    objects: <StoryObject>[],
    felt: <StoryFelt>[],
    events: <StoryEvent>[],
  );

  final List<StoryDoc> stories;
  final String? currentStoryId;
  final List<StoryCastBinding> castBindings;

  /// 全部角色的信念（按角色分区由 `characterId` 字段表达）。
  final List<WenyouBelief> beliefs;

  /// 词汇（带角色作用域：同一张卡在多个剧情共享自己的说法）。
  final List<({String characterId, WenyouVocabulary entry})> vocabulary;

  final List<StoryObject> objects;
  final List<StoryFelt> felt;
  final List<StoryEvent> events;

  /// 由模型抽取、等用户批准的候选（未批准前不进注入）。
  final List<StoryPendingCandidate> pending;

  /// 某剧情的待批准候选。
  List<StoryPendingCandidate> pendingOf(String storyId) =>
      <StoryPendingCandidate>[
        for (final row in pending)
          if (row.storyId == storyId) row,
      ];

  bool get isEmpty => stories.isEmpty;

  StoryDoc? get currentStory {
    final id = currentStoryId;
    if (id == null) return stories.isEmpty ? null : stories.first;
    for (final story in stories) {
      if (story.id == id) return story;
    }
    return stories.isEmpty ? null : stories.first;
  }

  StoryDoc? story(String? id) {
    if (id == null) return null;
    for (final story in stories) {
      if (story.id == id) return story;
    }
    return null;
  }

  StoryCastBinding? castOf(String? storyId) {
    if (storyId == null) return null;
    for (final binding in castBindings) {
      if (binding.storyId == storyId) return binding;
    }
    return null;
  }

  /// 某角色的有效信念（未被修正的旧行不返回）。
  List<WenyouBelief> activeBeliefs(String? characterId) {
    final who = (characterId ?? '').trim();
    if (who.isEmpty) return const <WenyouBelief>[];
    return <WenyouBelief>[
      for (final belief in beliefs)
        if (belief.characterId == who && !belief.isSuperseded) belief,
    ];
  }

  /// 某角色的全部信念（含历史版本，用于展示修正链）。
  List<WenyouBelief> allBeliefs(String? characterId) {
    final who = (characterId ?? '').trim();
    if (who.isEmpty) return const <WenyouBelief>[];
    return <WenyouBelief>[
      for (final belief in beliefs)
        if (belief.characterId == who) belief,
    ];
  }

  List<WenyouVocabulary> vocabularyOf(String? characterId) {
    final who = (characterId ?? '').trim();
    if (who.isEmpty) return const <WenyouVocabulary>[];
    return <WenyouVocabulary>[
      for (final row in vocabulary)
        if (row.characterId == who) row.entry,
    ];
  }

  /// 已批准的词（只有这些可注入）。
  List<WenyouVocabulary> approvedVocabularyOf(String? characterId) =>
      vocabularyOf(characterId).where((entry) => entry.approved).toList();

  List<StoryObject> objectsOf(String? characterId) {
    final who = (characterId ?? '').trim();
    if (who.isEmpty) return const <StoryObject>[];
    return <StoryObject>[
      for (final object in objects)
        if (object.characterId == who) object,
    ];
  }
}

// ---------------------------------------------------------------------------
// 内部：JSON 文档
// ---------------------------------------------------------------------------

class _StoryData {
  _StoryData({
    this.currentStoryId,
    List<StoryDoc>? stories,
    List<StoryCastBinding>? castBindings,
    List<WenyouBelief>? beliefs,
    List<({String characterId, WenyouVocabulary entry})>? vocabulary,
    List<StoryObject>? objects,
    List<StoryFelt>? felt,
    List<StoryEvent>? events,
    List<StoryPendingCandidate>? pending,
  }) : stories = stories ?? <StoryDoc>[],
       castBindings = castBindings ?? <StoryCastBinding>[],
       beliefs = beliefs ?? <WenyouBelief>[],
       vocabulary =
           vocabulary ?? <({String characterId, WenyouVocabulary entry})>[],
       objects = objects ?? <StoryObject>[],
       felt = felt ?? <StoryFelt>[],
       events = events ?? <StoryEvent>[],
       pending = pending ?? <StoryPendingCandidate>[];

  String? currentStoryId;
  final List<StoryDoc> stories;
  final List<StoryCastBinding> castBindings;
  final List<WenyouBelief> beliefs;
  final List<({String characterId, WenyouVocabulary entry})> vocabulary;
  final List<StoryObject> objects;
  final List<StoryFelt> felt;
  final List<StoryEvent> events;
  final List<StoryPendingCandidate> pending;

  Map<String, Object?> toJson() => <String, Object?>{
    'schema': kStoryStoreSchemaVersion,
    'current_story_id': currentStoryId,
    'stories': <Object?>[for (final story in stories) story.toJson()],
    'cast_bindings': <Object?>[
      for (final binding in castBindings) binding.toJson(),
    ],
    'beliefs': <Object?>[for (final belief in beliefs) belief.toJson()],
    'vocabulary': <Object?>[
      for (final row in vocabulary)
        <String, Object?>{
          'character_id': row.characterId,
          ...row.entry.toJson(),
        },
    ],
    'objects': <Object?>[for (final object in objects) object.toJson()],
    'felt': <Object?>[for (final row in felt) row.toJson()],
    'events': <Object?>[for (final event in events) event.toJson()],
    'pending': <Object?>[for (final row in pending) row.toJson()],
  };

  static _StoryData fromJson(Object? raw) {
    if (raw is! Map) return _StoryData();
    List<Object?> listOf(Object? value) =>
        value is List ? List<Object?>.of(value) : const <Object?>[];

    final beliefs = listOf(raw['beliefs'])
        .map(WenyouBelief.fromJson)
        .whereType<WenyouBelief>()
        .toList(growable: false);
    final vocabulary = <({String characterId, WenyouVocabulary entry})>[];
    for (final row in listOf(raw['vocabulary'])) {
      if (row is! Map) continue;
      final characterId = (row['character_id'] ?? row['characterId'] ?? '')
          .toString()
          .trim();
      final entry = WenyouVocabulary.fromJson(row);
      if (characterId.isEmpty || entry == null) continue;
      vocabulary.add((characterId: characterId, entry: entry));
    }
    final objects = listOf(raw['objects'])
        .map(StoryObject.fromJson)
        .whereType<StoryObject>()
        .toList(growable: false);
    final felt = listOf(raw['felt'])
        .map(StoryFelt.fromJson)
        .whereType<StoryFelt>()
        .toList(growable: false);
    final events = listOf(raw['events'])
        .map(StoryEvent.fromJson)
        .whereType<StoryEvent>()
        .toList(growable: false);
    final pending = listOf(raw['pending'])
        .map(StoryPendingCandidate.fromJson)
        .whereType<StoryPendingCandidate>()
        .toList(growable: false);
    final currentStoryId = (raw['current_story_id'] ?? raw['currentStoryId'])
        ?.toString()
        .trim();
    return _StoryData(
      currentStoryId: (currentStoryId == null || currentStoryId.isEmpty)
          ? null
          : currentStoryId,
      stories: listOf(raw['stories'])
          .map(StoryDoc.fromJson)
          .whereType<StoryDoc>()
          .toList(growable: false),
      castBindings: listOf(raw['cast_bindings'])
          .map(StoryCastBinding.fromJson)
          .whereType<StoryCastBinding>()
          .toList(growable: false),
      beliefs: beliefs,
      vocabulary: vocabulary,
      objects: objects,
      felt: felt,
      events: events,
      pending: pending,
    );
  }
}

// ---------------------------------------------------------------------------
// StoryStore
// ---------------------------------------------------------------------------

/// 文游插件的独立存储。
///
/// 构造时不碰磁盘；`enabled == false` 时**任何方法都不碰磁盘**（零副作用）。
class StoryStore {
  StoryStore({
    required this.enabled,
    StoryDirectoryResolver? directory,
    StoryClock? clock,
  }) : _resolveDirectory = directory,
       _clock = clock ?? DateTime.now;

  /// 开关：来自 `Settings.storyModeEnabled`（由 Riverpod provider 传入）。
  final bool enabled;
  final StoryDirectoryResolver? _resolveDirectory;
  final StoryClock _clock;

  _StoryData? _cache;
  bool _loaded = false;

  /// 持久化文件（未启用或未定位目录时为 null；**不创建目录**）。
  Future<File?> file() async {
    if (!enabled) return null;
    final resolver = _resolveDirectory;
    if (resolver == null) return null;
    try {
      final dir = await resolver();
      return File(p.join(dir.path, kStoryStoreFileName));
    } catch (_) {
      return null;
    }
  }

  /// 读快照：关闭时返回空（不碰磁盘）；开启时懒加载文件。
  Future<StorySnapshot> load() async {
    if (!enabled) return StorySnapshot.empty;
    final data = await _ensureLoaded();
    return _snapshotOf(data);
  }

  /// 某角色当前有效的信念（关闭时为空）。
  Future<List<WenyouBelief>> beliefsOf(String characterId) async =>
      (await load()).activeBeliefs(characterId);

  /// 某角色的词表（关闭时为空）。
  Future<List<WenyouVocabulary>> vocabularyOf(String characterId) async =>
      (await load()).vocabularyOf(characterId);

  // --- story CRUD ---------------------------------------------------------

  Future<StoryDoc?> createStory({
    required String title,
    String scene = '',
  }) async {
    if (!enabled) return null;
    final trimmed = title.trim();
    if (trimmed.isEmpty) return null;
    final data = await _ensureLoaded();
    final now = _clock();
    final story = StoryDoc(
      id: _newId('story'),
      title: trimmed,
      scene: scene.trim(),
      createdAt: now,
      updatedAt: now,
    );
    data.stories.add(story);
    data.currentStoryId ??= story.id;
    if (!await _flush(data)) return null;
    return story;
  }

  Future<StoryDoc?> updateStory({
    required String id,
    String? title,
    String? scene,
  }) async {
    if (!enabled) return null;
    final data = await _ensureLoaded();
    final index = data.stories.indexWhere((story) => story.id == id);
    if (index < 0) return null;
    final next = data.stories[index].copyWith(
      title: title?.trim(),
      scene: scene?.trim(),
      updatedAt: _clock(),
    );
    data.stories[index] = next;
    return await _flush(data) ? next : null;
  }

  /// 删除剧情：只删本插件的剧情与其演员卡绑定；信念/词汇按角色保留（考古用）。
  Future<bool> deleteStory(String id) async {
    if (!enabled) return false;
    final data = await _ensureLoaded();
    final before = data.stories.length;
    data.stories.removeWhere((story) => story.id == id);
    data.castBindings.removeWhere((binding) => binding.storyId == id);
    if (data.currentStoryId == id) {
      data.currentStoryId = data.stories.isEmpty ? null : data.stories.first.id;
    }
    if (data.stories.length == before) return false;
    return _flush(data);
  }

  Future<bool> selectStory(String? id) async {
    if (!enabled) return false;
    final data = await _ensureLoaded();
    final target = (id ?? '').trim();
    if (target.isEmpty) {
      data.currentStoryId = data.stories.isEmpty ? null : data.stories.first.id;
      return _flush(data);
    }
    if (!data.stories.any((story) => story.id == target)) return false;
    data.currentStoryId = target;
    return _flush(data);
  }

  // --- cast binding -------------------------------------------------------

  /// 绑定演员卡（普通角色卡 id = 隔离域）；同一剧情只保留一张卡。
  Future<StoryCastBinding?> bindCast({
    required String storyId,
    required String characterId,
    String roleName = '',
  }) async {
    if (!enabled) return null;
    final who = characterId.trim();
    if (who.isEmpty) return null;
    final data = await _ensureLoaded();
    if (!data.stories.any((story) => story.id == storyId)) return null;
    final binding = StoryCastBinding(
      storyId: storyId,
      characterId: who,
      roleName: roleName.trim(),
      createdAt: _clock(),
    );
    data.castBindings.removeWhere((row) => row.storyId == storyId);
    data.castBindings.add(binding);
    return await _flush(data) ? binding : null;
  }

  Future<bool> unbindCast(String storyId) async {
    if (!enabled) return false;
    final data = await _ensureLoaded();
    final before = data.castBindings.length;
    data.castBindings.removeWhere((binding) => binding.storyId == storyId);
    if (data.castBindings.length == before) return false;
    return _flush(data);
  }

  // --- belief -------------------------------------------------------------

  /// 新增一条信念（校验见 [createBelief]；非法候选记 `belief-rejected`）。
  ///
  /// 需要该剧情已绑定演员卡（信念按 `character_id` 隔离）。
  Future<WenyouBelief?> addBelief({
    required String storyId,
    required String statement,
    required String anchor,
    required double confidence,
    String topic = '',
    String? evidenceTurnId,
    bool narrative = true,
  }) async {
    if (!enabled) return null;
    final data = await _ensureLoaded();
    final binding = _bindingOf(data, storyId);
    if (binding == null) {
      await _appendEventLocked(data, 'belief-rejected', <String, Object?>{
        'reason': 'no-cast',
        'storyId': storyId,
      });
      return null;
    }
    final belief = createBelief(
      characterId: binding.characterId,
      statement: statement,
      anchor: anchor,
      confidence: confidence,
      topic: topic,
      evidenceTurnId: evidenceTurnId,
      narrative: narrative,
    );
    if (belief == null) {
      await _appendEventLocked(data, 'belief-rejected', <String, Object?>{
        'reason': 'invalid',
        'storyId': storyId,
      });
      return null;
    }
    data.beliefs.add(belief);
    return await _flush(data) ? belief : null;
  }

  /// 修正信念：插新行 + 旧行 `supersededBy = 新 id`（旧行永不删）。
  Future<WenyouBelief?> reviseBelief({
    required String oldId,
    required String statement,
    required String anchor,
    required double confidence,
    String topic = '',
    String? evidenceTurnId,
  }) async {
    if (!enabled) return null;
    final data = await _ensureLoaded();
    final index = data.beliefs.indexWhere((belief) => belief.id == oldId);
    if (index < 0) return null;
    final old = data.beliefs[index];
    final next = createBelief(
      characterId: old.characterId,
      statement: statement,
      anchor: anchor,
      confidence: confidence,
      topic: topic,
      evidenceTurnId: evidenceTurnId,
      narrative: old.narrative,
    );
    if (next == null) return null;
    final superseded = supersedeBelief(old, next.id);
    if (superseded == null) return null;
    data.beliefs[index] = superseded;
    data.beliefs.add(next);
    return await _flush(data) ? next : null;
  }

  // --- vocabulary ---------------------------------------------------------

  /// 新增一条词。
  ///
  /// `approved` 不传时按来源决定：`model_proposed` 默认未批准（必须用户点确认），
  /// 其余来源（用户说过 / 世界里的物 / 导入）默认已批准。
  Future<WenyouVocabulary?> addVocabulary({
    required String storyId,
    required String term,
    String definition = '',
    String origin = 'user_said',
    bool? approved,
  }) async {
    if (!enabled) return null;
    final data = await _ensureLoaded();
    final binding = _bindingOf(data, storyId);
    if (binding == null) return null;
    final normalized = vocabularyTerm(term);
    if (normalized == null) return null;
    final normalizedOrigin = originOf(origin);
    final duplicate = data.vocabulary.any(
      (row) =>
          row.characterId == binding.characterId &&
          row.entry.term == normalized,
    );
    if (duplicate) return null;
    final entry = WenyouVocabulary(
      term: normalized,
      definition: definition.trim(),
      origin: normalizedOrigin,
      approved: approved ?? normalizedOrigin != 'model_proposed',
      createdAt: _clock(),
    );
    data.vocabulary.add((characterId: binding.characterId, entry: entry));
    return await _flush(data) ? entry : null;
  }

  /// 批准一条词（`model_proposed` 必须批准后才可注入）。
  Future<bool> approveVocabulary({
    required String storyId,
    required String term,
  }) async {
    if (!enabled) return false;
    final data = await _ensureLoaded();
    final binding = _bindingOf(data, storyId);
    if (binding == null) return false;
    final normalized = vocabularyTerm(term);
    if (normalized == null) return false;
    final index = data.vocabulary.indexWhere(
      (row) =>
          row.characterId == binding.characterId &&
          row.entry.term == normalized,
    );
    if (index < 0) return false;
    data.vocabulary[index] = (
      characterId: binding.characterId,
      entry: data.vocabulary[index].entry.copyWith(approved: true),
    );
    return _flush(data);
  }

  // --- pending candidates（LLM 抽取，等用户批准）---------------------------

  /// 某剧情的待批准候选（未批准前不参与注入）。
  Future<List<StoryPendingCandidate>> pendingOf(String storyId) async {
    final data = await load();
    return List<StoryPendingCandidate>.unmodifiable(<StoryPendingCandidate>[
      for (final row in data.pending)
        if (row.storyId == storyId) row,
    ]);
  }

  /// 追加候选（去重、限量）；返回实际新增数。
  ///
  /// 去重口径：同剧情 + 同角色 + (belief: topic+statement；vocabulary: term)。
  /// 已存在于正式信念/词表里的也跳过，避免重复审批。
  Future<int> addPendingCandidates(
    String storyId,
    List<StoryPendingCandidate> candidates, {
    int limit = 30,
  }) async {
    if (!enabled) return 0;
    final data = await _ensureLoaded();
    final binding = _bindingOf(data, storyId);
    if (binding == null || candidates.isEmpty) return 0;

    bool dupe(StoryPendingCandidate row) {
      for (final existing in data.pending) {
        if (existing.storyId != row.storyId) continue;
        if (existing.characterId != row.characterId) continue;
        if (existing.kind != row.kind) continue;
        if (row.isBelief) {
          if (existing.topic.trim() == row.topic.trim() &&
              existing.statement.trim() == row.statement.trim()) {
            return true;
          }
        } else if (existing.term.trim() == row.term.trim()) {
          return true;
        }
      }
      if (row.isBelief) {
        for (final belief in data.beliefs) {
          if (belief.characterId == row.characterId &&
              belief.statement.trim() == row.statement.trim()) {
            return true;
          }
        }
      } else {
        for (final entry in data.vocabulary) {
          if (entry.characterId == row.characterId &&
              entry.entry.term == row.term.trim()) {
            return true;
          }
        }
      }
      return false;
    }

    var added = 0;
    for (final candidate in candidates) {
      if (data.pending.length >= limit) break;
      final row = StoryPendingCandidate(
        id: _newId('pending'),
        storyId: storyId,
        characterId: binding.characterId,
        kind: candidate.kind,
        createdAt: _clock(),
        topic: candidate.topic,
        statement: candidate.statement,
        anchor: candidate.anchor,
        confidence: candidate.confidence,
        term: candidate.term,
        definition: candidate.definition,
        origin: candidate.origin,
      );
      if (dupe(row)) continue;
      data.pending.add(row);
      added += 1;
    }
    if (added == 0) return 0;
    await _appendEventLocked(
      data,
      'pending-candidates-added',
      <String, Object?>{'storyId': storyId, 'added': added},
    );
    return await _flush(data) ? added : 0;
  }

  /// 批准一条候选：转成正式信念（参与注入）或已批准的词；候选行删除。
  Future<bool> approvePending(String pendingId) async {
    if (!enabled) return false;
    final data = await _ensureLoaded();
    final index = data.pending.indexWhere((row) => row.id == pendingId);
    if (index < 0) return false;
    final row = data.pending[index];
    final binding = _bindingOf(data, row.storyId);
    if (binding == null || binding.characterId != row.characterId) return false;

    if (row.isBelief) {
      final belief = createBelief(
        characterId: row.characterId,
        statement: row.statement,
        anchor: row.anchor,
        confidence: row.confidence,
        topic: row.topic,
        narrative: true,
      );
      if (belief == null) {
        await _appendEventLocked(
          data,
          'pending-approve-failed',
          <String, Object?>{
            'kind': row.kind,
            'id': row.id,
            'reason': 'invalid',
          },
        );
        return false;
      }
      data.beliefs.add(belief);
    } else {
      final normalized = vocabularyTerm(row.term);
      if (normalized == null) {
        await _appendEventLocked(
          data,
          'pending-approve-failed',
          <String, Object?>{
            'kind': row.kind,
            'id': row.id,
            'reason': 'invalid-term',
          },
        );
        return false;
      }
      final exists = data.vocabulary.any(
        (entry) =>
            entry.characterId == row.characterId &&
            entry.entry.term == normalized,
      );
      if (!exists) {
        data.vocabulary.add((
          characterId: row.characterId,
          entry: WenyouVocabulary(
            term: normalized,
            definition: row.definition,
            origin: originOf(row.origin),
            approved: true,
            createdAt: _clock(),
          ),
        ));
      }
    }
    data.pending.removeAt(index);
    await _appendEventLocked(data, 'pending-approved', <String, Object?>{
      'kind': row.kind,
      'storyId': row.storyId,
    });
    return _flush(data);
  }

  /// 拒绝/丢弃一条候选（只删候选，不动正式数据）。
  Future<bool> rejectPending(String pendingId) async {
    if (!enabled) return false;
    final data = await _ensureLoaded();
    final index = data.pending.indexWhere((row) => row.id == pendingId);
    if (index < 0) return false;
    final row = data.pending.removeAt(index);
    await _appendEventLocked(data, 'pending-rejected', <String, Object?>{
      'kind': row.kind,
      'storyId': row.storyId,
    });
    return _flush(data);
  }

  /// 本会话自上一次抽取以来落库的叙事轮数（自适应触发用）。
  ///
  /// 以「最后一次 story-extraction / story-extraction-failed 事件」为界；
  /// 从未抽过时返回本会话全部叙事轮数。插件关时返回 0（不碰磁盘）。
  Future<int> turnsSinceLastExtraction(String sessionId) async {
    if (!enabled) return 0;
    final data = await _ensureLoaded();
    var lastExtraction = -1;
    for (var index = 0; index < data.events.length; index += 1) {
      final event = data.events[index];
      if (event.sessionId != sessionId) continue;
      if (event.kind == 'story-extraction' ||
          event.kind == 'story-extraction-failed') {
        lastExtraction = index;
      }
    }
    var count = 0;
    for (
      var index = lastExtraction + 1;
      index < data.events.length;
      index += 1
    ) {
      final event = data.events[index];
      if (event.sessionId == sessionId && event.kind == 'narrative-turn') {
        count += 1;
      }
    }
    return count;
  }

  /// 本会话已落库的叙事轮数（抽取节流用）。
  Future<int> narrativeTurnCount(String sessionId) async {
    if (!enabled) return 0;
    final data = await _ensureLoaded();
    var count = 0;
    for (final event in data.events) {
      if (event.kind == 'narrative-turn' && event.sessionId == sessionId) {
        count += 1;
      }
    }
    return count;
  }

  // --- objects ------------------------------------------------------------

  Future<StoryObject?> addObject({
    required String storyId,
    required String name,
    String description = '',
  }) async {
    if (!enabled) return null;
    final data = await _ensureLoaded();
    final binding = _bindingOf(data, storyId);
    if (binding == null) return null;
    final value = name.trim();
    if (value.isEmpty) return null;
    final object = StoryObject(
      characterId: binding.characterId,
      name: value,
      description: description.trim(),
      createdAt: _clock(),
    );
    data.objects.add(object);
    return await _flush(data) ? object : null;
  }

  // --- felt / events ------------------------------------------------------

  Future<StoryFelt?> recordFelt({
    required String sessionId,
    required String turnId,
    double? valence,
    double? arousal,
    String focus = '',
  }) async {
    if (!enabled) return null;
    final data = await _ensureLoaded();
    final row = StoryFelt(
      sessionId: sessionId.trim(),
      turnId: turnId.trim(),
      valence: valence,
      arousal: arousal,
      focus: focus.trim(),
      createdAt: _clock(),
    );
    if (row.sessionId.isEmpty || row.turnId.isEmpty) return null;
    data.felt.add(row);
    return await _flush(data) ? row : null;
  }

  Future<void> appendEvent({
    required String kind,
    String? sessionId,
    Map<String, Object?> payload = const <String, Object?>{},
  }) async {
    if (!enabled) return;
    final data = await _ensureLoaded();
    await _appendEventLocked(data, kind, payload, sessionId: sessionId);
    await _flush(data);
  }

  Future<List<StoryEvent>> events({int limit = 50}) async {
    final data = await load();
    final rows = List<StoryEvent>.of(data.events)
      ..sort((left, right) => right.id.compareTo(left.id));
    return List<StoryEvent>.unmodifiable(rows.take(limit));
  }

  /// 清空本插件的全部数据（brain 完全不受影响；见测试）。
  Future<bool> clearStoryData() async {
    if (!enabled) return false;
    final data = await _ensureLoaded();
    data.stories.clear();
    data.castBindings.clear();
    data.beliefs.clear();
    data.vocabulary.clear();
    data.objects.clear();
    data.felt.clear();
    data.events.clear();
    data.pending.clear();
    data.currentStoryId = null;
    return _flush(data);
  }

  /// 是否已经写过盘（诊断 UI 用；不触发任何 IO）。
  bool get hasLoaded => _loaded;

  // --- 内部 ---------------------------------------------------------------

  StoryCastBinding? _bindingOf(_StoryData data, String storyId) {
    for (final binding in data.castBindings) {
      if (binding.storyId == storyId) return binding;
    }
    return null;
  }

  Future<void> _appendEventLocked(
    _StoryData data,
    String kind,
    Map<String, Object?> payload, {
    String? sessionId,
  }) async {
    data.events.add(
      StoryEvent(
        id: data.events.isEmpty ? 1 : data.events.last.id + 1,
        sessionId: sessionId,
        kind: kind,
        payload: Map<String, Object?>.unmodifiable(payload),
        createdAt: _clock(),
      ),
    );
  }

  Future<_StoryData> _ensureLoaded() async {
    if (_loaded) return _cache ?? (_cache = _StoryData());
    _loaded = true;
    final target = await file();
    if (target == null) return _cache = _StoryData();
    try {
      if (!await target.exists()) return _cache = _StoryData();
      final raw = await target.readAsString();
      return _cache = _StoryData.fromJson(jsonDecode(raw));
    } catch (_) {
      // 文件损坏/不可读：按空数据起步，不崩（下次写入会覆盖）。
      return _cache = _StoryData();
    }
  }

  Future<bool> _flush(_StoryData data) async {
    final target = await file();
    if (target == null) return false;
    try {
      await target.parent.create(recursive: true);
      final tmp = File('${target.path}.tmp');
      await tmp.writeAsString(
        const JsonEncoder.withIndent('  ').convert(data.toJson()),
        flush: true,
      );
      await tmp.rename(target.path);
      _cache = data;
      _loaded = true;
      return true;
    } catch (_) {
      return false;
    }
  }

  StorySnapshot _snapshotOf(_StoryData data) => StorySnapshot(
    stories: List<StoryDoc>.unmodifiable(data.stories),
    currentStoryId: data.currentStoryId,
    castBindings: List<StoryCastBinding>.unmodifiable(data.castBindings),
    beliefs: List<WenyouBelief>.unmodifiable(data.beliefs),
    vocabulary:
        List<({String characterId, WenyouVocabulary entry})>.unmodifiable(
          data.vocabulary,
        ),
    objects: List<StoryObject>.unmodifiable(data.objects),
    felt: List<StoryFelt>.unmodifiable(data.felt),
    events: List<StoryEvent>.unmodifiable(data.events),
    pending: List<StoryPendingCandidate>.unmodifiable(data.pending),
  );

  int _idCounter = 0;

  String _newId(String prefix) {
    _idCounter += 1;
    final stamp = _clock().microsecondsSinceEpoch.toRadixString(36);
    return '$prefix-$stamp-${_idCounter.toRadixString(36)}';
  }
}

// ---------------------------------------------------------------------------
// Riverpod 接线
// ---------------------------------------------------------------------------

/// 文游数据目录：`<应用支持目录>/wenyou/`（与 brain 的 `keepsake.sqlite` 不同目录）。
Future<Directory> storySupportDirectory() async {
  final support = await getApplicationSupportDirectory();
  return Directory(p.join(support.path, 'wenyou'));
}

/// 文游存储 provider：随 `Settings.storyModeEnabled` 重建。
///
/// 关闭时拿到的是 `enabled == false` 的 store（任何方法都不碰磁盘）；
/// 打开后第一次 `load()` 才读文件。UI 切换开关时 Riverpod 自动换新实例。
final Provider<StoryStore> storyStoreProvider = Provider<StoryStore>((ref) {
  final enabled = ref.watch(
    settingsProvider.select((settings) => settings.storyModeEnabled),
  );
  return StoryStore(enabled: enabled, directory: storySupportDirectory);
});
