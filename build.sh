#!/bin/bash
# 打成一个可双击运行的 .app（SwiftPM 直接 build 出来的是个裸可执行文件，
# 没有 bundle id 时系统会把权限/偏好记到终端头上，打包后更像一个真正的 App）
set -euo pipefail
cd "$(dirname "$0")"

CONFIG=${1:-release}
swift build -c "$CONFIG"

BIN=$(swift build -c "$CONFIG" --show-bin-path)/ZYSubPlayer
APP="build/ZYSubPlayer.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/ZYSubPlayer"

# 应用图标：Assets/AppIcon-1024.png → .icns
ICON_SRC="Assets/AppIcon-1024.png"
if [ -f "$ICON_SRC" ]; then
  ICONSET="build/AppIcon.iconset"
  rm -rf "$ICONSET"
  mkdir -p "$ICONSET"
  for size in 16 32 64 128 256 512 1024; do
    sips -z "$size" "$size" "$ICON_SRC" --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  done
  for size in 16 32 128 256 512; do
    dbl=$((size * 2))
    cp "$ICONSET/icon_${dbl}x${dbl}.png" "$ICONSET/icon_${size}x${size}@2x.png"
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
  rm -rf "$ICONSET"
  echo "图标已打包：AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>ZYSubPlayer</string>
    <key>CFBundleIdentifier</key><string>io.github.zhaoyanstudio.ZYSubPlayer</string>
    <key>CFBundleName</key><string>ZYSubPlayer</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>__BUILD__</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>需要调用系统语音识别模型，为播放中的音频生成实时字幕。</string>
    <key>NSHumanReadableCopyright</key><string>Copyright © 2026 赵岩</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
    <!-- 允许从 Finder 双击 / open -a 用本 App 打开视频；Rank 用 Alternate 不去抢默认播放器 -->
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>视频文件</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.movie</string>
                <string>public.mpeg-4</string>
                <string>com.apple.quicktime-movie</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

# 构建号用时间戳，保证每次打包都不同 → LaunchServices / Dock 图标缓存必然失效重读
sed -i '' "s/__BUILD__/$(date +%s)/" "$APP/Contents/Info.plist"

codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "打包完成：$APP"
echo "运行：open \"$APP\""
