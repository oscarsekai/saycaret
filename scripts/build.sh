#!/bin/bash
# 編譯並組成 build/SayCaret.app，再用本機自簽憑證簽章（CONTRACT 決策 2、12）。
# 用法：scripts/build.sh
set -euo pipefail
cd "$(dirname "$0")/.."
# xcode-select 指向的 Command Line Tools 不能用（swift-package 壞掉），用 Xcode 的工具鏈
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer

swift build -c release --product SayCaret
BIN="$(swift build -c release --show-bin-path)/SayCaret"

APP=build/SayCaret.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/worker"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp "$BIN" "$APP/Contents/MacOS/SayCaret"
# 轉錄程序的所有模組（不含 tests）。只列舉檔名的話，新增模組會漏打包，app 裡的轉錄程序一啟動就 ModuleNotFoundError
cp worker/*.py "$APP/Contents/Resources/worker/"
# 用哪個語音模型（lean-memory 第 7 條）：app 讀「要啟動的腳本」旁那份，所以跟著腳本打包
cp worker/asr_model.txt "$APP/Contents/Resources/worker/"
# 用正式的 venv 實際 import 一次打包進去的轉錄程序，缺模組就在這裡失敗，不要等到使用者按下快捷鍵
VENV_PY="$HOME/Library/Application Support/SayCaret/venv/bin/python"
if [ -x "$VENV_PY" ]; then
  "$VENV_PY" -I -B -c "import sys; sys.path.insert(0, sys.argv[1]); import saycaret_worker" "$APP/Contents/Resources/worker" \
    || { echo "打包進 app 的轉錄程序 import 失敗" >&2; exit 1; }
fi

# app 圖示：從向量圖產生各尺寸的 .icns（ui-design PRD app 圖示）；畫面裡用的是同一張 SVG
ICONSET="$(mktemp -d)/AppIcon.iconset"
swift scripts/make_icon.swift Resources/AppIcon.svg "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$(dirname "$ICONSET")"
cp Resources/AppIcon.svg "$APP/Contents/Resources/AppIcon.svg"

# 畫面用的 Roboto 與它的 OFL 授權檔（ui-design PRD 字型）；啟動時只註冊給 SayCaret 自己用
mkdir -p "$APP/Contents/Resources/Fonts"
cp Resources/Fonts/Roboto.ttf Resources/Fonts/OFL.txt "$APP/Contents/Resources/Fonts/"

# 少了 NSAudioCaptureUsageDescription，建立 process tap 會成功但錄到的全是 0（決策 1）；最低版本也要是 14.2
plutil -p "$APP/Contents/Info.plist" | grep -q '"NSAudioCaptureUsageDescription"' \
    || { echo "Info.plist 缺 NSAudioCaptureUsageDescription" >&2; exit 1; }
plutil -p "$APP/Contents/Info.plist" | grep -q '"LSMinimumSystemVersion" => "14.2"' \
    || { echo "Info.plist 的 LSMinimumSystemVersion 不是 14.2" >&2; exit 1; }

scripts/sign.sh "$APP"
echo "已建立 $APP"
