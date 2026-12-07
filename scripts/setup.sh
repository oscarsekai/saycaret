#!/bin/bash
# 從剛 clone 下來的狀態一路裝到能用：檢查環境、建 Python 環境、準備模型，最後交給 scripts/install.sh。
# 每一步都先看東西在不在，已經有的就跳過，所以中途失敗可以直接重跑。
# 用法：scripts/setup.sh [--check]
#   --check：只檢查環境並列出還缺什麼，不下載、不安裝。
set -euo pipefail
cd "$(dirname "$0")/.."

CHECK_ONLY=0
case "${1:-}" in
  "") ;;
  --check) CHECK_ONLY=1 ;;
  *) echo "用法：$0 [--check]" >&2; exit 2 ;;
esac

SUPPORT="$HOME/Library/Application Support/SayCaret"
ASR_NAME="$(tr -d '[:space:]' < worker/asr_model.txt)"
ASR_DIR="$HOME/.cache/$ASR_NAME"
PUNCT_NAME="sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8"
PUNCT_FILE="$HOME/.cache/punct/$PUNCT_NAME/model.int8.onnx"
SPEAKER_DIR="$HOME/.cache/speaker"
SEG_FILE="$SPEAKER_DIR/sherpa-onnx-pyannote-segmentation-3-0/model.onnx"
VOICE_FILE="$SPEAKER_DIR/3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx"
SHERPA="https://github.com/k2-fsa/sherpa-onnx/releases/download"

# 1. 環境：這幾項腳本沒辦法代裝，缺了就全部列出來再停
problems=()
[ "$(uname -m)" = arm64 ] || problems+=("要 Apple Silicon 的 Mac（這台是 $(uname -m)）：語音模型用 MLX，Intel Mac 跑不了")
os="$(sw_vers -productVersion)"
os_major="${os%%.*}"; os_rest="${os#*.}"; os_minor="${os_rest%%.*}"
if [ "$os_major" -lt 14 ] || { [ "$os_major" -eq 14 ] && [ "$os_minor" -lt 2 ]; }; then
  problems+=("要 macOS 14.2 以上（這台是 ${os}）")
fi
[ -d /Applications/Xcode.app ] || problems+=("要完整的 Xcode，裝在 /Applications/Xcode.app（從 App Store 裝，裝完開一次同意授權；只有 Command Line Tools 不行）")
command -v uv >/dev/null || problems+=("要 uv：brew install uv，或 curl -LsSf https://astral.sh/uv/install.sh | sh")
case "$ASR_NAME" in
  breeze-mlx-q8|breeze-mlx-q6) ;;
  *) problems+=("worker/asr_model.txt 寫的是 ${ASR_NAME}，這支腳本只會產生 breeze-mlx-q8、breeze-mlx-q6") ;;
esac
if [ ${#problems[@]} -gt 0 ]; then
  printf '環境不符，先處理這些再重跑：\n' >&2
  printf '  - %s\n' "${problems[@]}" >&2
  exit 1
fi

if [ "$CHECK_ONLY" -eq 1 ]; then
  echo "環境符合。還沒準備好的："
  [ -x "$SUPPORT/venv/bin/python" ] || echo "  - Python 環境"
  [ -f "$ASR_DIR/weights.safetensors" ] || echo "  - 語音模型 ${ASR_NAME}（要下載約 3GB）"
  [ -f "$PUNCT_FILE" ] || echo "  - 標點模型（約 65MB）"
  { [ -f "$SEG_FILE" ] && [ -f "$VOICE_FILE" ]; } || echo "  - 說話者模型（選用，約 35MB）"
  [ -d /Applications/SayCaret.app ] || echo "  - SayCaret.app"
  exit 0
fi

# 2. Python 環境：產生語音模型要用它，所以排在模型前面
mkdir -p "$SUPPORT"
UV_PROJECT_ENVIRONMENT="$SUPPORT/venv" uv sync --project worker --frozen --no-dev --python 3.12

# 3. 語音模型
if [ -f "$ASR_DIR/config.json" ] && [ -f "$ASR_DIR/weights.safetensors" ]; then
  echo "語音模型已存在：$ASR_DIR"
else
  # 上次中斷留下的半成品資料夾會讓 make_asr_model.sh 以為已經做好而停下
  if [ -e "$ASR_DIR" ]; then
    echo "$ASR_DIR 存在但檔案不完整：確認裡面沒有要留的東西後刪掉它，再重跑" >&2
    exit 1
  fi
  scripts/make_asr_model.sh "${ASR_NAME#breeze-mlx-q}"
fi

# 4. 標點模型
if [ -f "$PUNCT_FILE" ]; then
  echo "標點模型已存在"
else
  mkdir -p "$HOME/.cache/punct"
  curl -fL "$SHERPA/punctuation-models/$PUNCT_NAME.tar.bz2" | tar -xj -C "$HOME/.cache/punct"
  [ -f "$PUNCT_FILE" ] || { echo "標點模型解開後找不到 $PUNCT_FILE" >&2; exit 1; }
fi

# 5. 說話者模型：選用，下載失敗不擋安裝（筆記退回只標「我／對方」）
speaker_models() {
  mkdir -p "$SPEAKER_DIR"
  [ -f "$SEG_FILE" ] || curl -fL "$SHERPA/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2" | tar -xj -C "$SPEAKER_DIR"
  # 先下載到暫存檔名再改名，中斷時不會留下半個模型檔被當成完整的
  [ -f "$VOICE_FILE" ] || { curl -fL -o "$VOICE_FILE.part" "$SHERPA/speaker-recongition-models/$(basename "$VOICE_FILE")" && mv "$VOICE_FILE.part" "$VOICE_FILE"; }
}
speaker_models || echo "提醒：說話者模型沒下載成功，之後重跑這支腳本會再試一次" >&2

# 6. 編譯、簽章、裝到 /Applications、啟動
exec scripts/install.sh
