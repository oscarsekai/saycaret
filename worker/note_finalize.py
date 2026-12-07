"""會後整理逐字稿（CONTRACT 決策 8、2.6）：讀兩軌音檔、重新切段、在換人處再切、逐段轉錄、去重、分說話者、
合併補標點、切回原段（speakers 第 3 條）。

寫成 generator：每做完一小件（一軌的能量值、一段 ASR、一組補標點）就 yield，讓呼叫端回去查收件匣、
插入聽寫、收到 EOF 就結束。純運算與檔案讀取，模型與時間從參數進來。
"""

import struct
from collections.abc import Callable, Generator
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from dedup import TextSegment, drop_echo, echo_frames, envelope_echo, split_echo
from segmenter import (MIN_VOICED, SR, WIN, frame_rms, group_audio, group_range_sec, plan_file, split_group,
                       voice_threshold, voiced_frames)
from speakers import (CHANGE_CONFIRM_SIM, CHANGE_MIN_SIDE_SEC, SHORT_SEC, KnownPerson, SpeakerModels,
                      SpeakerUnavailable, SpokenSegment, label_speakers)
from textproc import content_len, split_by_content
from timeline import Turn, speaker_timeline

MERGE_GAP_SEC = 2.0  # 同一軌相鄰的段間隔小於這個才合在一起補標點
MERGE_MAX_SEC = 60.0
PROGRESS_INTERVAL_SEC = 1.0
ENERGY_BLOCK_FRAMES = 3000  # 分塊算能量值（90 秒），不一次把整軌轉成 float32


@dataclass(frozen=True)
class TrackFile:
    track: str  # "me" 或 "them"
    path: str


def open_pcm(path: str) -> np.ndarray:
    """memmap 唯讀 WAV 的 int16 資料區（16kHz 單聲道）。資料長度以檔案實際大小為上限（當掉後檔頭可能還沒更新）。"""
    with open(path, "rb") as f:
        head = f.read(1 << 16)
    if head[:4] != b"RIFF" or head[8:12] != b"WAVE":
        raise ValueError(f"不是 WAV 檔：{path}")
    pos, fmt, data = 12, None, None
    while pos + 8 <= len(head):
        cid, size = head[pos: pos + 4], struct.unpack_from("<I", head, pos + 4)[0]
        if cid == b"fmt ":
            fmt = struct.unpack_from("<HHIIHH", head, pos + 8)
        elif cid == b"data":
            data = (pos + 8, size)
            break
        pos += 8 + size + (size & 1)
    if fmt is None or data is None:
        raise ValueError(f"WAV 檔頭不完整：{path}")
    tag, channels, rate, _, _, bits = fmt
    if (tag, channels, rate, bits) != (1, 1, SR, 16):
        raise ValueError(f"WAV 格式不是 16kHz 單聲道 16-bit PCM：{path}")
    offset, size = data
    available = Path(path).stat().st_size - offset
    n = (min(size, available) if 0 < size < 0xFFFFFFFF else available) // 2
    if n <= 0:
        return np.zeros(0, dtype=np.int16)
    return np.memmap(path, dtype="<i2", mode="r", offset=offset, shape=(n,))


def energy(pcm: np.ndarray) -> np.ndarray:
    """每 30ms 一格的 RMS；分塊讀，記憶體只多一塊。"""
    n = len(pcm) // WIN
    parts = []
    for a in range(0, n, ENERGY_BLOCK_FRAMES):
        b = min(n, a + ENERGY_BLOCK_FRAMES)
        parts.append(frame_rms(pcm[a * WIN: b * WIN].astype(np.float32) / 32768))
    return np.concatenate(parts) if parts else np.zeros(0)


def dictation_audio(pcm: np.ndarray) -> tuple[np.ndarray, float]:
    """一段聽寫錄音 → （有聲音的部分接起來的音訊, 有聲音的秒數），取聲紋用（speakers 第 1 條）。"""
    rms = energy(pcm)
    if len(rms) == 0:
        return np.zeros(0, dtype=np.float32), 0.0
    groups = plan_file(rms)
    if not groups:
        return np.zeros(0, dtype=np.float32), 0.0
    thr = voice_threshold(rms)
    voiced = sum(int((rms[s.start:s.end] > thr).sum()) for g in groups for s in g) * 0.03

    def cut(a: int, b: int) -> np.ndarray:
        return pcm[a * WIN: b * WIN].astype(np.float32) / 32768

    return np.concatenate([group_audio(g, cut) for g in groups]), voiced


Asr = Callable[[np.ndarray], str]


@dataclass(frozen=True)
class SpeakerInput:
    """整理時分說話者要的資料（speakers 第 7 條：app 隨整理要求送來）。`me` 只有「已學好」時才給。"""
    me: np.ndarray | None
    people: list[KnownPerson]


