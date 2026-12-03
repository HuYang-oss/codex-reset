---
name: codex-rest-native-design
description: Design or visually validate Codex Rest’s native macOS popover, chat chooser, settings, or status item. Use for changes to layout, controls, wording, appearance, and accessibility.
---

# Codex Rest 原生设计

从 `Theme.swift` 的 `RestDesign`、`PanelState.swift` 的面板尺寸与 [设计系统](../../../docs/DESIGN.md) 开始。现有 SwiftUI/AppKit 布局、双语文案、任务状态和快捷键是实现基线。

- 概览的视觉顺序是当前状态、额度与重置时间、已守护任务、操作。使用 400 点宽的同一 popover 承载概览和选择。列表滚动，操作始终可见。优先给任务名提供两行空间，保留完整标题的辅助提示。
- 设置使用系统窗口、分段选择和滚动内容，默认 520×324 点，最小 440×252 点，正文限制最大宽度。信息层级用 15 点标题、13 点正文与任务名、12 点区块标题、11 点次要信息。用系统字体，关键百分比与时间使用等宽数字。通用设置默认展示 5 小时额度，允许切到每周。
- 使用原生按钮、复选框、开关、SF Symbols 和系统强调色。备用色只标记状态，并同时显示状态文字。系统 NSPopover 提供材质。按键焦点、Esc、恢复确认和 Reduce Motion 都要保留。
- 先观察实际运行的小窗口、深色、长文本和异常状态，再集中改影响使用的差异。截图时用 [本地隔离夹具](../../../../reports/product-refresh/visual-tools/) 启动测试 bundle，使用伪造对话与 stub app-server。观察实拍和 AX 状态，确认搜索、勾选、切换、关闭和设置尺寸。报告实测和未测项。
- 设计审核中需依据 [Apple macOS HIG](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos)、[Typography](https://developer.apple.com/design/human-interface-guidelines/typography) 和 [Layout](https://developer.apple.com/design/human-interface-guidelines/layout)。项目证据可通过 `../reports/product-refresh/` 查阅。
