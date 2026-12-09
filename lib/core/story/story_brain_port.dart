/// Keepsake（留声）— 文游插件：**只读 brain 窄接口**（WenyouBrainPort）。
///
/// 设计边界（见 `story-work/wenyou/DESIGN-wenyou-plugin.md` §1.3）：
/// - 文游只能通过本端口读大脑；**端口不提供任何写方法**，实现只调用 `BrainStore` 的
///   公开读方法（`memory_facts` / `memory_episodes` / `mood_state` / `persona_traits`
///   / `messages`），不 INSERT / UPDATE / DELETE 任何 brain 表。
/// - 参数一律是**普通角色卡 id（隔离域）**：同一张卡在多个剧情里共享记忆，不同卡互不可见。
/// - 端口不可用（brain 未初始化 / 被停用 / 数据为空）时静默降级：返回空列表 / null，
///   文游退化为「只用自己的信念与词汇」，不报错、不阻塞聊天。
/// - 引用只存 id + 短文本快照，不存行对象、不建外键。
library;

import 'package:flutter/foundation.dart';

import '../brain/brain_store.dart';
import '../brain/brain_types.dart' show MemoryEpisode, MemoryFact;

/// 一条只读的最近原文引用（不建外键，只拷贝文本）。
@immutable
class StoryTurnRef {
  const StoryTurnRef({
    required this.turnId,
    required this.sessionId,
    required this.userText,
    required this.assistantText,
    required this.at,
  });

  final String turnId;
  final String sessionId;
  final String userText;

  /// 通过 `BrainStore` 的公开读接口拿不到助手原文（`recallCandidates` 只取 user 消息），
  /// 因此这里保持空串；需要摘要时用 [StoryFactRef] / [StoryEpisodeRef]。
  final String assistantText;
  final DateTime at;

  /// 用于声音检查的文本（优先用户原文）。
  String get text => userText.isNotEmpty ? userText : assistantText;

  @override
  String toString() => 'StoryTurnRef($turnId, ${text.length} chars)';
}

/// 一条只读事实引用。
@immutable
class StoryFactRef {
  const StoryFactRef({
    required this.factId,
    required this.side,
    required this.text,
    required this.confidence,
  });

  final String factId;

  /// `user` / `self`。
  final String side;
  final String text;

  /// 派生置信度（0..1；与文游的「信念置信度」是两套，不互相赋值）。
  final double confidence;

  static StoryFactRef fromFact(MemoryFact fact) => StoryFactRef(
    factId: fact.id,
    side: fact.side,
    text: fact.text,
    confidence: fact.conf,
  );

  @override
  String toString() => 'StoryFactRef($side, $text)';
}

/// 一条只读情节记忆引用（摘要 + 原文指针）。
@immutable
class StoryEpisodeRef {
  const StoryEpisodeRef({
    required this.episodeId,
    required this.sessionId,
    required this.summary,
    required this.salience,
    required this.turnIds,
  });

  final String episodeId;
  final String sessionId;
  final String summary;
  final double salience;
  final List<String> turnIds;

  static StoryEpisodeRef fromEpisode(MemoryEpisode episode) => StoryEpisodeRef(
    episodeId: episode.id,
    sessionId: episode.sessionId,
    summary: episode.summary,
    salience: episode.salience,
    turnIds: episode.turnIds,
  );

  @override
  String toString() => 'StoryEpisodeRef($episodeId, ${summary.length} chars)';
}

/// 文游读 brain 的**唯一**接口（只读；实现方不允许写）。
abstract class StoryBrainPort {
  /// 当前角色（唯一关联键 = 普通角色卡 id / 隔离域）。
  String get characterId;

  /// 最近 N 条用户原文（只读；跨角色绝不返回）。
  Future<List<StoryTurnRef>> recentTurns({int limit = 5});

  /// 最近事实（`user` 侧 + `self` 侧），只读。
  Future<List<StoryFactRef>> facts({int limit = 20});

  /// 最近情节摘要（只读）。
  Future<List<StoryEpisodeRef>> recentEpisodes({int limit = 5});

  /// 只读情绪（仅内部加权/展示，不注入为事实）。
  Future<double?> moodValence();

  /// 只读人格倾向（只读展示，不回写）。
  Future<Map<String, double>?> personaTraits();
}

/// `BrainStore` 之上的只读实现。
///
/// 所有方法都 `try/catch` 静默降级（brain 未初始化 / 表缺失 / 数据为空 →
/// 返回空列表或 null），绝不把异常抛进文游 UI。
class BrainStoreStoryPort implements StoryBrainPort {
  BrainStoreStoryPort({required this.store, required this.characterId});

  final BrainStore store;

  @override
  final String characterId;

  @override
  Future<List<StoryTurnRef>> recentTurns({int limit = 5}) async {
    if (characterId.trim().isEmpty || limit <= 0) return const <StoryTurnRef>[];
    try {
      final rows = await store.recallCandidates(
        characterId: characterId,
        limit: limit,
      );
      return <StoryTurnRef>[
        for (final row in rows)
          if (row.role == 'user')
            StoryTurnRef(
              turnId: row.messageId,
              sessionId: '',
              userText: row.text,
              assistantText: '',
              at: row.createdAt,
            ),
      ];
    } catch (_) {
      return const <StoryTurnRef>[];
    }
  }

  @override
  Future<List<StoryFactRef>> facts({int limit = 20}) async {
    if (characterId.trim().isEmpty || limit <= 0) return const <StoryFactRef>[];
    try {
      final rows = await store.factsForPrompt(
        'user',
        characterId: characterId,
        limit: limit,
      );
      final selfRows = await store.factsForPrompt(
        'self',
        characterId: characterId,
        limit: limit,
      );
      return <StoryFactRef>[
        for (final fact in <MemoryFact>[...rows, ...selfRows])
          StoryFactRef.fromFact(fact),
      ];
    } catch (_) {
      return const <StoryFactRef>[];
    }
  }

  @override
  Future<List<StoryEpisodeRef>> recentEpisodes({int limit = 5}) async {
    if (characterId.trim().isEmpty || limit <= 0) {
      return const <StoryEpisodeRef>[];
    }
    try {
      final rows = await store.recentEpisodes(
        characterId: characterId,
        limit: limit,
      );
      return <StoryEpisodeRef>[
        for (final episode in rows) StoryEpisodeRef.fromEpisode(episode),
      ];
    } catch (_) {
      return const <StoryEpisodeRef>[];
    }
  }

  @override
  Future<double?> moodValence() async {
    if (characterId.trim().isEmpty) return null;
    try {
      final state = await store.mood(characterId);
      return state?.valence;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<Map<String, double>?> personaTraits() async {
    if (characterId.trim().isEmpty) return null;
    try {
      final traits = await store.personaTraits(characterId);
      return <String, double>{
        for (final entry in traits.user.entries) 'user.${entry.key}': entry.value,
        for (final entry in traits.self.entries) 'self.${entry.key}': entry.value,
      };
    } catch (_) {
      return null;
    }
  }
}
