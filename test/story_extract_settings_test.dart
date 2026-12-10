import 'package:flutter_test/flutter_test.dart';
import 'package:keepsake/core/settings.dart';
import 'package:keepsake/core/story/story_extract_trigger.dart';

/// 文游抽取策略的设置持久化单测（不动 SharedPreferences）。
void main() {
  test('策略 JSON 往返', () {
    const Settings settings = Settings(
      storyExtractPolicy: StoryExtractPolicy.fixed,
      storyExtractEveryNRounds: 10,
    );
    final Settings parsed = Settings.fromJson(settings.toJson());
    expect(parsed.storyExtractPolicy, StoryExtractPolicy.fixed);
    expect(parsed.storyExtractEveryNRounds, 10);
    expect(parsed, settings);
  });

  test('默认自适应（新装 / 旧数据没有该键）', () {
    expect(const Settings().storyExtractPolicy, StoryExtractPolicy.adaptive);
    final Settings legacy = Settings.fromJson(<String, Object?>{
      'story_extract_every_rounds': 3,
    });
    expect(legacy.storyExtractPolicy, StoryExtractPolicy.adaptive);
    expect(legacy.storyExtractEveryNRounds, 3);
  });

  test('实体抽取自适应门控：默认开，JSON 往返保留', () {
    expect(const Settings().entityExtractAdaptive, isTrue);
    const Settings off = Settings(entityExtractAdaptive: false);
    final Settings parsed = Settings.fromJson(off.toJson());
    expect(parsed.entityExtractAdaptive, isFalse);
    expect(
      Settings.fromJson(<String, Object?>{'entity_extract_adaptive': false})
          .entityExtractAdaptive,
      isFalse,
    );
  });

  test('未知策略回退自适应', () {
    final Settings parsed = Settings.fromJson(<String, Object?>{
      'story_extract_policy': '???',
    });
    expect(parsed.storyExtractPolicy, StoryExtractPolicy.adaptive);
  });

  test('轮数仍限制在 0..20', () {
    expect(
      Settings.fromJson(<String, Object?>{'story_extract_every_rounds': 99})
          .storyExtractEveryNRounds,
      20,
    );
    expect(
      Settings.fromJson(<String, Object?>{'story_extract_every_rounds': -5})
          .storyExtractEveryNRounds,
      0,
    );
  });
}
