"""喇叭回音去重（CONTRACT 2.6）：「我」那一軌錄到對方的聲音，整理時刪掉。

兩種判斷，符合任一就刪：文字比對（2.6），以及能量包絡跟「對方」那一軌同步（DECISIONS 主控第 4 條：
小聲的回音會被轉成跟對方原文不像的亂碼，文字比對擋不到，T14 −20dB 實測）。

純運算。`tokens` 同 stt-bench（中文一字一個、英文一詞一個，標點、空白、大小寫、簡繁都不計）。
"""

import re
from collections.abc import Callable
from dataclasses import dataclass
from functools import lru_cache

import numpy as np

WINDOW_SEC = 1.5  # 「我」的段前後各放寬這麼多秒去找對方的段（可調，T14）
MIN_TOKENS = 4  # 「我」的段少於這個 token 數不比對（太短容易誤刪）
THRESHOLD = (3, 5)  # 相似度 ≥ 0.6，用整數比較避免 0.6 的浮點誤差：5 × 編輯距離 ≤ 2 × token 數

# 包絡比對（可調，T14／T53）：「我」這段的每格 dB 跟「對方」平移後的每格 dB 相關係數 ≥ 這個值，
# 而且這段有這麼多比例的格「對方」在講，就當回音。ML2021＋stt-bench 合成資料：純回音 0.61–0.99，
# 雙方同時講（我的聲音蓋過 −10／−20dB 回音）最高 0.60。
ENV_CORR_MIN = 0.7
ENV_THEM_VOICED_MIN = 0.5
# 「對方」領先「我」−300ms～+600ms：喇叭到麥克風的延遲，加上兩軌開始錄的時間差（決策 17）
ENV_LAG_FRAMES = range(-10, 21)
_DB_FLOOR = 1e-5

# 逐格分出回音（驗收修正 3-B，2026-11-30 會議錄音實測）：喇叭回音比對方原音晚 15～16 格（約 0.45 秒）、大聲約 4dB。
# 兩軌同時有聲的格裡，「我」減「對方」的 dB 差落在中位數 ±6dB 內的比例：對準時 0.72，錯開其他格數 0.42–0.51。
# 用比例不用相關係數：雙方同時講的格會讓相關係數掉很多（合成資料 13／91 格就從 1.0 掉到 0），比例只少那幾格。
ECHO_AGREE_DB = 6.0
ECHO_AGREE_MIN = 0.6  # 最好的錯開格數也低於這個比例＝麥克風沒收到回音（戴耳機），不逐格分
ECHO_MARGIN_DB = 10.0  # 「我」比回音預估（對方 dB＋整份的回音增益）大聲超過這麼多才算本人；實測 95% 的回音格在 +9dB 內
SPLIT_MIN_FRAMES = 20  # 一段裡回音與本人各至少這麼多格（0.6 秒，同切段的 MIN_VOICED）才拆

_VARIANTS = str.maketrans({"臺": "台", "裏": "裡", "着": "著", "麪": "麵"})


@dataclass(frozen=True)
class TextSegment:
    track: str
    start_sec: float
    end_sec: float
    text: str


@lru_cache(maxsize=1)
def _s2t():
    from opencc import OpenCC
    return OpenCC("s2t")


def tokens(text: str) -> list[str]:
    norm = _s2t().convert(text).translate(_VARIANTS).lower()
    return re.findall(r"[a-z0-9]+|[㐀-鿿]", norm)


def best_substring_distance(needle: list[str], hay: list[str]) -> int:
    """needle 跟 hay 裡任何一段連續子序列的最小編輯距離（Sellers：起點不計成本）。"""
    prev = [0] * (len(hay) + 1)
    for i, x in enumerate(needle, 1):
        cur = [i]
        for j, y in enumerate(hay, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x != y)))
        prev = cur
    return min(prev)


def is_echo(me: TextSegment, them: list[TextSegment]) -> bool:
    m = tokens(me.text)
    if len(m) < MIN_TOKENS:
        return False
    lo, hi = me.start_sec - WINDOW_SEC, me.end_sec + WINDOW_SEC
    near = sorted((t for t in them if t.end_sec > lo and t.start_sec < hi), key=lambda t: t.start_sec)
    s = [tok for t in near for tok in tokens(t.text)]
    if not s:
        return False
    num, den = THRESHOLD
    return den * best_substring_distance(m, s) <= (den - num) * len(m)


