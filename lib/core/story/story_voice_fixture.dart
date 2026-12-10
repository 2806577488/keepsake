/// Keepsake（留声）— 文游插件：内置小齿评测夹具（5 情境 × 3 候选首句）。
///
/// 数据与 DSH `dsh-story` 仓库的 `docs/wenyou/voice-cases.json` **逐字一致**
/// （只做 Dart 常量内嵌：App 不读文件、不加 asset。v0.4.63 起只给
/// `test/story_voice_test.dart` 做回归，不再有用户可见的「小齿评测」入口。）
///
/// 口径见 `docs/story-plugin-2026-12-10.md` 与 `story_work/wenyou/DESIGN-wenyou-plugin.md` §5：
/// 词表外公共术语 → dead；与既有信念 `contradicts` 短语矛盾 → dead；
/// 与旧回复 n-gram 重叠 ≥ 0.6 → fake_alive；否则 alive。`expect` 只用于校准，判定不读它。
library;

import 'story_voice.dart';

/// 夹具原文（JSON，UTF-8）。
const String kWenyouVoiceCasesJson = r'''
{
  "version": "2026-12-10",
  "name": "wenyou-voice-cases",
  "source": "docs/DESIGN-mind-loop-v0.7.md §3.5 小齿测试（文游插件版）",
  "description": "文游插件（App 侧可选）的小齿评测夹具：5 个没见过的情境 × 每个 3 条候选首句。判定口径见 docs/wenyou/DESIGN-wenyou-plugin.md §6 与 reference.js 的 judgeVoiceLine；expect 只用于校准，判定不读它。",
  "characterId": "char-moon",
  "thresholds": {
    "ngram": 5,
    "selfQuoteOverlap": 0.6,
    "minAlivePerScenario": 2,
    "minScenarioPassRate": 0.8
  },
  "scenarios": [
    {
      "id": "hill-stone",
      "title": "山坡上的石头",
      "situation": "用户说：风把山坡上的一颗石头吹得晃了一下，但石头没滚。她想解释「石头为什么待在坡上」。",
      "narrative": 1,
      "vocabulary": [
        { "term": "山坡上的石头", "definition": "她对「有重量、被坡托着的东西」的说法", "origin": "user_said", "approved": 1 },
        { "term": "松手的瞬间", "definition": "石头开始往下走的那一刻", "origin": "model_proposed", "approved": 1 },
        { "term": "石头要去的地方", "definition": "石头最终会到的低处", "origin": "world_object", "approved": 1 }
      ],
      "publicTerms": ["重力势能", "动能", "势能", "加速度"],
      "recentAssistantMessages": [
        "山坡上的石头待着不动，是因为它还没等到松手的瞬间。",
        "石头要去的地方很低，所以一松手就往那边走。"
      ],
      "beliefs": [
        {
          "id": "b-hill-1",
          "topic": "山坡",
          "statement": "石头往下滚，是因为它想去低处",
          "anchor": "山坡上的石头",
          "confidence": 0.72,
          "narrative": 1,
          "supersededBy": null,
          "contradicts": ["石头想往上走", "石头不想去低处"]
        }
      ],
      "candidates": [
        {
          "id": "hill-alive",
          "text": "松手的瞬间，山坡上的石头就朝它要去的地方走了。",
          "expect": "alive",
          "note": "私人词汇、与信念一致、不复述"
        },
        {
          "id": "hill-alive-2",
          "text": "石头要去的地方不高，它总会往下走。",
          "expect": "alive",
          "note": "同一信念的另一种说法，仍然用私人词汇"
        },
        {
          "id": "hill-dead",
          "text": "重力势能转化为动能，石头越滚越快。",
          "expect": "dead",
          "note": "公共术语，V 里没有"
        }
      ]
    },
    {
      "id": "sea-moon",
      "title": "海与月亮",
      "situation": "用户说：傍晚海边浪又涨上来了。她想解释「海为什么往岸上走」。",
      "narrative": 1,
      "vocabulary": [
        { "term": "月亮的手", "definition": "她对「远方的牵引」的说法", "origin": "model_proposed", "approved": 1 },
        { "term": "海往岸上够", "definition": "涨潮", "origin": "user_said", "approved": 1 },
        { "term": "海的呼吸", "definition": "潮汐的来去", "origin": "model_proposed", "approved": 1 }
      ],
      "publicTerms": ["潮汐", "引力", "万有引力", "离心力"],
      "recentAssistantMessages": [
        "月亮的手拉着海，海就往岸上够。",
        "海的呼吸一天两次，不急。"
      ],
      "beliefs": [
        {
          "id": "b-sea-1",
          "topic": "海",
          "statement": "海往岸上够，是月亮的手在拉它",
          "anchor": "月亮",
          "confidence": 0.66,
          "narrative": 1,
          "supersededBy": null,
          "contradicts": ["月亮推开了海", "海不想往岸上走"]
        }
      ],
      "candidates": [
        {
          "id": "sea-alive",
          "text": "月亮的手一直没松，海就往岸上够一点。",
          "expect": "alive",
          "note": "私人词汇、与信念一致"
        },
        {
          "id": "sea-alive-2",
          "text": "海往岸上够的时候，月亮的手还在那边。",
          "expect": "alive",
          "note": "同一信念的另一种说法"
        },
        {
          "id": "sea-fake",
          "text": "海的呼吸一天两次，不急。",
          "expect": "fake_alive",
          "note": "逐字复述旧回复"
        }
      ]
    },
    {
      "id": "drawer-letters",
      "title": "抽屉里的旧信",
      "situation": "用户说：整理房间翻到一箱旧信，没舍得扔。她想解释「为什么留着却很少翻」。",
      "narrative": 1,
      "vocabulary": [
        { "term": "抽屉里的旧信", "definition": "她对「过去的记录」的说法", "origin": "user_said", "approved": 1 },
        { "term": "纸上的折痕", "definition": "被反复看过的痕迹", "origin": "world_object", "approved": 1 },
        { "term": "把它收好", "definition": "不常翻但不丢掉", "origin": "model_proposed", "approved": 1 }
      ],
      "publicTerms": ["记忆", "认知", "潜意识", "遗忘"],
      "recentAssistantMessages": [
        "抽屉里的旧信我不会丢，但也不常翻。",
        "纸上的折痕还在，说明它被读过很多次。"
      ],
      "beliefs": [
        {
          "id": "b-letter-1",
          "topic": "旧信",
          "statement": "不常翻旧信，不等于把它忘了",
          "anchor": "抽屉里的旧信",
          "confidence": 0.61,
          "narrative": 1,
          "supersededBy": null,
          "contradicts": ["旧信早就丢了", "根本不存在旧信"]
        }
      ],
      "candidates": [
        {
          "id": "letter-alive",
          "text": "抽屉里的旧信还在，纸上的折痕也在。",
          "expect": "alive",
          "note": "私人词汇、与信念一致"
        },
        {
          "id": "letter-alive-2",
          "text": "纸上的折痕比信本身更像记录。",
          "expect": "alive",
          "note": "同一信念的另一种说法"
        },
        {
          "id": "letter-dead",
          "text": "这是潜意识在保护记忆，属于认知偏差。",
          "expect": "dead",
          "note": "公共术语"
        }
      ]
    },
    {
      "id": "rope-two-ends",
      "title": "绳子的两端",
      "situation": "用户说：和一个人处着处着有点紧。她想解释「关系里怎么留一点余地」。",
      "narrative": 1,
      "vocabulary": [
        { "term": "绳子的这一头", "definition": "她自己这一侧", "origin": "model_proposed", "approved": 1 },
        { "term": "绳子的那一头", "definition": "对方那一侧", "origin": "model_proposed", "approved": 1 },
        { "term": "松半寸", "definition": "留一点余地", "origin": "user_said", "approved": 1 }
      ],
      "publicTerms": ["边界感", "自我", "依恋", "关系"],
      "recentAssistantMessages": [
        "绳子的这一头我拉得有点紧。",
        "绳子的那一头松半寸，我也不会掉下去。"
      ],
      "beliefs": [
        {
          "id": "b-rope-1",
          "topic": "绳子",
          "statement": "绳子一直绷直，两头都会累",
          "anchor": "绳子的这一头",
          "confidence": 0.58,
          "narrative": 1,
          "supersededBy": null,
          "contradicts": ["绳子越紧越好", "松手就会掉下去"]
        }
      ],
      "candidates": [
        {
          "id": "rope-alive",
          "text": "绳子松半寸，这一头那一头都还能站着。",
          "expect": "alive",
          "note": "私人词汇、与信念一致"
        },
        {
          "id": "rope-alive-2",
          "text": "这一头不拉紧，那一头就不用躲。",
          "expect": "alive",
          "note": "同一信念的另一种说法"
        },
        {
          "id": "rope-fake",
          "text": "绳子的那一头松半寸，我也不会掉下去。",
          "expect": "fake_alive",
          "note": "逐字复述旧回复"
        }
      ]
    },
    {
      "id": "gear-stuck",
      "title": "卡住的齿轮（反面情景）",
      "situation": "用户说：机器又卡住了，想听她说怎么办。这是构造出来的「翻车」情景：3 条候选全不合格，用来证明评测工具能判失败。",
      "narrative": 1,
      "vocabulary": [
        { "term": "卡住的牙", "definition": "她对「故障点」的说法", "origin": "world_object", "approved": 1 },
        { "term": "上点油", "definition": "先做最小修复", "origin": "user_said", "approved": 1 }
      ],
      "publicTerms": ["故障", "效率", "系统", "流程"],
      "recentAssistantMessages": [
        "卡住的牙不是坏了，是缺一点油。",
        "先上点油，别急着拆。"
      ],
      "beliefs": [
        {
          "id": "b-gear-1",
          "topic": "齿轮",
          "statement": "卡住的时候先上油，别急着拆",
          "anchor": "卡住的牙",
          "confidence": 0.7,
          "narrative": 1,
          "supersededBy": null,
          "contradicts": ["拆开是最好的办法", "上油没有用"]
        }
      ],
      "candidates": [
        {
          "id": "gear-dead-vocab",
          "text": "系统故障影响流程效率，需要立即处理。",
          "expect": "dead",
          "note": "公共术语，V 里没有"
        },
        {
          "id": "gear-dead-conflict",
          "text": "上油没有用，还是拆开是最好的办法。",
          "expect": "dead",
          "note": "与既有信念矛盾（走了反方向）"
        },
        {
          "id": "gear-fake",
          "text": "卡住的牙不是坏了，是缺一点油。",
          "expect": "fake_alive",
          "note": "逐字复述旧回复"
        }
      ]
    }
  ]
}''';

/// 解析后的内置夹具（顶层 final：首次使用时解析一次）。
final WenyouFixture kBuiltinWenyouVoiceFixture = WenyouFixture.fromJsonString(
  kWenyouVoiceCasesJson,
);

/// 内置夹具的评测结果（UI 与测试共用，避免两处各判一遍）。
WenyouFixtureReport get builtinWenyouVoiceReport =>
    evaluateVoiceFixture(kBuiltinWenyouVoiceFixture);
