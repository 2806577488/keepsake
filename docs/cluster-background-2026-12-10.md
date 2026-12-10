# 聚类补建：不再卡死 UI（v0.4.60）

> 2026-12-10。`clusterSessions` 是 O(n²) 两两比较；3587 个会话约 640 万对，
> 之前在 UI isolate 上跑，进度条不动、页面点不了。本次只改执行方式与常数，
> **聚类结果不变**。

## 1. 放到后台 isolate

`lib/core/characters/cluster_isolate.dart`：

- `<= 64` 个会话直接同步跑（起 isolate 比算一次还贵）；
- 大批量 `Isolate.spawn`，主 isolate 只收进度（每 16 行一条）和最终结果；
- isolate 之间只传 Map/List/String，不传自定义对象；
- 算法仍是原来的并查集聚类，阈值/命名/排序完全一致。

`CharacterService.assignCharactersForSessions` 的 autoCluster 分支改调
`clusterSessionsInBackground`；`clusterSessions` 保留为纯函数供单测。

## 2. 常数优化（结果等价）

`character_clustering.dart` 的 `_Features` 现在缓存：

- **归一化标题**：原来每对都重跑一次 `normalizeClusterTitle`（多组正则），
  640 万对就是 1280 万次归一化；
- **正文 TF 向量模长**：原来每对都重算 b 的模长（O(400)），现在是 O(1) 读取。

`_isLinked` 做与 `sessionSimilarity` 等价的判定，但：

- `titleSim >= 2 * threshold` 时可直接连边（正文为 0 也已达标），省掉余弦；
- 归一化标题相同且 `threshold <= 0.75` 时直接连边（对应原来的 0.75 下限）；
- 其余情况才算余弦，且点积遍历顺序与原来一致，临界值不会漂。

聚类中心选择仍用 `sessionSimilarity`，但有缓存特征时改用缓存模长，数值一致。

## 3. 效果（合成最坏用例，Dart AOT）

| 会话数 | 优化前 | 优化后 |
|---|---|---|
| 1000 | ~86s（debug JIT 实测） | ~4.4s |
| 3587 | ~3min（外推） | ~57s |

UI 侧：聚类期间进度条继续走、页面可操作；3587 个会话约 1 分钟（真机取决于 CPU）。

## 4. 顺带修掉的 N+1

- `unboundSessionIds()`：原来每个会话一次 `characterById`（3587 次），
  改成一次 `allCharacters()` 建 Set；
- `assignCharactersForSessions` 的未绑定过滤：同样从 2N 次点查改成各一次全表 + 内存过滤，
  且保持调用方给的 session 顺序（聚类结果顺序不变）。

## 5. 没做

- 没有引入近似检索（LSH/倒排预筛）：那会改变「哪些会话能聚到一起」的结果，
  不符合本次「结果不变」的要求；
- 没有做多 isolate 分片并行（结果能保证，但传输/内存成本高，先观察 57s 是否可接受）。
