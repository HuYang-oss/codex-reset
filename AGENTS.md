# CodexReset 项目协作说明

本文件只适用于 CodexReset macOS 应用源码，不适用于用户主目录下的法律或其他项目。

## 项目

- 原生 macOS 菜单栏 App（SwiftUI + AppKit，macOS 14+，本机 macOS 27 / SDK 26.5）。
- 自有 `codex app-server` stdio 子进程；不监听端口，不修改 `~/.codex/config.toml`。
- 版本 2.3.0（2.0.0 为恢复机制基线，2.2.0 为面板内联选择基线）；架构、恢复机制、设计系统见项目根：
  - `../ARCHITECTURE.md`
  - `../reports/RECOVERY_DESIGN.md`
  - `docs/DESIGN.md`
  - `../REQUIREMENTS.md`

## 构建与测试

```bash
swift build -c release --sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk
./test.sh
python3 Tests/Fixtures/run-live-regression.py
```

- 不安装完整 Xcode；使用 Command Line Tools。
- UI 截图/测试模式：`CODEXRESET_POPOVER_TEST=1`、`CODEXRESET_PANEL_WINDOW=1`、`CODEXRESET_FAKE_QUOTA=1`、`CODEXRESET_APPEARANCE=light|dark`；只用于隔离测试 App `com.codexreset.CodexResetTest`，不要对生产 App 使用。

## 设计规则（必读）

- 涉及界面时调用项目级 `codex-rest-native-design`。视觉证据和恢复入口在 `../reports/product-refresh/PROGRESS.md`。

- 先读 `docs/DESIGN.md` 和项目级 Skill：
  - `../skills/apple-liquid-glass/SKILL.md`
  - `../skills/apple-motion-feel/SKILL.md`
- 系统优先、删除优先：Popover 使用系统 Liquid Glass，内容层不用 `.glassEffect`；颜色用系统语义色；橙色只做警告；主操作用系统 prominent 按钮。
- 不新增第三方运行时依赖；不引入自定义毛玻璃、渐变、阴影来冒充 Liquid Glass。
- 所有自写动画读 Reduce Motion；不做每秒刷新或全列表动画。

## 安全边界

- 不抢写锁、不删锁文件、不 `pkill`、不结束桌面端/VS Code/其他 Agent。
- 不向真实 Codex 会话发送测试消息；不消耗真实额度做测试。
- 不读取/打印凭据、accountId、objective、完整对话内容。
- 部署/重启生产 App 前确认没有正在进行的 CodexReset 恢复批次，且不中断用户正在执行的 Codex 任务。