def finalize_note(tracks: list[TrackFile], asr: Asr, punctuate: Callable[[str], str],
                  progress: Callable[[float, float], None], now: Callable[[], float],
                  speakers: SpeakerInput | None = None,
                  speaker_models: Callable[[], SpeakerModels] | None = None,
                  ) -> Generator[None, None, dict]:
    """回傳 {"segments": [...], "echo_dropped": n, ...}（用 StopIteration.value）。

    `asr(audio)` 已含 OpenCC 與提示詞；`progress(done_sec, total_sec)` 由這裡限流成最多每秒一次。
    `speakers` 有給才分說話者（speakers 第 3、4、5 條），結果多 `speaker`（每段）、`speaker_groups`、`voiceprints`
    （跟 segments 同順序）、`speaker_error`；`speaker_models()` 載模型，載不起來或中途出錯 → 段只標「我／對方」、
    `speaker_error` 帶原因，已經在換人處切開的段保持切開（第 4 條最後一點）。
    """
    pcms = {t.track: open_pcm(t.path) for t in tracks}
    total = sum(len(p) for p in pcms.values()) / SR
    last_sent: list[float | None] = [None]

    def report(done: float) -> None:
        if last_sent[0] is None or now() - last_sent[0] >= PROGRESS_INTERVAL_SEC:
            last_sent[0] = now()
            progress(round(done, 1), round(total, 1))

    report(0.0)
    yield
    diar = _Diarizer(speakers, speaker_models)
    if speakers is not None:
        yield  # 載聲紋模型要約 2 秒：先讓聽寫插隊，不跟第一軌的能量值疊成同一步（T9 整理中聽寫門檻）
    texts: dict[str, list[TextSegment]] = {}
    rms: dict[str, np.ndarray] = {}
    frames: dict[TextSegment, tuple[int, int]] = {}  # 「我」的段在能量值裡的格數範圍，包絡比對用
    groups_of: dict[TextSegment, list] = {}
    finished_sec = 0.0
    for t in tracks:
        rms[t.track] = energy(pcms[t.track])
        yield
    # 電腦聲音那軌轉錄之前先整軌排說話者時間軸（第 4 條，2026-12-04 修訂），排的時間算進整體進度（第 2 條）
    turns = None
    timeline_ran = diar.active and "them" in pcms
    if timeline_ran:
        turns = yield from diar.timeline(pcms["them"], lambda f: report(total * TIMELINE_SHARE * f))
    lo = TIMELINE_SHARE if timeline_ran else 0.0  # 時間軸出錯也從這裡接著算，進度不倒退
    hi = SPEAKER_SHARE if speakers is not None else 1.0
    # 「我」的段裡前半是回音、後半是本人時，拿掉回音格只轉本人的部分（驗收修正 3-B）
    echo = echo_frames(rms["me"], rms["them"]) if "me" in rms and "them" in rms else None
    plans = {t.track: plan_file(rms[t.track]) for t in tracks}
    # 時間軸空白、或電腦那軌沒有任何段跟它重疊 → 電腦那軌整條照第一版（逐段找換人點、分群），不算失敗
    by_timeline = bool(turns) and any(_overlaps(group_range_sec(g), turns) for g in plans.get("them", []))
    for t in tracks:
        pcm = pcms[t.track]
        groups = plans[t.track]
        if t.track == "me":
            groups, _ = split_echo(groups, rms["me"], echo)
        texts[t.track] = []

        def cut(a: int, b: int, pcm=pcm) -> np.ndarray:
            return pcm[a * WIN: b * WIN].astype(np.float32) / 32768

        for g in groups:
            pieces = split_at_turns(g, turns) if t.track == "them" and by_timeline else diar.split(g, cut)
            for piece in pieces:
                start, end = group_range_sec(piece)
                text = asr(group_audio(piece, cut))
                if content_len(text):
                    seg = TextSegment(t.track, start, end, text)
                    texts[t.track].append(seg)
                    frames[seg] = (piece[0].start, piece[-1].end)
                    groups_of[seg] = (piece, cut)
            report(total * lo + (hi - lo) * (finished_sec + group_range_sec(g)[1]))
            yield
        finished_sec += len(pcm) / SR

    envelope = None
    if "me" in rms and "them" in rms:
        def envelope(m: TextSegment) -> bool:
            return envelope_echo(rms["me"], rms["them"], *frames[m])
    me, dropped = drop_echo(texts.get("me", []), texts.get("them", []), envelope)
    them = texts.get("them", [])

    labeled: dict[tuple[str, float, float], tuple[str, dict | None]] = {}
    groups_out = None
    if diar.active:
        spoken = me + them
        prints: list[dict | None] = []
        thresholds = {track: voice_threshold(r) for track, r in rms.items() if len(r)}
        for k, seg in enumerate(spoken):
            prints.append(diar.voiceprint(groups_of[seg], rms[seg.track], thresholds[seg.track]))
            report(total * (SPEAKER_SHARE + (1 - SPEAKER_SHARE) * (k + 1) / len(spoken)))
            # 一段聲紋最多約 0.2 秒（段 ≤ 15 秒）；每段都讓出，聽寫插隊不用等十段（T9：原本一步 2–3 秒）
            yield
        if diar.active:
            labeling = label_speakers(
                [SpokenSegment(s.track, s.start_sec, s.end_sec,
                               None if p is None else np.asarray(p["voiceprint"], dtype=np.float32))
                 for s, p in zip(spoken, prints)],
                diar.me, diar.people, turns if by_timeline else None)
            gone = {s for s, who in zip(spoken, labeling.speakers) if who is None}
            me = [s for s in me if s not in gone]
            dropped += len(gone)
            for s, who, p in zip(spoken, labeling.speakers, prints):
                if who is not None:
                    labeled[(s.track, s.start_sec, s.end_sec)] = (who, p)
            groups_out = labeling.groups

    out: list[TextSegment] = []
    for track, segs in (("me", me), ("them", them)):
        for group in _merge_groups(segs):
            out += _punctuate_group(group, punctuate)
            yield
    out.sort(key=lambda s: (s.start_sec, s.end_sec, s.track))
    result = {"segments": [{"track": s.track, "start_sec": s.start_sec, "end_sec": s.end_sec, "text": s.text}
                           for s in out],
              "echo_dropped": dropped}
    if speakers is None:
        return result
    if groups_out is not None:
        for d, s in zip(result["segments"], out):
            d["speaker"] = labeled[(s.track, s.start_sec, s.end_sec)][0]
        result["speaker_groups"] = groups_out
        result["voiceprints"] = [labeled[(s.track, s.start_sec, s.end_sec)][1] for s in out]
    result["speaker_error"] = diar.error
    return result


