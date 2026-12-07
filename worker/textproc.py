"""組文字與提示的純函式（CONTRACT 決策 6、2.7）。"""

import re
import unicodedata
from collections.abc import Callable

STYLE_PROMPT = "以下是台灣繁體中文的口語逐字稿，中英夾雜，英文詞保留英文原文。"
# Whisper 只保留提示的最後 n_text_ctx // 2 - 1 個 token（Breeze：448 // 2 - 1），再多就從前面被截掉，
# STYLE_PROMPT 會先不見，所以從詞庫尾端少放詞，讓整段提示完整放進去。
PROMPT_TOKEN_LIMIT = 223

_CJK = r"㐀-鿿"
_FULL_PUNCT = "，。？！、：；"


# 擋掉模型自己編出來的字（驗收修正 3-A）。
# 數值取自那場會議錄音逐段重跑的實測（mlx_whisper 預設：temperature 0 的平均 logprob < −1 或 compression_ratio > 2.4 才升溫重試）：
# 雜音或聽不清處編出來的段都升溫到 0.4～1.0、平均 logprob −0.88～−4.7；真人講的段（含「有」「好」「欸對」「然後」）
# 全部在 temperature 0 就解出來，logprob 最低 −0.997。整段不是中文的編造句 logprob −0.75～−0.91。
# 能量值、有聲比例分不開（編造句 −29dB，真人的短句也有 −31dB），`no_speech_prob` 兩邊都在 0.02～0.23。
# lean-memory 第 16 條：筆記也不再因平均 logprob 低升溫重試，③ 改成「溫度 0 解出、平均 logprob < −1.0」（就是原本會觸發升溫的
# 條件；同場會議用正式模型 q8 逐段量，溫度 0 下真人講的段最低 −0.997）或「因重複迴圈升溫重試過、< −0.8」（同原本）。
# −1.0 以 lean-memory T36 的評估為準（不過依序試 −1.1、−1.2、−0.9）；換正式模型要重量。
MADE_UP_GREEDY_LOGPROB = -1.0  # 溫度 0 解出、平均 logprob 低於這個
MADE_UP_RETRY_LOGPROB = -0.8  # 因重複迴圈升溫重試過、而且平均 logprob 低於這個
MADE_UP_ACK_MIN_LOGPROB = -1.0  # 輔助詞例外的下限（跟 MADE_UP_GREEDY_LOGPROB 無關：T36 調門檻時不跟著改）
MADE_UP_REPEAT_RATIO = 2.4  # 同 Whisper 自己判斷重複迴圈的門檻
MADE_UP_FOREIGN_LOGPROB = -0.7  # 整段沒有中文字、不超過 MADE_UP_FOREIGN_MAX_SEC 秒、平均 logprob 低於這個
MADE_UP_FOREIGN_MAX_SEC = 5.0
# 輔助詞表：只有 1～2 個這些字、logprob ≥ −1 的段不套 ③。對方軌的簡短應答（5:46、7:38 的「好」）
# 聲音短又經過會議軟體壓縮，模型在 −1 附近搖擺（同一段跑出「好」「哇」「Hello」），不能因此刪掉真人的應答。
_ACK_CHARS = set("好對有是嗯欸喔")


def made_up(seg: dict) -> bool:
    """筆記用：Whisper 的一段（transcribe 回傳的 segments 其中一個）是不是雜音或聽不清處編出來的字。聽寫不用（使用者自己按住講話）。"""
    lp = seg["avg_logprob"]
    if seg["no_speech_prob"] > 0.6 and lp < -1.0:  # Whisper 的標準幻覺判斷（同聽寫、stt-bench）
        return True
    if seg["compression_ratio"] > MADE_UP_REPEAT_RATIO:
        return True
    limit = MADE_UP_RETRY_LOGPROB if seg.get("temperature", 0.0) > 0 else MADE_UP_GREEDY_LOGPROB
    if lp < limit and not (lp >= MADE_UP_ACK_MIN_LOGPROB and _ack(seg["text"])):
        return True
    foreign = not re.search(f"[{_CJK}]", seg["text"])
    short = seg.get("end", 0.0) - seg.get("start", 0.0) <= MADE_UP_FOREIGN_MAX_SEC
    return foreign and short and lp < MADE_UP_FOREIGN_LOGPROB


def _ack(text: str) -> bool:
    chars = [c for c in text if _is_content(c)]
    return 0 < len(chars) <= 2 and all(c in _ACK_CHARS for c in chars)


def parse_vocab(text: str) -> list[str]:
    """詞庫檔內容：一行一個詞，去前後空白、略過空行、重複只留第一次。"""
    return list(dict.fromkeys(w.strip() for w in text.splitlines() if w.strip()))


def build_prompt(words: list[str], count_tokens: Callable[[str], int],
                 limit: int = PROMPT_TOKEN_LIMIT) -> tuple[str, int, bool]:
    """回傳（提示, 實際放進去的詞數, 是否少放了詞）。"""
    for n in range(len(words), -1, -1):
        prompt = STYLE_PROMPT + (" 常用詞：" + " ".join(words[:n]) if n else "")
        if n == 0 or count_tokens(prompt) <= limit:
            return prompt, n, n < len(words)
    raise AssertionError("unreachable")


def strip_asr_punct(text: str) -> str:
    """補標點前先拿掉 ASR 自己加的標點，整段重新斷句（同 stt-bench Punct）。"""
    return re.sub(r"[，。？！、,.?!]+", " ", text).strip()


def tidy(text: str) -> str:
    """補標點模型輸出 → 全形標點、中文字之間沒有空格、中英之間一個半形空格。"""
    out = text.replace(",", "，").replace("?", "？").replace("!", "！")
    out = re.sub(rf"(?<=[{_CJK}])\.", "。", out)
    out = re.sub(rf"(?<=[{_CJK}{_FULL_PUNCT}])\s+(?=[{_CJK}{_FULL_PUNCT}])", "", out)
    out = re.sub(rf"\s+(?=[{_FULL_PUNCT}])", "", out)
    out = re.sub(rf"(?<=[{_CJK}])(?=[A-Za-z0-9])|(?<=[A-Za-z0-9])(?=[{_CJK}])", " ", out)
    return re.sub(r" {2,}", " ", out).strip()


def _is_content(ch: str) -> bool:
    return not ch.isspace() and not unicodedata.category(ch).startswith("P")


def content_len(text: str) -> int:
    """去掉標點和空白後的字元數（決策 8 第 5 步用來把補好標點的文字切回原本的段）。"""
    return sum(_is_content(c) for c in text)


def split_by_content(text: str, counts: list[int]) -> list[str] | None:
    """把補好標點的 text 依各段的字元數切回去；標點和空白跟著前一段，開頭的標點歸第一段。

    字元總數對不上（補標點模型改了字）回傳 None，由呼叫端退回逐段補標點。
    """
    if not counts or any(c <= 0 for c in counts) or content_len(text) != sum(counts):
        return None
    pieces, k, seen = [""], 0, 0
    for ch in text:
        if _is_content(ch):
            if seen == counts[k]:
                k += 1
                seen = 0
                pieces.append("")
            seen += 1
        pieces[k] += ch
    return [p.strip() for p in pieces]
