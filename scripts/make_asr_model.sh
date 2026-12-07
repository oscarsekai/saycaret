#!/bin/bash
# 從原始權重產生語音模型（lean-memory 第 7 條）：Breeze-ASR-25 → MLX，量化成 8 或 6 bit。
# 用法：scripts/make_asr_model.sh <8|6> [--out <資料夾>]
#   預設輸出 ~/.cache/breeze-mlx-q<bits>；目標已存在就停下，不覆寫（要比對現有的 q8 請用 --out 輸出到別處）。
# 要網路，下載約 3GB。轉檔用 SayCaret venv 的 python（裡面有 mlx、torch、mlx_whisper）。
set -euo pipefail

# 固定版本：權重與轉檔腳本都釘住，每次做出來一樣
HF_REPO="MediaTek-Research/Breeze-ASR-25"
HF_REVISION="cffe7ccb404d025296a00758d0a33468bec3a9d0"
CONVERT_COMMIT="e52c128d113f10546f0fa391f87edcc58d3880cb"  # ml-explore/mlx-examples 的 whisper/convert.py
PY="$HOME/Library/Application Support/SayCaret/venv/bin/python"
HF="$HOME/Library/Application Support/SayCaret/venv/bin/hf"

usage() { echo "用法：$0 <8|6> [--out <資料夾>]" >&2; exit 2; }
[ $# -ge 1 ] || usage
bits="$1"; shift
[ "$bits" = 8 ] || [ "$bits" = 6 ] || usage
out="$HOME/.cache/breeze-mlx-q$bits"
if [ $# -gt 0 ]; then
  [ "$1" = "--out" ] && [ $# -eq 2 ] || usage
  out="$2"
fi

if [ -e "$out" ]; then
  echo "目標已存在，不覆寫：$out" >&2
  exit 1
fi
[ -x "$PY" ] && [ -x "$HF" ] || { echo "找不到 SayCaret 的 venv：先跑 scripts/install.sh（或 uv sync）" >&2; exit 1; }

mkdir -p "$(dirname "$out")"
work="$(mktemp -d "${TMPDIR:-/tmp}/saycaret-asr-model.XXXXXX")"
part="$out.part.$$"  # 跟目標同一個磁碟區，完成後 mv 才是原子的
trap 'rm -rf "$work" "$part"' EXIT

curl -fsSL "https://raw.githubusercontent.com/ml-explore/mlx-examples/$CONVERT_COMMIT/whisper/convert.py" -o "$work/convert.py"
"$HF" download "$HF_REPO" model.safetensors config.json --revision "$HF_REVISION" --local-dir "$work/hf"

# 量化範圍同現有的 q8：convert.py 的 nn.quantize 量化 Linear 與 Embedding，group size 64
"$PY" "$work/convert.py" --torch-name-or-path "$work/hf" --mlx-path "$part" -q --q-group-size 64 --q-bits "$bits"

# mlx_whisper 讀的檔名是 weights.safetensors，convert.py 存成 model.safetensors
mv "$part/model.safetensors" "$part/weights.safetensors"
[ -s "$part/weights.safetensors" ] && [ -s "$part/config.json" ] || { echo "轉檔沒有產生完整的檔案" >&2; exit 1; }
[ -e "$out" ] && { echo "轉檔期間目標出現了，不覆寫：$out" >&2; exit 1; }
mv "$part" "$out"
echo "已產生 $out"
