#!/bin/bash
# 编译截图工具到标准 .app 应用包
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
APP="$HERE/AIShot.app"
mkdir -p "$APP/Contents/MacOS"
swift "$HERE/../setup/build_brand_assets.swift" "$HERE/.."
# 最低支持 macOS 13（与 Info.plist 一致），否则朋友较旧的系统打不开截图程序。
swiftc -O -target arm64-apple-macos13.0 -o "$APP/Contents/MacOS/aishot" "$HERE/main.swift" "$HERE/AnnotationEditing.swift" "$HERE/TranslationModel.swift" "$HERE/TranslationPanel.swift" \
  -framework Cocoa -framework Vision -framework NaturalLanguage -framework WebKit
swiftc -O -target arm64-apple-macos13.0 -o "$HERE/stitch" "$HERE/stitch.swift" -framework Cocoa
# 本地 ad-hoc 签名（避免权限/Gatekeeper 问题）
codesign --force --deep -s - "$APP" 2>/dev/null || true
echo "✅ 已构建: $APP"
