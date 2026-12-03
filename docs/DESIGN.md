# Codex Rest 2.3 设计系统

Codex Rest 是菜单栏里的状态工具。它回答当前能否恢复、哪些对话在等待、额度何时重置，以及下一步能做什么。构建、编辑和运行对话仍从 Codex 打开。

| 项目 | 实现 |
| --- | --- |
| 布局 | 概览与选择共用 400 pt 宽的系统 Popover。概览高度跟随任务数与屏幕可见区，长列表滚动，操作栏固定。选择页优先保证搜索和列表。 |
| 设置 | 独立可缩放系统窗口，默认 520×324 pt 内容区，最小 440×252 pt。分段切换通用、续跑指令、用量记录、诊断，正文最大宽度 580 pt。 |
| 字体 | 系统字体。主标题 15 pt 半粗，正文和任务名 13 pt，区块标题 12 pt 半粗，说明 11 pt。额度值与时间用等宽数字，正文使用系统字距。 |
| 间距与对齐 | 主横向边距 16 pt，主要区块间隔 16 pt，相邻元素 8 pt，紧凑元素 4 pt。额度指标列等宽，数值右对齐。任务状态与标题留出独立图标列。 |
| 控件 | 常用按钮、开关、分段选择、复选框由系统绘制。独立图标操作热区 28 pt，双行任务基准 54 pt。超长标题保留两行和完整提示。 |
| 菜单栏额度 | 通用设置在 5 小时与每周窗口间切换，默认 5 小时。数字与额度环跟随选择。等待时仍显示实际限制的恢复倒计时，概览保留两项额度。 |
| 颜色 | 正文用 primary/secondary，操作用系统强调色，等待与失败由图标、文字和语义色共同表达。额度区的色条有直接可读的比例。 |
| 圆角与材质 | Popover、按钮与窗口外观由系统决定。搜索、编辑器和日志小范围内容底仅用 6 pt 圆角。内容区采用稳定底色，系统 NSPopover 提供玻璃材质。 |
| 动效 | 状态切换及数值变化采用轻量系统过渡，遵从 Reduce Motion。隐藏面板时移除内容树。 |
| 可访问性 | 使用原生焦点环；标签说明 SF Symbol 行为；裸色值附文字；支持通过 Esc 返回选择页、⌘F 查找、⌘, 设置、⌘W 关闭。 |

集中测量在 `Theme.swift` 的 `RestDesign` 与 `PanelState.swift`。选择页的短标签与操作优先级由 `ThreadPickerView.swift` 定义。改布局先读 [实拍与证据](../../reports/product-refresh/)，高风险路径用隔离夹具验证。系统字体、空间层级和可见区参考 Apple [Designing for macOS](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos)、[Typography](https://developer.apple.com/design/human-interface-guidelines/typography) 与 [Layout](https://developer.apple.com/design/human-interface-guidelines/layout)。
