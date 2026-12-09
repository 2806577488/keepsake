import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/characters/character_clustering.dart';

/// v0.4.56：补建角色卡改走「按话题聚类」，这里守两件事：
/// 1. 聚类进度会推进（后台补建几千个会话时 UI 才有反馈）；
/// 2. 同话题的会话聚在一起（而不是全部塞进一张默认卡，也不是一会话一卡）。
void main() {
  test('聚类进度回调覆盖到总条数', () {
    final previews = <SessionPreview>[
      for (var i = 0; i < 5; i++)
        SessionPreview(sessionId: 's$i', title: '话题$i', userTexts: <String>['内容$i']),
    ];
    final ticks = <int>[];
    clusterSessions(
      previews,
      onProgress: (int done, int total) => ticks.add(done),
    );
    expect(ticks.length, 5);
    expect(ticks.last, 5);
  });

  test('同标题会话聚到同一簇', () {
    final clusters = clusterSessions(const <SessionPreview>[
      SessionPreview(sessionId: 'a', title: '附子使用指征'),
      SessionPreview(sessionId: 'b', title: '附子使用指征'),
    ]);
    expect(clusters.length, 1);
    expect(clusters.single.sessionIds.length, 2);
  });

  test('不相干的会话各自成簇（不硬塞进同一张卡）', () {
    final clusters = clusterSessions(const <SessionPreview>[
      SessionPreview(
        sessionId: 'a',
        title: '装修预算怎么分配',
        userTexts: <String>['油漆和地板大概多少钱'],
      ),
      SessionPreview(
        sessionId: 'b',
        title: 'flutter 状态管理选哪个',
        userTexts: <String>['riverpod 和 bloc 的区别'],
      ),
    ]);
    expect(clusters.length, 2);
  });
}
