#!/bin/bash
# 一次裝好 SayCaret（CONTRACT 2.9）：venv、編譯、測試、簽章、裝到 /Applications、詞庫、Fn 設定、啟動。重跑不會壞事。
# 用法：scripts/install.sh
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
SUPPORT="$HOME/Library/Application Support/SayCaret"

# 1. 模型檔和 uv
# 語音模型用哪個資料夾只寫在 worker/asr_model.txt（lean-memory 第 7 條），app 與轉錄程序讀同一份
ASR_NAME="$(tr -d '[:space:]' < worker/asr_model.txt)"
ASR_DIR="$HOME/.cache/$ASR_NAME"
missing=()
for f in "$ASR_DIR/config.json" "$ASR_DIR/weights.safetensors" \
  "$HOME/.cache/punct/sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8/model.int8.onnx"; do
  [ -f "$f" ] || missing+=("$f")
done
command -v uv >/dev/null || missing+=("uv（brew install uv）")
[ -d /Applications/Xcode.app ] || missing+=("/Applications/Xcode.app")
if [ ${#missing[@]} -gt 0 ]; then
  printf '缺少：%s\n' "${missing[@]}" >&2
  case "$ASR_NAME" in
    breeze-mlx-q*) printf '語音模型（%s）可以這樣產生（要網路，約 3GB）：scripts/make_asr_model.sh %s\n' "$ASR_NAME" "${ASR_NAME#breeze-mlx-q}" >&2 ;;
  esac
  exit 1
fi
# 說話者模型（speakers 第 4 條）：缺了照樣安裝，筆記只標「我／對方」、設定顯示學不起來的原因
SPEAKER="$HOME/.cache/speaker"
for f in "$SPEAKER/sherpa-onnx-pyannote-segmentation-3-0/model.onnx" "$SPEAKER/3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx"; do
  [ -f "$f" ] || printf '提醒：缺說話者模型 %s（跑 scripts/setup.sh 會下載）\n' "$f" >&2
done

# 2. 依鎖定檔建好或更新 venv（執行時不需要網路，也不需要 uv）
mkdir -p "$SUPPORT"
UV_PROJECT_ENVIRONMENT="$SUPPORT/venv" uv sync --project worker --frozen --no-dev --python 3.12

# 3. 測試、編譯、組 app、簽章
# 公開的 release 版不附測試（測試音檔是使用者自己的錄音），沒有測試資料夾就只編譯
if [ -d Tests ]; then swift test; fi
if [ -d worker/tests ]; then uv run --project worker --frozen pytest -q worker/tests; fi
scripts/build.sh

# 4. 結束正在執行的 SayCaret，再替換
if pgrep -x SayCaret >/dev/null; then
  osascript -e 'tell application id "com.oscarsekai.SayCaret" to quit' >/dev/null 2>&1 || true
  for _ in $(seq 1 30); do pgrep -x SayCaret >/dev/null || break; sleep 0.2; done
  pkill -x SayCaret || true
  sleep 0.5
fi
rm -rf /Applications/SayCaret.app
cp -R build/SayCaret.app /Applications/SayCaret.app

# 5. 詞庫不存在時建空檔（lean-memory 第 13 條）；已有的歷史和詞庫不覆寫
[ -f "$SUPPORT/vocab.txt" ] || : > "$SUPPORT/vocab.txt"

# 6. Fn 鍵：按 🌐 時不執行任何動作（不跳表情符號、不切輸入法、不啟動聽寫），決策 17
defaults write com.apple.HIToolbox AppleFnUsageType -int 0
/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings -u || true

# 7. 啟動
open /Applications/SayCaret.app
echo "SayCaret 已安裝並啟動"
