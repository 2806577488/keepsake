# Keepsake（留声）

一个把 DeepSeek 网页对话「留」在本地的 Android 应用：导入导出、分支重生成、搜索、Markdown 与代码块、语音、角色卡。

> 个人项目，MIT 许可。当前版本 **0.4.74**。

## 功能

- **导入 / 导出**：支持 DeepSeek 官方导出 ZIP 与单会话导出；导入是后台队列（进度持久化、可断点续跑），打开会话时优先补导该会话。
- **大会话不卡**：消息列表窗口化（首屏只构建最近约 12 条，顶部「加载更早」分批），单条超长正文先渲染纯文本、按需「展开完整排版」。
- **会话管理**：列表左上角多选（全选 / 批量删除 / 导出选中）；会话级「深度思考 / 思考强度 / 上下文」只影响当前会话，设置页管默认值。
- **聊天**：流式输出、停止、重新生成（新建分支，不覆盖旧回答）、复制、搜索来源 pill、Markdown 代码块（横向滚动、语法高亮、一键复制）。
- **Mermaid 流程图美化**：ChatGPT 风格白底圆角卡片、柔和描边、宽松行距与响应式换行；`classDef/style` 自定义的深色标题条、浅色分组、彩色节点原样保留。效果见 `docs/mermaid-style.md`。
- **相册与图片编辑**：「从相册选择」是 App 内自带的相册（相册分类 / 多选序号 / 大图预览 / 只读 MediaStore），不会再被系统跳去文件管理器；预览页可裁剪、旋转、镜像后再发。
- **角色卡**：按会话内容补建角色卡（按话题聚类，一个聚类一张卡），可中断、可续跑；设置页显示后台任务进度。
- **文游（可选插件）**：角色扮演 / 剧情模式，默认关闭、数据独立（`wenyou/story.json`，只读大脑、不回写）；对话页输入栏「+」里可把**单个会话**切到「叙事态」，切回即恢复普通聊天。
- **应用内更新**：检查更新 → 系统安装器安装，装完由 `MY_PACKAGE_REPLACED` 广播自动回到 App。
- **多平台**：OpenAI 兼容协议与 Anthropic `/v1/messages` 协议，支持 DeepSeek 及其他兼容平台；内置 **Kado** 预设（流式、思考、内置联网、内联图片）。
- **GitHub 仓库读取**：聊天里贴 GitHub 链接，模型可用工具列目录、按行分页读代码/文档，不靠网页摘要；长文件/大目录都能续读。
- **能力档位自动分域**：按当前用户消息在已声明的能力域里自动选域（内置中医/法律/编程/健身等关键词，也可自定义域名）；同会话可逐条切换，证据和护栏日志记到检测域，都不命中回落 `general`。

## Kado

设置 → AI 平台 → 添加平台 → 预设选 **Kado**，填入 Kado Workspace Key（只存本机）。接口为 `https://api.kado.so/v1`，模型 `kado`。

- **流式 / 用量**：Chat Completions SSE，`[DONE]`、正文、`reasoning_content` 与 usage 均按 Kado 实际返回解析。
- **思考**：Kado 拒绝 DeepSeek 的 `thinking` 字段，因此发标准 `reasoning_effort`（低/中/高 → `low`/`high`/`max`），关闭时不发思考字段。
- **联网**：开启聊天页「联网搜索」时使用 Kado 服务端自动 `web_search`（不声明 DeepSeek 工具）；关闭时发 `x-kado-web-search: off`。
- **图片**：仅支持 PNG/JPEG，本地图片内联成 `image_url` 的 base64 data URL（没有 Files API，不能发文档/音频）。单个请求体上限 2 MiB，超限会在本机先提示；尽量使用较小的图片或在相册里裁剪。
- **每用户标识**：每个请求自动带稳定的 `safety_identifier`（本机随机平台实例 id，带 `keepsake_` 前缀；非 PII、跨会话不变）。
- **广告过滤**：Kado 追加在回复末尾的 `Sponsored by Kado` / Discord 推广段与 `kado.so/r/` tracked 合作链接，会在客户端展示和落库前过滤（流式、非流式、工具轮均生效）；其它平台不动。`kado_offer` 结构化广告卡片不渲染。
- **不支持**：余额查询、ASR/TTS、远程图片 URL；App 内未使用 Responses / Decisions / Conversions 接口（前两组由文档实测脚本直接验证，转化上报未做成功路径测试）。
- **安全说明**：Kado 文档不建议把 `kado_live_...` Workspace Key 放进公开分发的客户端。本文的本地直连方式仅适合自用/测试；若要公开发布，请改用 Kado OAuth PKCE 或自建后端代理（本仓库暂未内置 OAuth）。
- **文档功能实测**：`tool/kado_live_check.dart` 会真实调用平台（需要环境变量 `KADO_API_KEY`，密钥不入库）；最近一次结果与覆盖边界见 `docs/kado-support.md`。