# 進度（第 2 條）：說話者時間軸佔前 TIMELINE_SHARE，轉錄（含切段、換人點）到 90%，每段聲紋佔後 10%。
# TIMELINE_SHARE 寫死：1 小時兩軌實測時間軸 165 秒、真 ASR 整理約 1700 秒（notetaker 評估），約 9%（DECISIONS 43）。
TIMELINE_SHARE = 0.1
SPEAKER_SHARE = 0.9
# 依時間軸切開後有聲音 < 1 秒（34 格 × 0.03 秒才 ≥ 1 秒）的小塊不單獨成段（第 4 條；2026-12-05 由 0.3 秒改：
# 短塊單獨轉錄轉不出字，整句會從逐字稿消失，DECISIONS 53、62）
TINY_PIECE_FRAMES = 34


def _overlaps(span: tuple[float, float], turns: list[Turn]) -> bool:
    return any(min(span[1], t.end) > max(span[0], t.start) for t in turns)


def split_at_turns(g: list, turns: list[Turn]) -> list[list]:
    """電腦那軌的一段在時間軸換人的地方切開（第 3、4 條）。切點取前一位講完到下一位開口的中點；
    切開後有聲音 < 1 秒的小塊併回相鄰的塊（兩邊都有時給較長的，一樣長給前面的）。"""
    a, b = group_range_sec(g)
    inside = sorted((t for t in turns if _overlaps((a, b), [t])), key=lambda t: t.start)
    cuts = sorted({int(round((p.end + q.start) / 2 / 0.03)) for p, q in zip(inside, inside[1:])
                   if p.speaker != q.speaker})
    pieces = split_group(g, [c for c in cuts if g[0].start < c < g[-1].end])
    i = 0
    while len(pieces) > 1 and i < len(pieces):
        if voiced_frames(pieces[i]) >= TINY_PIECE_FRAMES:
            i += 1
            continue
        prev = pieces[i - 1] if i > 0 else None
        nxt = pieces[i + 1] if i + 1 < len(pieces) else None
        if prev is not None and (nxt is None or _dur(prev) >= _dur(nxt)):
            pieces[i - 1] = prev + pieces.pop(i)
        else:
            pieces[i] = pieces[i] + pieces.pop(i + 1)
    return pieces