def envelope_echo(me_rms: np.ndarray, them_rms: np.ndarray, a: int, b: int) -> bool:
    """「我」第 a～b 格是不是「對方」聲音的回音：對方那段大多在講，而且兩邊的能量起伏同步。"""
    from segmenter import voice_threshold

    if b - a < 5 or len(them_rms) == 0:
        return False
    if (them_rms[a:b] > voice_threshold(them_rms)).mean() < ENV_THEM_VOICED_MIN:
        return False
    x = 20 * np.log10(np.maximum(me_rms[a:b], _DB_FLOOR))
    if x.std() < 1e-6:
        return False
    for lag in ENV_LAG_FRAMES:
        if a - lag < 0 or b - lag > len(them_rms):
            continue
        y = 20 * np.log10(np.maximum(them_rms[a - lag:b - lag], _DB_FLOOR))
        if y.std() >= 1e-6 and np.corrcoef(x, y)[0, 1] >= ENV_CORR_MIN:
            return True
    return False


def _db(rms: np.ndarray) -> np.ndarray:
    return 20 * np.log10(np.maximum(rms, _DB_FLOOR))


def _delay(x: np.ndarray, lag: int, fill) -> np.ndarray:
    """out[f] = x[f - lag]，超出範圍填 fill。"""
    out = np.full_like(x, fill)
    if lag >= 0:
        out[lag:] = x[:len(x) - lag]
    else:
        out[:lag] = x[-lag:]
    return out


def echo_frames(me_rms: np.ndarray, them_rms: np.ndarray) -> np.ndarray | None:
    """「我」每一格是不是對方的喇叭回音（長度同 me_rms）。麥克風沒收到回音就回 None。

    先從整份錄音找出回音晚幾格、大聲幾 dB，再逐格看：對方那時在講，而且「我」沒有比回音預估大聲 ECHO_MARGIN_DB 以上。
    """
    from segmenter import voice_threshold

    n = min(len(me_rms), len(them_rms))
    if n == 0:
        return None
    me_on = me_rms[:n] > voice_threshold(me_rms)
    them_on = them_rms[:n] > voice_threshold(them_rms)
    x, y = _db(me_rms[:n]), _db(them_rms[:n])
    # 錯開格數挑吻合的格最多的（比例會在能量平穩的地方好幾個錯開格數並列），再看比例夠不夠
    best: tuple[int, float, int, float] | None = None  # （吻合格數, 比例, 錯開格數, 回音增益 dB）
    for lag in ENV_LAG_FRAMES:
        both = me_on & _delay(them_on, lag, False)
        if both.sum() < 2 * SPLIT_MIN_FRAMES:
            continue
        diff = x[both] - _delay(y, lag, 0.0)[both]
        gain = float(np.median(diff))
        agree = np.abs(diff - gain) < ECHO_AGREE_DB
        if best is None or agree.sum() > best[0]:
            best = (int(agree.sum()), float(agree.mean()), lag, gain)
    if best is None or best[1] < ECHO_AGREE_MIN:
        return None
    _, _, lag, gain = best
    # 錯開格數前後各放寬一格：回音延遲會隨網路緩衝稍微飄
    them_near = np.logical_or.reduce([_delay(them_on, k, False) for k in (lag - 1, lag, lag + 1)])
    them_db = np.maximum.reduce([_delay(y, k, _db(np.zeros(1))[0]) for k in (lag - 1, lag, lag + 1)])
    out = np.zeros(len(me_rms), dtype=bool)
    out[:n] = me_on & them_near & (x < them_db + gain + ECHO_MARGIN_DB)
    return out


def split_echo(groups: list, me_rms: np.ndarray, echo: np.ndarray | None) -> tuple[list, int]:
    """回音跟本人講話黏在同一段的，拿掉回音格重新切，只留本人的部分。回傳（新的段, 拆了幾段）。

    整段幾乎都是回音、或幾乎沒有回音的段不動：前者交給文字與包絡去重（算進 echo_dropped），後者原樣轉錄。
    """
    from segmenter import regroup, voice_threshold

    if echo is None:
        return groups, 0
    thr = voice_threshold(me_rms)
    own_rms = np.where(echo, 0.0, me_rms)
    out, n = [], 0
    for g in groups:
        a, b = g[0].start, g[-1].end
        voiced = me_rms[a:b] > thr
        if (voiced & echo[a:b]).sum() >= SPLIT_MIN_FRAMES and (voiced & ~echo[a:b]).sum() >= SPLIT_MIN_FRAMES:
            out += regroup(own_rms, a, b, thr)
            n += 1
        else:
            out.append(g)
    return out, n


def drop_echo(me: list[TextSegment], them: list[TextSegment],
              envelope: Callable[[TextSegment], bool] | None = None) -> tuple[list[TextSegment], int]:
    """回傳（留下的「我」的段, 刪掉幾段）。用的是還沒合併的短段（決策 8）。`envelope` 是包絡比對（沒有音檔時不給）。"""
    kept = [m for m in me if not is_echo(m, them) and not (envelope and envelope(m))]
    return kept, len(me) - len(kept)
