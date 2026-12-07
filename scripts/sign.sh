#!/bin/bash
# 用專用鑰匙圈裡的本機自簽程式碼簽章憑證簽 app（CONTRACT 決策 12）。
# 憑證固定，重新編譯後 designated requirement 不變，輔助使用等權限不會失效。
# 鑰匙圈密碼是隨機產生、只存在本機的檔案裡；已設好 partition list，codesign 使用時不跳對話框。
# 用法：scripts/sign.sh <path/to/App.app>
set -euo pipefail
APP="$1"
DIR="$HOME/Library/Application Support/SayCaret/signing"
KC="$DIR/saycaret-signing.keychain-db"
PWFILE="$DIR/keychain-password"
CN="SayCaret Local Code Signing"

if [ ! -f "$KC" ]; then
  mkdir -p "$DIR" && chmod 700 "$DIR"
  openssl rand -hex 24 > "$PWFILE" && chmod 600 "$PWFILE"
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -subj "/CN=$CN" \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" \
    -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=critical,codeSigning" \
    -addext "basicConstraints=critical,CA:false" 2>/dev/null
  P12PW="$(openssl rand -hex 12)"
  openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -name "$CN" \
    -out "$TMP/id.p12" -passout "pass:$P12PW"
  security create-keychain -p "$(cat "$PWFILE")" "$KC"
  security set-keychain-settings "$KC"  # 不自動上鎖
  security unlock-keychain -p "$(cat "$PWFILE")" "$KC"
  security import "$TMP/id.p12" -k "$KC" -P "$P12PW" -T /usr/bin/codesign >/dev/null
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$(cat "$PWFILE")" "$KC" >/dev/null
  rm -rf "$TMP"
  trap - EXIT
fi

security unlock-keychain -p "$(cat "$PWFILE")" "$KC"
HASH="$(security find-identity -p codesigning "$KC" | awk '/"'"$CN"'"/ {print $2; exit}')"
if [ -z "$HASH" ]; then echo "找不到簽章憑證：$KC" >&2; exit 1; fi

# codesign 只在搜尋清單裡的鑰匙圈找憑證：暫時加進去，簽完還原
ORIG=()
while IFS= read -r line; do ORIG+=("$(echo "$line" | sed -e 's/^ *"//' -e 's/"$//')"); done < <(security list-keychains -d user)
# 內建的 bash 3.2 在 set -u 下展開空陣列會報錯；搜尋清單可能是空的，所以用 ${ORIG[@]+…} 的寫法
restore() { security list-keychains -d user -s ${ORIG[@]+"${ORIG[@]}"}; }
trap restore EXIT
security list-keychains -d user -s ${ORIG[@]+"${ORIG[@]}"} "$KC"
codesign --force --sign "$HASH" --identifier com.oscarsekai.SayCaret "$APP"
codesign --verify "$APP"
