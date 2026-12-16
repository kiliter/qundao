#!/usr/bin/env bash
set -euo pipefail
MODE="${1:-run}"
case "$MODE" in
  run|--build-only|--verify|--debug|--logs|--telemetry) ;;
  *) echo "支持参数：--build-only、--verify、--debug、--logs、--telemetry" >&2; exit 2 ;;
esac
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
APP_NAME="Qundao"
APP_BUNDLE="$ROOT_DIR/dist/群岛.app"
INSTALLED_BUNDLE="/Applications/群岛.app"
INSTALLED_BINARY="$INSTALLED_BUNDLE/Contents/MacOS/$APP_NAME"
# 复用本机已有的固定本地开发身份；不自动替换证书，也不修改系统信任。
SIGN_IDENTITY="${QUNDAO_SIGNING_IDENTITY:-D01BDF064D9EDF0FBA392837F0A22632515F7F4E}"
APP_VERSION="${QUNDAO_VERSION:-0.6.0}"
APP_BUILD="${QUNDAO_BUILD_NUMBER:-9}"
# 安装包默认用 Release（开启编译优化，SwiftUI 渲染明显更快）；--debug 才用 Debug 以便 lldb 调试。
CONFIG="release"
if [[ "$MODE" == "--debug" ]]; then CONFIG="debug"; fi
ARCH_FLAGS=()
if [[ -n "${QUNDAO_BUILD_ARCHS:-}" ]]; then
  for arch_item in ${QUNDAO_BUILD_ARCHS}; do
    ARCH_FLAGS+=(--arch "$arch_item")
  done
fi
swift build -c "$CONFIG" --scratch-path .build "${ARCH_FLAGS[@]}"
if [[ ${#ARCH_FLAGS[@]} -eq 0 && -x "$ROOT_DIR/.build/$CONFIG/$APP_NAME" ]]; then
  BIN_PATH="$ROOT_DIR/.build/$CONFIG/$APP_NAME"
else
  BUILD_DIR="$(swift build -c "$CONFIG" --scratch-path .build "${ARCH_FLAGS[@]}" --show-bin-path)"
  BIN_PATH="$BUILD_DIR/$APP_NAME"
fi
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
if [[ ! -f "$ROOT_DIR/Resources/AppIcon.icns" || ! -f "$ROOT_DIR/Resources/AppIcon.png" || "$ROOT_DIR/script/make_icon.swift" -nt "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
  swift "$ROOT_DIR/script/make_icon.swift" "$ROOT_DIR/Resources"
fi
if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/"; fi
cat > "$APP_BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Qundao</string>
<key>CFBundleIdentifier</key><string>cn.kiliter.qundao</string>
<key>CFBundleName</key><string>群岛</string>
<key>CFBundleDisplayName</key><string>群岛</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>${APP_VERSION}</string>
<key>CFBundleVersion</key><string>${APP_BUILD}</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>连接本机 Alpha 微信消息服务，读取你选择的账号消息。</string>
<key>NSRemindersFullAccessUsageDescription</key><string>读取并同步你指定的提醒事项列表，展示未完成待办并将你确认的邮件待办写入提醒事项。</string>
<key>NSRemindersUsageDescription</key><string>读取并同步你指定的提醒事项列表，展示未完成待办并将你确认的邮件待办写入提醒事项。</string>
<key>NSAppleEventsUsageDescription</key><string>连接本机 Apple「邮件」读取收件箱邮件，用于本地引导下的邮件内容摘要、待办提取与原邮件跳转。</string>
<key>NSScreenCaptureUsageDescription</key><string>枚举正在运行的应用窗口并将你选择的窗口实时投屏到群岛悬浮小窗中，仅本地显示画面，不录音频、不保存也不上传。</string>
<key>CFBundleURLTypes</key><array><dict><key>CFBundleTypeRole</key><string>Viewer</string><key>CFBundleURLName</key><string>cn.kiliter.qundao</string><key>CFBundleURLSchemes</key><array><string>qundao</string></array></dict></array>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
PLIST
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" --identifier cn.kiliter.qundao --timestamp=none "$APP_BUNDLE"
/usr/bin/codesign --verify --deep --strict "$APP_BUNDLE"
if [[ "$MODE" == "--build-only" ]]; then
  echo "已构建并签名：$APP_BUNDLE"
  exit 0
fi
# 构建与签名校验完全通过后再优雅终止旧进程，等待其完成 SQLite WAL 与日志落盘退出，防止编译失败白杀进程或新旧双实例并发写库。
if /usr/bin/pgrep -x "$APP_NAME" >/dev/null 2>&1; then
  /usr/bin/pkill -TERM -x "$APP_NAME" >/dev/null 2>&1 || true
  for _ in {1..50}; do
    if ! /usr/bin/pgrep -x "$APP_NAME" >/dev/null 2>&1; then
      break
    fi
    sleep 0.1
  done
  if /usr/bin/pgrep -x "$APP_NAME" >/dev/null 2>&1; then
    /usr/bin/pkill -KILL -x "$APP_NAME" >/dev/null 2>&1 || true
    sleep 0.2
  fi
fi
rm -rf "$INSTALLED_BUNDLE"
/usr/bin/ditto "$APP_BUNDLE" "$INSTALLED_BUNDLE"
/usr/bin/codesign --verify --deep --strict "$INSTALLED_BUNDLE"
# 更新本应用的资源修改时间与注册信息，让 Finder / Dock 重新读取图标。
/usr/bin/touch "$INSTALLED_BUNDLE"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$INSTALLED_BUNDLE"
case "$MODE" in
  run|--verify) /usr/bin/open "$INSTALLED_BUNDLE" ;;
  --debug) /usr/bin/lldb -- "$INSTALLED_BINARY" ;;
  --logs|--telemetry) /usr/bin/open "$INSTALLED_BUNDLE"; /usr/bin/log stream --info --style compact --predicate 'process == "Qundao"' ;;
  *) echo "支持参数：--build-only、--verify、--debug、--logs、--telemetry" >&2; exit 2 ;;
esac
if [[ "$MODE" == "--verify" ]]; then
  VERIFIED=0
  for _ in {1..50}; do
    if /usr/bin/pgrep -f "^${INSTALLED_BINARY}$" >/dev/null 2>&1; then
      sleep 0.3
      if /usr/bin/pgrep -f "^${INSTALLED_BINARY}$" >/dev/null 2>&1; then
        VERIFIED=1
        break
      fi
    fi
    sleep 0.1
  done
  if [[ "$VERIFIED" -ne 1 ]]; then
    echo "错误：未检测到从 $INSTALLED_BINARY 启动的群岛进程" >&2
    exit 1
  fi
  echo '群岛已从 /Applications 启动'
fi
