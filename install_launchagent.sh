#!/bin/bash
# 安装 LaunchAgent：登录时自动启动 CodexReset 菜单栏 app
# 用法：./install_launchagent.sh
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="CodexReset"
BUNDLE_ID="com.codexreset.CodexReset"

# 与 make_app.sh 相同的安装目录逻辑
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
if [ ! -d "$INSTALL_DIR/$APP_NAME.app" ]; then
    INSTALL_DIR="$HOME/Applications"
fi
APP_PATH="$INSTALL_DIR/$APP_NAME.app/Contents/MacOS/$APP_NAME"
if [ ! -x "$APP_PATH" ]; then
    echo "错误：找不到 $APP_PATH，请先运行 ./make_app.sh" >&2
    exit 1
fi

LA="$HOME/Library/LaunchAgents/$BUNDLE_ID.plist"
LOG_DIR="$HOME/Library/Logs"
LOG_PATH="$LOG_DIR/CodexReset.log"
mkdir -p "$HOME/Library/LaunchAgents" "$LOG_DIR"
# 日志可能含对话 ID/标题，放在用户 Library 下并限制为本人可读。
touch "$LOG_PATH"
chmod 600 "$LOG_PATH"

# 已有配置先备份，避免覆盖用户手工修改。
if [ -f "$LA" ]; then
    cp "$LA" "$LA.bak.$(date +%Y%m%d%H%M%S)"
fi

# 生成 LaunchAgent（替换 app 与日志路径）
sed -e "s|__APP_PATH__|$APP_PATH|g" \
    -e "s|__LOG_PATH__|$LOG_PATH|g" \
    Resources/launchd.plist > "$LA"

# 先卸载旧注册再注册
launchctl bootout "gui/$(id -u)" "$LA" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$LA"

echo "==> 已安装 LaunchAgent：$LA"
echo "==> 日志：$LOG_PATH"
echo "==> 已启动（登录时也会自动启动）"
echo "    卸载：./uninstall.sh"