## GitHub 仓库读取

在任意 OpenAI 兼容平台（Kado / DeepSeek / 其他自定义 OpenAI）的聊天里直接贴 GitHub 仓库、目录或文件链接，应用会自动给模型启用 `github_read` 工具：

- 支持 `github.com/owner/repo`、`/tree/…`、`/blob/…`、`/raw/…`、`raw.githubusercontent.com/…`，以及 `owner/repo` 加 `path`/`ref`。
- 目录按页列条目，文本/代码/README/Markdown/配置/CSV/JSON/YAML 按行分页读；`.ipynb` 会渲染 cell 代码和 Markdown（省略输出）。每页带 `has_more`、`next_start_line`、`next_start_column`，模型可继续读，不静默截断。
- 二进制（图片/PDF/压缩包等）只返回类型/大小说明；Git LFS 指针会明确标注。
- 私有仓库：设置 → **GitHub 访问令牌** 填入可选 PAT（经典令牌 `repo`，fine-grained 给目标仓库 `Contents: Read-only`）。Token 只存本机、只发给 `api.github.com`，不会进入聊天消息/模型上下文；不要在聊天里粘贴 Token。
- 实测脚本：`tool/github_live_check.dart`（`GITHUB_TOKEN` 可选，`KADO_API_KEY` 可选）；测试细节见 `docs/github-reader.md`。

## 构建

需要 Flutter 3.50+（Dart 3.14）与 Android SDK 36。

```bash
flutter pub get
flutter analyze
flutter build apk --release --target-platform android-arm64
# 出包后自检：每个被声明的 ABI 都必须带 libflutter.so（否则装到对应设备上启动即崩）
python tool/check_apk_abi.py build/app/outputs/flutter-apk/app-release.apk
```

- `--target-platform` 现在会**自动收紧 abiFilters**（`android/app/build.gradle.kts`）：
  以前只有 `build-abis.cmd` 设 `keepsakeAbi` 才过滤，按上面这条命令出包会得到
  「声明 3 个 ABI、只带 arm64 引擎库」的必崩包。
- 应用只面向 Android（Windows / iOS 未验证）。
- 发布包目前使用 debug 签名，覆盖安装前请先备份并卸载旧版。

## 架构

- `lib/features/**`：会话列表、聊天、设置、角色卡等页面与私有组件。
- `lib/core/db`：drift（SQLite），会话 / 消息 / 附件 / 角色卡 / 用量。
- `lib/core/api`：OpenAI 与 Anthropic 协议客户端、模型列表、文件上传。
- `lib/core/import`：DeepSeek 导出 ZIP 解析、导入任务队列、子集导出。
- `lib/core/chat`：上下文构建、系统提示、Markdown 与代码块渲染。
- Riverpod 管状态，chat 控制器持有消息树（分支）。

## 隐私

- API Key 只保存在本机设置（SharedPreferences），不会随代码或仓库提交。
- Kado 的 Workspace Key 直连只适合自用（与现有本地保存 Key 的模式一致）；公开产品请改用 Kado OAuth PKCE 或代理，不要把共享 Key 打进分发包。
- 导入的会话数据只写本地 SQLite，不上传。

## 设计

界面按 `docs/design-handoff/` 里的设计交付包实现：`tokens.md`（颜色/排版/间距）、`screens/`（5 张 2× 设计表）、`specs/screens.md`（逐帧规格）。

## 致谢

- 流式与 Markdown：`flutter_markdown`、`flutter_math_fork`、`flutter_highlight`。
- 数据：drift / sqflite。
- 设计交付包：由项目作者与 AI 设计师协作产出。

## License

MIT
