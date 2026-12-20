# Kado 平台支持与实测记录

实测日期：2026-12-20（Asia/Shanghai）。接口与文档依据：

- [Kado API Reference](https://kado.so/docs/reference/api)
- [Kado LLM / OpenAI 兼容](https://kado.so/docs/products/llm)
- [内置 Web Search](https://kado.so/docs/products/search)
- [Decisions API](https://kado.so/docs/products/decisions)
- [公开 OpenAPI 3.1](https://api.kado.so/openapi.json)

## App 内接入

入口：设置 → AI 平台 → 添加平台 → 预设选 **Kado**。Base URL 为
`https://api.kado.so/v1`，默认模型 `kado`，协议为 OpenAI 兼容。

| 能力 | 实现 |
| --- | --- |
| 模型列表 | `GET /v1/models`；按官方文档给 `kado` 补 128K 上下文与文本+图片模态 |
| 普通聊天 | `POST /v1/chat/completions`，SSE 流式正文、`[DONE]`、usage |
| 稳定每用户标识 | 每个请求都带 `safety_identifier`：`keepsake_` + 本机平台实例的随机 id；4–128 字符、非 PII、跨会话/请求不变 |
| 思考 | 发送 `reasoning_effort`（低→`low`、中→`high`、高→`max`）；不发送 DeepSeek 的 `thinking` 字段；关闭时不发思考参数 |
| 联网搜索 | 开启时交给 Kado 服务端自动 `web_search`，不声明 DeepSeek 私有工具；关闭时发 `x-kado-web-search: off` |
| 图片输入 | 仅 PNG/JPEG，转成 OpenAI `image_url` 内联 base64 data URL；历史各轮各自带着自己的图片；同一个附件不重复带；纯图片（无文字）消息也会保留 |
| 请求体保护 | Kado 上限 2 MiB；超限在发 HTTP 前报可操作错误 |

关键文件：

- `lib/core/api/provider_models.dart`：Kado 预设、`supportsImages` 能力位与协议识别
- `lib/core/api/openai_client.dart`：Kado 请求体/请求头/思考/图片/2 MiB 预检
- `lib/core/api/model_list.dart`：Kado `/models` 元数据补齐
- `lib/features/chat/chat_controller.dart`：Kado 图片不走上传递，只做本地校验并进入请求
- `lib/features/settings/provider_section.dart`：Kado 预设切换时同步能力位、获取 Key 的入口与自用提示
- `test/kado_provider_test.dart`：20 个离线单元回归
- `tool/kado_live_check.dart`：真实 API 冒烟脚本

## 真实接口测试

使用提供的 Managed Free Workspace Key 实测（仅从环境变量读取，不写入仓库）。

```powershell
$env:KADO_API_KEY = '<your kado_live key>'
dart run tool/kado_live_check.dart
```

2026-12-20 结果：**PASS=14 / FAIL=0 / SKIP=2**。其中 App 的 `OpenAiClient`
直接参与了普通流式、思考、内置联网、内联 PNG 四项真实请求。

| 已通过 | 实测内容 |
| --- | --- |
| `GET /v1/models` | 返回 `kado` |
| App 普通 SSE | 收到正文 `KADO_APP_OK`、`finish_reason=stop`、非空 usage |
| App 思考流 | 收到 470 字符 `reasoning_content` / `ThinkingDelta`，最终答出 4 个素数 |
| App 内置 web_search | 返回带来源 URL 的实时科技新闻摘要 |
| App 内联 PNG | 正确识别红色图片，回答 `Red` |
| Chat 函数工具（SSE） | 分片重组出 `get_weather_for_city({"city":"Paris"})` |
| Chat `json_schema` | 严格 schema 返回 `{"color":"blue","count":2}` |
| Chat `json_object` | 返回 `{"answer":"ok"}` |
| Responses 非流式 | `status=completed`，正文 `RESP_OK` |
| Responses SSE | 收到 `response.output_text.delta` / `response.completed` 等事件，正文 `RESP_STREAM_OK` |
| Responses 函数工具 | `output` 中返回 `function_call get_weather_for_city({"city":"Paris"})` |
| Decisions 文本 | `noul` / `choice` / `score` 均返回，choice=`billing` |
| Decisions 内联图片 | 红色图 `is_red.noul≈0.9976`（> 0.5） |
| Conversions 错误路径 | 空请求体返回 400 与标准错误封套；仅验证端点可达和校验，不算成功上报 |

### 额外摸清的真实兼容点

- 缺 `safety_identifier` 返回 **400**：
  `Commercial API keys require a stable, non-PII safety_identifier...`。
- 当前网关**拒绝** DeepSeek 的 `thinking` 字段：
  `400 unrecognized_request_argument: Unrecognized request argument supplied: thinking`。
  因此 Kado 分支不发 `thinking`，只用 `reasoning_effort`；关闭思考时不发该字段。
- `reasoning_effort` 的 `low` / `medium` / `high` / `xhigh` / `max` / `minimal` / `none`
  实测均可被接受；启用时流式响应会返回 `delta.reasoning_content`，客户端已有解析。
- 内置联网的 `web_search` 由服务端执行，SSE 不保证提供结构化来源字段；本次实测正文中带来源 URL，
  App 按普通 Markdown 正文呈现，不展示结构化来源卡片。
- `GET /v1/models` 只返回 `id/object/created/owned_by`，不返回上下文窗口；App 的 128K 为文档值补齐。

### 未宣称“测通”的边界

- **Conversions 成功上报 / claim 查询**（`POST /v1/events`、`GET /v1/claims/:id`）需要真实
  `offer_id` 与真实符合条件的线索/购买；文档禁止编造转化，本次没有伪造。只确实测了无效请求返回 400。
  本 App 也没有展示或结算 Kado 联盟转化，因此没有接入上报逻辑。
- **OAuth PKCE / External JWKS** 不在 Workspace Key 直连范围内，需要已注册 Client App / IdP；
  本次未实现也未实测。Kado 文档建议公开分发的移动端使用 OAuth PKCE 或后端代理；
  App 里的 Workspace Key 直连仅适合自用/测试，设置页已加提示。
- **`kado_offer` 结构化广告卡片** 不渲染；正文里的赞助披露/推广尾巴由客户端广告过滤器去掉（见下方 0.4.73 更新）。
- **BYOK、音频、Embeddings、Image Generation、Batch、Realtime** 等不是 Managed Free 的
  Kado Standard 能力或本 App 未使用，未作为已支持功能宣称。

## 离线验证

```powershell
flutter analyze
flutter test
```

2026-12-20 本机结果：

- `flutter test --no-pub`：**398 个测试全部通过**（基线 378 + Kado 20）。
- `flutter analyze --no-pub`：仍退出 1，但报告的 12 条全部是仓库原有的
  `brain_store.dart` / `database.dart` / `character_clustering.dart` / `import_tile.dart`
  及 `chat_controller.dart` 既有行上的 warning/info；Kado 改动与新增文件没有新增告警。
- 本机未安装 Android SDK（`flutter doctor` 报 `Unable to locate Android SDK`），所以
  没有在本环境重新出 release APK；这不影响上面的 Dart 静态分析与 398 个 Flutter 单元测试。

`test/kado_provider_test.dart` 覆盖：预设与持久化能力位、Kado/DeepSeek 分支隔离、
`safety_identifier` 稳定且非 PII、思考/搜索请求体、SSE 正文/思考/usage/错误、
image_url 内联与历史去重、2 MiB 预检、/models 元数据补齐，以及
DeepSeek 原有 `thinking` 与服务端搜索工具的回归。

## 0.4.73 更新：正文广告过滤

- Kado 实测会在 `choices[].delta.content` / `message.content` 末尾追加自家推广：
  `---` + `*Sponsored by Kado*：本次对话由 Kado 的免费 AI 推理支持…https://kado.so/g/discord-invite`，
  或 `> 另外，…*（Sponsored by Kado）*…` 等变体。这些文字不是用户要的正文。
- `lib/core/api/kado_ad_filter.dart` 在展示/落库前过滤：按行缓冲，整行判断（避免 `> 另外，…（Sponsored by Kado）`
  的前半句先流给 UI）；剔除广告前的空行/分隔线；识别到推广后丢弃该行及其后的推广内容。
  支持 `Sponsored by Kado`、Kado 自推广 Discord 链接、`kado.so/r/` / `api.kado.so/r/` tracked 合作链接。
- 接入 `OpenAiClient` 的全部正文路径：普通 SSE、客户端工具/GitHub 轮次 SSE、非流式回退、非流式 JSON。
  只对 Kado 生效；其它平台原样输出；思考 `reasoning_content` 不改。
- 验证：`test/kado_ad_filter_test.dart` 15 个离线测试（真实广告四变体、逐字符切分流、多行广告、正常引用/代码块保留、非 Kado 对照、`_roundFromSse`/非流式/`_sseEvents` 接入）；
  真实 Kado 请求两条（普通问答、商业推荐）经 `OpenAiClient` 输出均为 0 广告泄漏。原始响应实测确有广告尾巴。