class _Diarizer:
    """整理逐字稿裡分說話者的部分。任何一步失敗就記下原因、停用，之後的段照舊（第 4 條、第 10 條）。"""

    def __init__(self, speakers: SpeakerInput | None, load: Callable[[], SpeakerModels] | None):
        self.error: str | None = None
        self.models: SpeakerModels | None = None
        self.me = speakers.me if speakers else None
        self.people = speakers.people if speakers else []
        self._cache: dict[tuple, np.ndarray] = {}
        if speakers is None:
            return
        try:
            if load is None:
                raise SpeakerUnavailable("聲紋模型檔不在")
            self.models = load()
        except Exception as e:  # noqa: BLE001 — 轉成 speaker_error，整理照常完成
            self._fail(e)

    @property
    def active(self) -> bool:
        return self.models is not None and self.error is None

    def _fail(self, e: Exception) -> None:
        if isinstance(e, SpeakerUnavailable):
            self.error = str(e)
        else:
            log_exception()
            self.error = "分說話者時出錯"
        self.models = None

    def timeline(self, pcm: np.ndarray, progress: Callable[[float], None]) -> Generator[None, None, list[Turn] | None]:
        """電腦那軌的說話者時間軸；出錯（含模型）→ 分說話者失敗，回 None（第 4 條「時間軸出錯」）。"""
        try:
            return (yield from speaker_timeline(pcm, self.models, progress))
        except Exception as e:  # noqa: BLE001 — 轉成 speaker_error，整理照常完成
            self._fail(e)
            return None

    def split(self, g: list, cut: Callable[[int, int], np.ndarray]) -> list[list]:
        """第一版的換人處切段（麥克風那軌、電腦那軌時間軸空白時的退路）：兩邊都 ≥ 1 秒而且聲紋很像的不切
        （模型把同一人的語氣變化當成換人）。"""
        if not self.active or (g[-1].end - g[0].start) * 0.03 < 2 * CHANGE_MIN_SIDE_SEC:
            return [g]
        try:
            a = g[0].start
            raw = cut(a, g[-1].end)
            cuts = sorted({a + int(round(p / 0.03)) for p in self.models.change_points(raw)})
            pieces = _absorb_short(split_group(g, [c for c in cuts if a < c < g[-1].end]))
            merged = [pieces[0]]
            for p in pieces[1:]:
                prev = merged[-1]
                if _dur(prev) >= SHORT_SEC and _dur(p) >= SHORT_SEC and \
                        float(self._embed(prev, cut) @ self._embed(p, cut)) >= CHANGE_CONFIRM_SIM:
                    merged[-1] = prev + p
                else:
                    merged.append(p)
            return merged
        except Exception as e:  # noqa: BLE001
            self._fail(e)
            return [g]

    def voiceprint(self, piece_cut: tuple, rms: np.ndarray, threshold: float) -> dict | None:
        if not self.active:
            return None
        piece, cut = piece_cut
        try:
            vp = self._embed(piece, cut)
        except Exception as e:  # noqa: BLE001
            self._fail(e)
            return None
        voiced = sum(int((rms[s.start:s.end] > threshold).sum()) for s in piece) * 0.03
        return {"voiceprint": [round(float(x), 5) for x in vp], "voiced_sec": round(voiced, 2)}

    def _embed(self, piece: list, cut: Callable[[int, int], np.ndarray]) -> np.ndarray:
        key = (id(cut), piece[0].start, piece[-1].end)
        if key not in self._cache:
            self._cache[key] = self.models.embed(group_audio(piece, cut))
        return self._cache[key]


def _dur(piece: list) -> float:
    return (piece[-1].end - piece[0].start) * 0.03


def _absorb_short(pieces: list[list]) -> list[list]:
    """切出來有聲音不到 0.6 秒的小塊併回前一塊（沒有前一塊就併給後一塊），不單獨轉錄。"""
    out: list[list] = []
    for p in pieces:
        if out and voiced_frames(p) < MIN_VOICED:
            out[-1] = out[-1] + p
        elif out and voiced_frames(out[-1]) < MIN_VOICED:
            out[-1] = out[-1] + p
        else:
            out.append(p)
    return out


def log_exception() -> None:
    import sys
    import traceback
    print(traceback.format_exc(), file=sys.stderr, flush=True)


def _merge_groups(segs: list[TextSegment]) -> list[list[TextSegment]]:
    groups: list[list[TextSegment]] = []
    for s in sorted(segs, key=lambda s: s.start_sec):
        if groups and s.start_sec - groups[-1][-1].end_sec < MERGE_GAP_SEC \
                and s.end_sec - groups[-1][0].start_sec <= MERGE_MAX_SEC:
            groups[-1].append(s)
        else:
            groups.append([s])
    return groups


def _punctuate_group(group: list[TextSegment], punctuate: Callable[[str], str]) -> list[TextSegment]:
    pieces = split_by_content(punctuate(" ".join(s.text for s in group)), [content_len(s.text) for s in group])
    if pieces is None:  # 補標點模型改了字，對不回去：退回逐段補標點
        pieces = [punctuate(s.text) for s in group]
    return [TextSegment(s.track, s.start_sec, s.end_sec, p) for s, p in zip(group, pieces) if p]
