# Mermaid 流程图样式（0.4.74）

旧版 Mermaid 用 App 的绿色主题 + 默认 `sans-serif`，在手机上文字小、直角方块、
多行中文挤在一起，`<b>` 标签还会变成字面文字。0.4.74 在桥接脚本里重做了流程图
外观，目标是 ChatGPT 那种清爽的卡片式流程图，同时保留模型自己写的配色/样式。

## 改动前 / 后

同一份 Mermaid 源码（含 `style` 上色）：

改前：

![Mermaid 改前](images/mermaid-before.png)

改后（ChatGPT 风格）：

![Mermaid 改后](images/mermaid-after.png)

自定义配色/深色标题条/分组框的多样设计仍然保留：

![Mermaid 自定义设计](images/mermaid-custom-after.png)

## 做了什么

- **配色**：`theme: base` + 中性主题（白底、浅灰描边 `#D0D7DE`、深灰正文、灰色细线）；
  模型显式写的 `style` / `classDef`（蓝色、绿色、深蓝底白字等）仍然生效。
- **响应式换行**：在交给 Mermaid 前给引号里的长中文标签插入 `<br/>`（每行约 18 个全角字宽），
  让 Mermaid 自己按手机宽度重新排版，而不是把整张宽图缩到看不清。
- **卡片化**：节点统一约 12px 圆角；单节点 rank 自动放宽到统一宽度；外层卡片圆角 18、
  浅色描边与 14px 内边距；右下「放大」改成不挡图的图标按钮（点击图表仍可全屏缩放）。
- **文字**：去掉字面 HTML 标签；首行加粗；浅色卡片多行左对齐，深色底节点保持居中；
  行距 1.3em（首行后 1.6em 留呼吸感），并向下补足节点高度，不遮挡箭头。
- **兼容**：只处理 flowchart；时序图/饼图/状态图/ER 等不受影响。`htmlLabels:false` 保留
  （`flutter_svg` 不支持 `foreignObject`）。

## 验证

- 用本地实际资源（`assets/web/mermaid.min.js` + `mermaid_bridge.js`）在 Edge headless
  中渲染同一份示例与自定义设计示例，截图见上；改后无标签泄漏、无文字重叠。
- `test/mermaid_theme_test.dart` 回归桥接脚本的关键样式入口；
  `test/markdown_structured_render_test.dart` / `test/mermaid_viewer_test.dart` 回归代码块、
  全屏查看页。
- 全量 `flutter test --no-pub` 通过（数量见当次构建记录）；`flutter analyze --no-pub`
  仍仅有仓库原有告警。
