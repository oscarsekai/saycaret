# 給 AI agent：幫使用者安裝 SayCaret

你被要求安裝這個 repo 時照這份做。SayCaret 是 Mac 選單列語音輸入 app，轉錄在本機跑；沒有打包好的安裝檔，要在使用者的 Mac 上從原始碼編譯。

## 步驟

1. **clone**（已經在 repo 裡就跳過）：

   ```bash
   git clone https://github.com/oscarsekai/saycaret.git ~/saycaret && cd ~/saycaret
   ```

2. **檢查環境**，不下載、不安裝任何東西：

   ```bash
   scripts/setup.sh --check
   ```

   它列出環境不符的項目就照「環境不符時」處理，處理完再跑一次，直到印出「環境符合」。

3. **先跟使用者說下面三件事，等他同意再往下**：
   - 要下載約 3GB 的語音模型，整個安裝視網路要 10 到 30 分鐘。
   - 安裝會把系統設定「按下 🌐（Fn）鍵時」改成「不執行任何動作」，因為預設快捷鍵是按住 Fn。原本用 Fn 切輸入法或叫表情符號的人會受影響。
   - 會在 `/Applications` 裝 `SayCaret.app`，並在 `~/Library/Application Support/SayCaret/` 與 `~/.cache/` 放 Python 環境和模型，共約 5GB。

4. **安裝**：

   ```bash
   scripts/setup.sh
   ```

   這道指令要跑很久，逾時上限設到 30 分鐘以上，或放背景執行再等它結束。最後一行印出「SayCaret 已安裝並啟動」才算成功。中途失敗：讀錯誤訊息處理後直接重跑，做完的步驟會自動跳過。

5. **請使用者開權限**。這一步你沒辦法代做，把下面這段轉給使用者：
   - SayCaret 啟動後會跳出麥克風和輔助使用的權限要求，照畫面提示到「系統設定 › 隱私權與安全性」打開。
   - 開完後按住 `Fn` 講一句話、放開，文字會打進游標所在的地方。
   - 第一次聽寫要載入模型，會慢幾秒。

6. **回報**：告訴使用者裝好了、預設快捷鍵（見 `README.md` 的表），以及有沒有哪一步是跳過或失敗的。

## 環境不符時

- **不是 Apple Silicon，或 macOS 低於 14.2**：裝不了，直接告訴使用者，不要嘗試繞過。
- **沒有 `/Applications/Xcode.app`**：請使用者從 App Store 安裝 Xcode（約 10GB 以上，你沒辦法代裝），裝完開一次 Xcode 同意授權。只裝 Command Line Tools 不夠。
- **沒有 uv**：有 Homebrew 就 `brew install uv`，沒有就 `curl -LsSf https://astral.sh/uv/install.sh | sh`，裝完確認 `uv --version` 跑得起來。

## 不要做的事

- 不要改 `scripts/` 裡的腳本來繞過檢查；檢查沒過就照上面處理或回報使用者。
- 不要用 `sudo`：整個安裝不需要管理者權限。出現要求 sudo 的錯誤（例如 Xcode 授權還沒同意）就請使用者自己處理。

## 出問題時

- 紀錄檔：`~/Library/Logs/SayCaret/app.log`、`~/Library/Logs/SayCaret/worker.log`。
- 選單列圖示的選單會列出缺少的檔案（「缺：…」）。
- 更新版本：在 repo 裡 `git pull` 後重跑 `scripts/setup.sh`。歷史、詞庫、快捷鍵設定不會被動到。
