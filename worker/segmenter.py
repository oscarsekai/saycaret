"""切段：stt-bench `split_utterances` 的邊錄邊切版本（CONTRACT 決策 5）與整份檔案版（決策 8）。

純運算，不碰 I/O 與時間。音訊一塊一塊餵進來，段落一確定就吐出去，確定過的段不再重切。
即時版只留還沒定稿的那一段音訊（≤15 秒加一塊）；每 30ms 一個的能量值全留，算門檻用。
整份檔案版（`plan_groups`）只吃能量值，回傳每段的起訖格，音訊由呼叫端用 memmap 切。
"""

from collections.abc import Callable
from dataclasses import dataclass

import numpy as np

SR = 16000
WIN = int(0.03 * SR)  # 30ms 一格
HANG = int(0.2 / 0.03)  # 有聲音的格前後各保留 0.2 秒，同 stt-bench speech_spans
MIN_CORE = 5  # 扣掉前後保留後不到 150ms 的雜音不算
MIN_PAUSE = 27  # 空檔 ≥ 0.8 秒（27 格 = 0.81 秒，26 格 = 0.78 秒）
SOFT_MAX = 400  # 12 秒後遇到任何空檔就確定
HARD_MAX = 500  # 15 秒硬切
MIN_VOICED = 20  # 一段有聲音合計 < 0.6 秒就丟掉
PAD = np.zeros(int(0.2 * SR), dtype=np.float32)

# 絕對下限：用 stt-bench clips/03.wav 開頭 3 秒的安靜房間校準。那段最大 RMS 0.0027，
# 只靠相對門檻（底噪×6）會有 13 格被當成聲音；真實講話的門檻最低約 0.003–0.005。
ABS_FLOOR = 0.004


@dataclass(frozen=True)
class Segment:
    audio: np.ndarray  # 頭尾與段內停頓都換成 0.2 秒靜音，同 stt-bench
    start_sec: float  # 相對錄音開始，不含補的靜音
    end_sec: float


@dataclass(frozen=True)
class _Span:
    start: int  # 格
    end: int
    open: bool = False  # 還在講（碰到目前確定的尾端）


Group = list[_Span]


def frame_rms(samples: np.ndarray) -> np.ndarray:
    """float32 樣本（長度為 WIN 的整數倍）→ 每格的 RMS。"""
    frames = samples.reshape(-1, WIN)
    return np.sqrt((frames.astype(np.float64) ** 2).mean(axis=1))


def voice_threshold(rms: np.ndarray, abs_floor: float = ABS_FLOOR) -> float:
    """整份能量值算出的「有聲音」門檻（stt-bench speech_spans）。"""
    floor, loud = np.percentile(rms, [10, 90])
    return max(floor * 6, loud * 0.08, abs_floor)


def _mask(rms: np.ndarray, lo: int, abs_floor: float, threshold: float | None = None) -> np.ndarray:
    """第 lo 格以後每一格「自己或前後 HANG 格內有聲音」；門檻沒給就用整份能量值算。"""
    if threshold is None:
        threshold = voice_threshold(rms, abs_floor)
    voiced = (rms[lo:] > threshold).astype(np.int64)
    csum = np.concatenate([[0], np.cumsum(voiced)])
    idx = np.arange(len(voiced))
    return csum[np.minimum(idx + HANG + 1, len(voiced))] - csum[np.maximum(idx - HANG, 0)] > 0


def _spans(mask: np.ndarray, lo: int, begin: int, known: int, final: bool) -> list[_Span]:
    spans, i = [], begin
    while i < known:
        if not mask[i - lo]:
            i += 1
            continue
        j = i
        while j < known and mask[j - lo]:
            j += 1
        is_open = j >= known and not final
        if is_open or j - i - 2 * HANG >= MIN_CORE:
            spans.append(_Span(i, j, is_open))
        i = j
    return spans


