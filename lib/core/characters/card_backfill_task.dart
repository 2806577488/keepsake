/// Keepsake（留声）— 后台「补建角色卡」任务。
///
/// 会话列表左上角多选菜单里的「为缺少角色卡的会话补建」原来直接写在
/// `features/sessions/sessions_screen.dart` 的 `_backfillCards` 里，循环跑完
/// 之前用户切到设置页看不到任何进度。这里把补建抽成 **可监听的状态对象 +
/// Riverpod provider**：
///
/// - [CardBackfillProgress]：`running / done / total / failed`（不可变）；
/// - [CardBackfillTask]：`Notifier<CardBackfillProgress>`；
/// - [cardBackfillProvider]：全局单例（非 autoDispose，离开列表页也会继续跑）。
///
/// v0.4.56：补建改为**按话题聚类建卡**（`assignCharactersForSessions`，
/// autoCluster），和导入路径同一套规则。
///
/// 之前这里逐个调 `ensureForSession(session.id)`，而它不传名字时会复用同一张
/// 「未命名角色」默认记忆域——几千个会话最后只挂到**一张卡**上，记忆/情绪/人格
/// 全混在一起，和「角色隔离」的承诺相反。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:keepsake/core/characters/character_service.dart';
import 'package:keepsake/core/providers.dart';

/// 补建角色卡的进度（不可变，供 UI `watch`）。
class CardBackfillProgress {
  const CardBackfillProgress({
    this.running = false,
    this.done = 0,
    this.total = 0,
    this.failed = 0,
  });

  /// 是否正在补建。
  final bool running;

  /// 已处理条数（含失败）。
  final int done;

  /// 本次要补建的会话总数。
  final int total;

  /// 失败条数。
  final int failed;

  /// 0..1 进度；`total <= 0` 时为 null（不显示进度条）。
  double? get fraction {
    if (total <= 0) return null;
    final double value = done / total;
    return value < 0 ? 0 : (value > 1 ? 1 : value);
  }

  /// 设置页「后台任务」那行文案。
  String get label => '正在补建角色卡：$done / $total';

  CardBackfillProgress copyWith({
    bool? running,
    int? done,
    int? total,
    int? failed,
  }) {
    return CardBackfillProgress(
      running: running ?? this.running,
      done: done ?? this.done,
      total: total ?? this.total,
      failed: failed ?? this.failed,
    );
  }
}

/// 补建结果（调用方据此 toast 一次）。
class CardBackfillResult {
  const CardBackfillResult({
    required this.cards,
    required this.sessions,
    required this.failed,
  });

  /// 本次新建的角色卡数量（按话题聚类后，一个聚类一张）。
  final int cards;

  /// 被绑定到角色卡的会话数量。
  final int sessions;

  /// 失败会话数（整个聚类步骤抛错时等于会话总数）。
  final int failed;

  /// 「已按话题补建 N 张角色卡（覆盖 M 个会话）」（失败为 0 时不带后半句）。
  String get message {
    final head = '已按话题补建 $cards 张角色卡（覆盖 $sessions 个会话）';
    return failed > 0 ? '$head，失败 $failed 个' : head;
  }
}

/// 后台补建任务（全局单例）。
class CardBackfillTask extends Notifier<CardBackfillProgress> {
  bool _disposed = false;

  @override
  CardBackfillProgress build() {
    _disposed = false;
    ref.onDispose(() => _disposed = true);
    return const CardBackfillProgress();
  }

  bool get running => state.running;

  /// 补建 [sessions] 里缺角色卡的会话。
  ///
  /// 走 [CharacterService.assignCharactersForSessions]（autoCluster）：先按标题 +
  /// 前几条消息做话题聚类，一个聚类建一张卡。已经绑过卡的会话会被跳过，重跑安全。
  /// 任务已在跑时直接返回当前状态（不并发起第二个聚类）。
  Future<CardBackfillResult> run(List<Session> sessions) async {
    if (state.running) {
      return CardBackfillResult(
        cards: 0,
        sessions: state.done,
        failed: state.failed,
      );
    }
    if (sessions.isEmpty) {
      return const CardBackfillResult(cards: 0, sessions: 0, failed: 0);
    }

    final List<String> ids = <String>[for (final Session s in sessions) s.id];
    state = CardBackfillProgress(running: true, total: ids.length);
    final AppDatabase db = ref.read(databaseProvider);
    final CharacterService service = CharacterService(db);

    try {
      int lastTick = 0;
      final int created = await service.assignCharactersForSessions(
        ids,
        onClusterProgress: (int done, int total) {
          if (_disposed || total <= 0) return;
          // 每 32 行进一次状态，避免聚类窗口内把 UI 刷爆。
          if (done - lastTick < 32 && done != total) return;
          lastTick = done;
          state = CardBackfillProgress(
            running: true,
            done: done,
            total: total,
          );
        },
      );
      if (_disposed) {
        return CardBackfillResult(
          cards: created,
          sessions: ids.length,
          failed: 0,
        );
      }
      state = CardBackfillProgress(
        running: false,
        done: ids.length,
        total: ids.length,
      );
      return CardBackfillResult(
        cards: created,
        sessions: ids.length,
        failed: 0,
      );
    } catch (_) {
      if (!_disposed) {
        state = CardBackfillProgress(
          running: false,
          done: 0,
          total: ids.length,
          failed: ids.length,
        );
      }
      return CardBackfillResult(
        cards: 0,
        sessions: 0,
        failed: ids.length,
      );
    }
  }
}

/// 全局补建任务：会话列表点「补建」时 `ref.read(cardBackfillProvider).run(...)`，
/// 设置页 `ref.watch(cardBackfillProvider)` 显示进度。
final NotifierProvider<CardBackfillTask, CardBackfillProgress>
cardBackfillProvider =
    NotifierProvider<CardBackfillTask, CardBackfillProgress>(
      CardBackfillTask.new,
    );
