<p align="center"><img src="Resources/AppIcon.svg" width="128" alt="SayCaret 的圖示"></p>

# SayCaret

Mac 選單列語音輸入 app：按住快捷鍵講話，放開後把文字打進游標所在的任何 app。另有筆記功能，把會議或口述錄成逐字稿。轉錄全部在本機跑，錄音不會上傳。

語音模型是聯發科的 [Breeze-ASR-25](https://huggingface.co/MediaTek-Research/Breeze-ASR-25)（台灣華語、中英夾雜），轉成 MLX 格式在 Apple Silicon 上跑。

目前沒有打包好的安裝檔，要在自己的 Mac 上從原始碼編譯。

## 畫面

按住快捷鍵講話時，螢幕下方的膠囊顯示正在錄音；放開後文字打進游標所在的地方。

<p align="center"><img src="Resources/Screenshots/capsule.png" width="380" alt="錄音中的膠囊"></p>

主視窗留著每次聽寫的文字，可以搜尋、改正；筆記把會議錄成分說話者的逐字稿，可以摘要和提問。

<table>
  <tr>
    <td width="64%"><img src="Resources/Screenshots/dictation.png" alt="主視窗的聽寫頁"></td>
    <td width="36%"><img src="Resources/Screenshots/note.png" alt="筆記的逐字稿"></td>
  </tr>
</table>

畫面裡的內容是示範用的假資料。

## 需要的環境

- Apple Silicon 的 Mac（M 系列晶片），macOS 14.2 以上
- 完整的 Xcode，裝在 `/Applications/Xcode.app`（從 App Store 裝，裝完開一次同意授權；只裝 Command Line Tools 不行）
- [uv](https://docs.astral.sh/uv/)：`brew install uv`
- 約 5GB 磁碟空間和網路（第一次要下載約 3GB 的模型權重）

## 安裝

### 交給 AI 裝

把下面這句貼給你電腦上的 AI 程式助理（Claude Code、Codex 等能在你電腦上跑指令的）：

```text
幫我安裝 https://github.com/oscarsekai/saycaret ，照 repo 裡的 AGENTS.md 做。
```

它會檢查環境、下載模型、編譯並安裝。Xcode 要你自己先從 App Store 裝好，最後的權限也要你自己到系統設定打開。

### 自己裝

```bash
git clone https://github.com/oscarsekai/saycaret.git
cd saycaret
scripts/setup.sh
```

`scripts/setup.sh` 依序做這些事，已經有的會跳過，中途失敗可以直接重跑：

1. 檢查環境，缺什麼就列出來停下。
2. 建 Python 環境到 `~/Library/Application Support/SayCaret/venv`。
3. 從 Hugging Face 下載 Breeze-ASR-25 的原始權重（約 3GB，不用登入），轉成 MLX 並量化，放到 `~/.cache/breeze-mlx-q6`。
4. 下載標點模型（約 65MB）到 `~/.cache/punct`。
5. 下載說話者模型（約 35MB）到 `~/.cache/speaker`，讓筆記分辨不同的說話者。
6. 編譯、簽章、裝到 `/Applications/SayCaret.app` 並啟動。

最後印出「SayCaret 已安裝並啟動」就是成功。只想先看環境合不合、還缺什麼，跑 `scripts/setup.sh --check`。

跑之前要知道：

- **它會改 Fn 鍵的系統設定**：把「按下 🌐 鍵時」改成「不執行任何動作」，因為預設快捷鍵用 Fn。原本用 Fn 切輸入法或叫表情符號的人，之後可以到「系統設定 › 鍵盤」改回來，再到 SayCaret 的設定換一組快捷鍵。
- **簽章用本機自簽憑證**：第一次會在 `~/Library/Application Support/SayCaret/signing/` 建一個專用鑰匙圈。因為是在自己的 Mac 上編譯，不會被 Gatekeeper 擋。

之後更新版本：`git pull` 後再跑一次 `scripts/setup.sh`。重跑不會動到歷史、詞庫和快捷鍵設定。

## 第一次啟動

SayCaret 會要求這些權限，照畫面上的提示到「系統設定 › 隱私權與安全性」打開：

- **麥克風**：錄你說的話。
- **輔助使用**：偵測快捷鍵、把文字打進游標所在的 app。
- **系統錄音**（只有筆記會用到）：錄電腦播出的聲音，例如視訊會議裡對方的聲音。

預設快捷鍵，都可以在設定裡改：

| 動作 | 快捷鍵 |
|---|---|
| 按住講話，放開結束 | 按住 `Fn` |
| 鎖定錄音，再按一次結束 | `Fn` + `Space` |
| 開始／結束筆記 | 左 `Option` + `M` |

## 選用的功能

**筆記的摘要與問答**：呼叫你電腦上已經裝好、登入過的 AI 指令列工具（Codex、Claude Code、Antigravity），在「設定 › 模型提供者」選。沒裝的話筆記仍有逐字稿，只是沒有摘要和問答。送出去的只有逐字稿和你寫的重點文字，錄音不會離開這台電腦。

## 出問題時

- 選單列圖示的選單會列出缺少的檔案（「缺：…」）。
- 紀錄檔在 `~/Library/Logs/SayCaret/`：`app.log`、`worker.log`。

## 移除

```bash
rm -rf /Applications/SayCaret.app
rm -rf ~/Library/Application\ Support/SayCaret ~/Library/Logs/SayCaret
rm -rf ~/.cache/breeze-mlx-q6 ~/.cache/punct ~/.cache/speaker
```

第二行會連聽寫歷史、詞庫和筆記一起刪掉，要留的話先備份。

## 授權

[PolyForm Noncommercial License 1.0.0](LICENSE)：個人與非商業用途可以自由使用、修改、散布；商業使用要先取得作者同意。

另外兩樣東西有各自的授權：畫面用的 Roboto 字型是 SIL Open Font License（`Resources/Fonts/OFL.txt`）；安裝時下載的語音模型 Breeze-ASR-25 是 Apache 2.0，不包含在這個 repo 裡。