def plan_groups(rms: np.ndarray, begin: int, final: bool, abs_floor: float = ABS_FLOOR,
                threshold: float | None = None) -> tuple[list[Group], Group, int]:
    """從第 begin 格起規劃段落。回傳（這次確定的群組, 還沒確定的群組, 能量值已看完的格數 known）。

    群組＝同一段裡的幾個有聲區間；有聲合計不夠長的群組由呼叫端丟掉。
    """
    n = len(rms)
    # 尾端 HANG 格要看到後面的音訊才知道是不是有聲音，還沒結束時先不算
    known = n if final else max(0, n - HANG)
    if known <= begin:
        return [], [], known
    lo = max(0, begin - HANG)
    mask = _mask(rms, lo, abs_floor, threshold)

    done: list[Group] = []
    cur: Group = []
    for span in _spans(mask, lo, begin, known, final):
        if cur and (span.start - cur[-1].end >= MIN_PAUSE or cur[-1].end - cur[0].start >= SOFT_MAX):
            done.append(cur)
            cur = []
        cur.append(span)
        while cur[-1].end - cur[0].start > HARD_MAX:
            cut = cur[0].start + HARD_MAX
            last = cur[-1]
            cur[-1] = _Span(last.start, cut)
            done.append(cur)
            cur = [_Span(cut, last.end, last.open)]
    if cur and not cur[-1].open:
        trailing = known - cur[-1].end
        if final or trailing >= MIN_PAUSE or cur[-1].end - cur[0].start >= SOFT_MAX:
            done.append(cur)
            cur = []
    return done, cur, known


def voiced_frames(group: Group) -> int:
    return sum(s.end - s.start for s in group)


def group_audio(group: Group, slice_frames: Callable[[int, int], np.ndarray]) -> np.ndarray:
    """頭尾與段內停頓換成 0.2 秒靜音。`slice_frames(a, b)` 回傳第 a 到 b 格的 float32 樣本。"""
    parts = [PAD]
    for s in group:
        parts += [slice_frames(s.start, s.end), PAD]
    return np.concatenate(parts)


def group_range_sec(group: Group) -> tuple[float, float]:
    return round(group[0].start * 0.03, 2), round(group[-1].end * 0.03, 2)


def plan_file(rms: np.ndarray, abs_floor: float = ABS_FLOOR) -> list[Group]:
    """整份錄音的能量值 → 所有段落（會後整理用，決策 8）。規則同即時版，門檻用整份算。"""
    done, _, _ = plan_groups(rms, 0, True, abs_floor)
    groups = [g for g in done if voiced_frames(g) >= MIN_VOICED]
    n = len(rms)
    # 同下面 `StreamSegmenter` 的整段退路
    if not groups and n and (rms > abs_floor).any() and n <= HARD_MAX:
        return [[_Span(0, n)]]
    return groups


def regroup(rms: np.ndarray, a: int, b: int, threshold: float) -> list[Group]:
    """第 a～b 格重新切段（驗收修正 3-B：拿掉回音格之後）。門檻用整軌算好的，格號是整軌的。"""
    done, _, _ = plan_groups(rms[a:b], 0, True, threshold=threshold)
    return [[_Span(s.start + a, s.end + a) for s in g] for g in done if voiced_frames(g) >= MIN_VOICED]


