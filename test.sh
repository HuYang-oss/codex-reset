#!/bin/bash
# 运行 Swift Testing 测试。
# 本机只有 Command Line Tools 时，默认 SDK 27.2 缺少 SwiftUIMacros/TestingMacros
# 插件；使用 26.5 SDK 并显式加载 TestingMacros。
set -euo pipefail
cd "$(dirname "$0")"

SDK_PATH="${CODEXRESET_SDK:-}"
if [ -z "$SDK_PATH" ] && [ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]; then
    SDK_PATH="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
fi

ARGS=(test)
if [ -n "$SDK_PATH" ]; then
    ARGS+=(--sdk "$SDK_PATH")
fi

PLUGIN_DIR="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
if [ -d "$PLUGIN_DIR" ] && [ "$(xcode-select -p 2>/dev/null)" = "/Library/Developer/CommandLineTools" ]; then
    PLUGIN="$PLUGIN_DIR#/Library/Developer/CommandLineTools/usr/bin/swift-plugin-server"
    ARGS+=(-Xswiftc -external-plugin-path -Xswiftc "$PLUGIN")
fi

# 允许传入 --filter 等附加参数（例如只跑真实 CLI 的隔离集成测试）。
ARGS+=("$@")

swift "${ARGS[@]}"
