# GitHub 仓库读取工具

面向模型的 `github_read` 工具：用户在任意 OpenAI 兼容平台（Kado / DeepSeek / 自定义 OpenAI）的聊天里贴 GitHub 链接，模型可读目录、拉取源代码和文档，不依赖网页搜索摘要。

## 用法

1. 直接发送 GitHub 链接（也可只发 `owner/repo` 再让模型配合 `path`/`ref`）：
   - `https://github.com/octo/demo`
   - `https://github.com/octo/demo/tree/main/lib`
   - `https://github.com/octo/demo/blob/main/README.md`
   - `https://github.com/octo/demo/raw/main/README.md`
   - `https://raw.githubusercontent.com/octo/demo/main/README.md`
   - 支持 `HEAD`、commit SHA、tag、含 `/` 的分支（如 `release/1.100`）、`refs/heads/…` / `refs/tags/…`。
2. 私有仓库或匿名 API 限额不足时：**设置 → GitHub 访问令牌**。
   - 经典 PAT：勾 `repo`；fine-grained PAT：目标仓库 `Contents: Read-only`（`Metadata: Read` 供仓库元数据）。
   - Token 只存本机 SharedPreferences，只发给 `api.github.com`；不会进入聊天消息、模型请求或日志/诊断包。
   - 模型/工具错误会提示用户去设置填写，绝不让用户在聊天里粘贴 Token。

## 工具返回

- `kind=directory`：按页返回 `entries`（`name`/`path`/`type`/`size_bytes`）、`total_entries`、`has_more`；下一页用相同的 `start_line`（条目序号）+ `line_count`。
- `kind=file`：带行号的 `content`、`total_lines`、`start_line`/`end_line`、`returned_lines`、`returned_chars`、`has_more`、`next_start_line`、`next_start_column`。
  - 默认每页 200 行；`line_count` 范围 1–400；每页字符预算 14000。
  - 单行超预算时按 `next_start_column` 续读，不会丢后半行；也不会从 UTF-16 代理对中间切开。
  - `has_more=true` 时模型继续调用直到读完或满足需要；最后一轮强制无工具作答。
  - 同一轮多页读取复用 Contents/Git Blob 缓存，不重复下载大文件。
- `.ipynb`：渲染 cell 的代码/Markdown（省略 outputs），保持分页。
- 二进制（图片/PDF/压缩包/可执行等）、非 UTF-8、LFS 指针：返回类型/大小/说明，不当文本硬读。
- 单个文本读取上限 8 MiB；GitHub API 文件读取支持 >1 MiB（Git Blob raw）。

## 主要文件

- `lib/core/github/github_reader.dart`：URL/ref 解析、Contents/Git Blob API、分页、缓存、错误映射。
- `lib/core/api/openai_client.dart`：`github_read` 函数声明与工具循环；修好流式 tool-call 分片、工具轮 reasoning_content、最后一轮不执行工具、断流提示等。
- `lib/core/api/chat_backend.dart` / `lib/features/chat/chat_controller.dart`：检测用户历史里的 GitHub 链接后自动启用工具；仅 OpenAI 兼容协议，后台摘要/抽取请求不启用。
- `lib/core/settings.dart`、`lib/features/settings/settings_screen.dart`：`github_token` 持久化、访问令牌弹层（遮挡/可显示/清空）。
- `lib/core/diagnostics_log.dart`：遮盖 classic / fine-grained GitHub Token。
- `tool/github_live_check.dart`：真实 API 冒烟脚本（`GITHUB_TOKEN` 可选，`KADO_API_KEY` 可选）。

## 真实接口测试

```powershell
$env:GITHUB_TOKEN = '<可选 GitHub PAT>'
$env:KADO_API_KEY = '<可选 Kado Key>'
dart run tool/github_live_check.dart
```

2026-12-20 结果：**PASS=6 / FAIL=0 / SKIP=0**。

- 公开仓库根目录（flutter/flutter）→ 36 条、默认分支 master。
- 公开文件分页续读（本仓库 README）→ 第 1 页 1–20、第 2 页 21–40。
- 含斜杠分支 `release/1.100`（microsoft/vscode）→ ref/path 正确。
- >1MB 文本（flutter icons.dart，1,831,684 字节 / 29,454 行）→ Git Blob raw 成功。
- 私有仓库 `2806577488/keepsake-1214` → 目录 11 条。
- 真实 Kado 模型调用 `github_read` 读取私有仓库根目录 → `calls=1, directory=1`，最终回答成功。

额外人工真实调用（同一套 `OpenAiClient` + `GitHubReader`）：

- Kado 读公开 README → 1 次工具调用，正确答出版本与字段；
- 私有仓库根目录 → 1 次调用，列前 5 条；
- flutter README 全文：按提示 `line_count=50`，模型自动用 `next_start_line` 读了 3 次（1–50 / 51–100 / 101–128）；
- Kado 开内置联网 + GitHub 工具同一轮 → 正常完成，无错误。

## 自动化测试

```powershell
flutter test
```

GitHub 功能新增 **182** 个测试（全量总数见下方最新执行记录）：

- `test/github_reader_test.dart`（21）：URL/目录/文件/分页/大文件缓存/ipynb/二进制/分支解析/错误/Token 不回显。
- `test/github_reader_adversarial_test.dart`（84）：独立对抗测试，包含全部已修复回归（大小写链接、坏编码、显式 ref/path、hex 分支名、默认分支扩展名、qualified ref、UTF-16 代理对、malformed matching-refs、空仓库、缓存、超长行、编码、错误分类等）。
- `test/github_tools_test.dart`（6）：OpenAI 工具声明与多轮回填、Kado/DeepSeek、内置/外部搜索、错误续跑、10 轮长文档。
- `test/github_integration_extra_test.dart`（38）：独立集成对抗测试（工具门控矩阵、分片 tool_calls、多工具并发、超时/取消/断流、SSE 错误、token 隔离、回归）。
- `test/github_settings_test.dart`（4）：`githubToken` 往返/持久化/清除/脱敏。
- `test/github_security_ui_extra_test.dart`（29）：独立安全/UI 测试（诊断脱敏、真实 ChatController 门控隔离、令牌弹层遮挡/显示/保存/清除/键盘提交、误报与文案回归）。

2026-12-20 最终全量执行：`flutter test --no-pub` **580 个全部通过**
（基线 398 + GitHub 182）。`flutter analyze --no-pub` 仅剩仓库原有的
12 条 warning/info，新增源码与测试无告警。

0.4.73 加入能力域自动路由、Kado 广告过滤、Markdown 结构化输出渲染回归后，
全量 `flutter test --no-pub` 为 **650 个全部通过**；analyze 仍仅原有 12 条。