class StreamSegmenter:
    def __init__(self, abs_floor: float = ABS_FLOOR):
        self._abs_floor = abs_floor
        self._chunks: list[np.ndarray] = []  # 還沒併進 _audio 的幾塊
        self._audio = np.zeros(0, dtype=np.float32)  # 從第 _audio_start 格開始、還留著的音訊
        self._audio_start = 0
        self._tail = np.zeros(0, dtype=np.float32)  # 還湊不滿一格的樣本
        self._rms = np.zeros(1024, dtype=np.float64)  # 倍增的緩衝區，只有前 _n 個有效
        self._n = 0
        self._boundary = 0  # 還沒確定的區域從這一格開始
        self._pending: Group = []
        self._emitted = False

    @property
    def retained_samples(self) -> int:
        """目前還留在記憶體裡的音訊樣本數（不含湊不滿一格的尾巴）。"""
        return len(self._audio) + sum(len(c) for c in self._chunks)

    def feed(self, samples: np.ndarray) -> list[Segment]:
        """餵一塊 float32 音訊（-1..1），回傳這次新確定的段。"""
        self._chunks.append(samples.astype(np.float32, copy=False))
        buf = np.concatenate([self._tail, samples])
        n = len(buf) // WIN
        if n:
            self._append_rms(frame_rms(buf[: n * WIN]))
        self._tail = buf[n * WIN:]
        return self._collect(final=False)

    def finish(self) -> list[Segment]:
        """錄音結束：剩下的全部確定。"""
        return self._collect(final=True)

    def open_info(self) -> tuple[float, float] | None:
        """還沒定稿的那一段：（開始秒數, 有聲音的秒數）；沒有聲音回傳 None。不複製音訊，排程時用。"""
        if not self._pending:
            return None
        return round(self._pending[0].start * 0.03, 2), round(voiced_frames(self._pending) * 0.03, 2)

    def open_audio(self) -> tuple[np.ndarray, float, float] | None:
        """還沒定稿的那一段（灰字用）：（音訊, 開始秒數, 有聲音的秒數）；沒有聲音回傳 None。"""
        if not self._pending:
            return None
        self._flush()
        return (group_audio(self._pending, self._slice), *self.open_info())

    def _append_rms(self, new: np.ndarray) -> None:
        need = self._n + len(new)
        if need > len(self._rms):
            grown = np.zeros(max(need, 2 * len(self._rms)), dtype=np.float64)
            grown[: self._n] = self._rms[: self._n]
            self._rms = grown
        self._rms[self._n: need] = new
        self._n = need

    def _collect(self, final: bool) -> list[Segment]:
        n = self._n
        if n == 0:
            return []
        rms = self._rms[:n]
        done, pending, known = plan_groups(rms, self._boundary, final, self._abs_floor)
        out: list[Segment] = []
        for group in done:
            self._boundary = group[-1].end
            if voiced_frames(group) >= MIN_VOICED:
                self._emitted = True
                self._flush()
                start, end = group_range_sec(group)
                out.append(Segment(group_audio(group, self._slice), start, end))
        self._pending = pending
        if final:
            self._boundary = n
            # 同 stt-bench 的 `segs or [audio]`：短錄音整段都沒有夠長的段（例如沒有安靜開頭、底噪百分位數被講話墊高），
            # 只要有任何一格高過絕對下限就整段送 ASR。完全安靜時不送，T5 照樣是空字串。
            if not self._emitted and not out and (rms > self._abs_floor).any() and n <= HARD_MAX:
                self._flush()
                out.append(Segment(self._audio, 0.0, round(len(self._audio) / SR, 2)))
            self._pending = []
            return out
        # 整段退路要用到從頭開始的音訊，錄音超過 HARD_MAX 還沒定稿過就不會再用到
        if self._emitted or n > HARD_MAX:
            # 沒有未定稿的段時，已看完的區域不可能再出現段落，整個丟掉
            self._drop_before(pending[0].start if pending else max(self._boundary, known))
        return out

    def _drop_before(self, frame: int) -> None:
        """丟掉第 frame 格之前的音訊；之後不再從那之前找段落。"""
        self._boundary = max(self._boundary, frame)
        self._flush()
        cut = frame * WIN - self._audio_start * WIN
        if cut > 0:
            self._audio = self._audio[cut:].copy()  # copy 才會放掉前面的記憶體
            self._audio_start = frame

    def _slice(self, a: int, b: int) -> np.ndarray:
        return self._audio[(a - self._audio_start) * WIN: (b - self._audio_start) * WIN]

    def _flush(self) -> None:
        if self._chunks:
            self._audio = np.concatenate([self._audio, *self._chunks])
            self._chunks = []


def split_group(group: Group, cuts: list[int]) -> list[Group]:
    """在第 cuts 格（遞增）把一段切開（speakers 第 3 條：換人處切段）；跨過切點的有聲區間切成兩半。"""
    out: list[Group] = [[]]
    k = 0
    for s in group:
        a = s.start
        while k < len(cuts) and cuts[k] <= a:
            if out[-1]:
                out.append([])
            k += 1
        while k < len(cuts) and cuts[k] < s.end:
            out[-1].append(_Span(a, cuts[k]))
            out.append([])
            a = cuts[k]
            k += 1
        out[-1].append(_Span(a, s.end))
    return [g for g in out if g]
