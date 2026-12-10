import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/characters/character_clustering.dart';
import 'package:keepsake/core/characters/cluster_isolate.dart';

/// v0.4.59：聚类搬到后台 isolate，结果必须与同步版本完全一致。
void main() {
  List<SessionPreview> buildSessions(int count) {
    return <SessionPreview>[
      for (var i = 0; i < count; i++)
        SessionPreview(
          sessionId: 's$i',
          title: i.isEven ? '符箓宗门的丹房记录 $i' : '剑修在山下的见闻 $i',
          userTexts: <String>[i.isEven ? '丹炉的火候今天又偏了，药渣颜色不对' : '剑鞘上的裂纹又长了一寸'],
          assistantText: i.isEven ? '火候偏了就先退火，别急着加药' : '先别拔剑，裂纹会顺着剑脊走',
          messageCount: 4,
        ),
    ];
  }

  test('大批量：后台 isolate 与同步结果一致，且有进度回调', () async {
    final sessions = buildSessions(90);
    var progressCalls = 0;
    final fromIsolate = await clusterSessionsInBackground(
      sessions,
      onProgress: (int done, int total) {
        progressCalls += 1;
        expect(total, 90);
        expect(done, inInclusiveRange(1, 90));
      },
    );
    final sync = clusterSessions(sessions);

    expect(
      <String>[
        for (final cluster in fromIsolate)
          '${cluster.title}|${cluster.sessionIds.join(',')}',
      ],
      <String>[
        for (final cluster in sync)
          '${cluster.title}|${cluster.sessionIds.join(',')}',
      ],
    );
    expect(progressCalls, greaterThan(0));
  });

  test('小批量：不起 isolate，直接同步返回', () async {
    final sessions = buildSessions(5);
    final result = await clusterSessionsInBackground(sessions);
    expect(result, isNotEmpty);
    expect(result.fold<int>(0, (int sum, SessionCluster c) => sum + c.size), 5);
  });

  test('空输入直接返回空', () async {
    expect(
      await clusterSessionsInBackground(const <SessionPreview>[]),
      isEmpty,
    );
  });
}
