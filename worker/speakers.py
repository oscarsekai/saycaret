"""說話者（speakers PRD）：聲紋、分群、「我」的聲紋與學習狀態、整理逐字稿時誰講了哪一段。

聲紋計算全部在轉錄程序做（第 7 條「誰算」）。除了 `SpeakerModels`（包 sherpa-onnx 與 onnxruntime 的模型），
這裡都是純運算：聲紋從參數進來，不碰檔案與時間。聲紋一律是 L2 正規化的向量，相似度是內積（cos）。
"""

import math
from collections.abc import Sequence
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

from timeline import Turn

SPEAKER_DIR = Path.home() / ".cache/speaker"
SEGMENTATION_MODEL = SPEAKER_DIR / "sherpa-onnx-pyannote-segmentation-3-0/model.onnx"
EMBEDDING_MODEL = SPEAKER_DIR / "3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx"
SR = 16000
THREADS = 2  # 整理逐字稿時跟 ASR 輪流跑，不搶滿 CPU（T9 整理中聽寫門檻）

# ---- 規格數字（PRD 第 1、3、4 條）----
SAMPLE_MIN_VOICED_SEC = 1.0  # 聽寫小於 1 秒有聲音不取樣
ME_LEARNED_SEC = 60.0
ME_LEARNED_SHARE = 0.6
ME_SAMPLE_LIMIT = 200
PERSON_SAMPLE_LIMIT = 50
SHORT_SEC = 1.0  # 電腦那軌短於這個的段不單獨成群、不當樣本
ROOM_MIN_SEC = 1.5  # 麥克風那軌短於這個的段不判成別人

# ---- 相似度門檻（第 13 條：用公開資料校準，數值與依據寫在 DECISIONS）----
ME_CLUSTER_SIM = 0.5  # 「我」的樣本集分群（T10–T12）
NOTE_CLUSTER_SIM = 0.6  # 筆記內分群（T2、T5）
# 「是我」門檻以上與兩個門檻之間都標「我」，結果只看「不是我」門檻（DECISIONS）
NOT_ME_SIM = 0.6  # < 這個（且段長 ≥ 1.5 秒）才算明顯不是我（T3、T4、T5）
ECHO_SIM = 0.6  # 明顯不是我的段跟電腦那軌某群這麼像 → 漏網的回音（T30；以 T5 優先）
RECOGNIZE_SIM = 0.7  # 群跟記住的人這麼像 → 標他的名字（T18）
CHANGE_CONFIRM_SIM = 0.6  # 換人點兩邊都 ≥ 1 秒時，聲紋這麼像就當成同一人、不切

# pyannote segmentation-3.0：10 秒一窗，每窗 589 格，7 類 powerset（最多 3 位、同時最多 2 位）
SEG_WINDOW = 10 * SR
SEG_STEP = 5 * SR
SEG_FRAMES = 589
_POWERSET = [(), (0,), (1,), (2,), (0, 1), (0, 2), (1, 2)]
CHANGE_MIN_SIDE_SEC = 0.5  # 換人點兩邊各至少有這麼久是同一位單獨在講才算
CHANGE_MERGE_SEC = 0.5  # 重疊的兩窗找到的換人點相距這麼近當成同一個


class SpeakerUnavailable(Exception):
    """聲紋相關的模型用不了；`str(e)` 是給使用者看的固定中文原因。"""


class SpeakerModels:
    """說話者切分（換人點）與中文聲紋模型。模型檔不在時建構就丟 `SpeakerUnavailable`，呼叫端下次再試（T32）。"""

    def __init__(self, segmentation: Path = SEGMENTATION_MODEL, embedding: Path = EMBEDDING_MODEL,
                 threads: int = THREADS):
        if not segmentation.is_file() or not embedding.is_file():
            raise SpeakerUnavailable("聲紋模型檔不在")
        import onnxruntime as ort
        import sherpa_onnx

        opts = ort.SessionOptions()
        opts.intra_op_num_threads = threads
        opts.log_severity_level = 3
        self._seg = ort.InferenceSession(str(segmentation), opts, providers=["CPUExecutionProvider"])
        self._seg_input = self._seg.get_inputs()[0].name
        cfg = sherpa_onnx.SpeakerEmbeddingExtractorConfig(model=str(embedding), num_threads=threads)
        if not cfg.validate():
            raise SpeakerUnavailable("聲紋模型檔讀不了")
        self._emb = sherpa_onnx.SpeakerEmbeddingExtractor(cfg)

    def embed(self, audio: np.ndarray) -> np.ndarray:
        s = self._emb.create_stream()
        s.accept_waveform(SR, np.ascontiguousarray(audio, dtype=np.float32))
        s.input_finished()
        return normalize(np.array(self._emb.compute(s), dtype=np.float32))

    def segment(self, chunks: np.ndarray) -> np.ndarray:
        """說話者切分模型：[批次, 160000] 的 10 秒音訊 → [批次, 589, 7] 每格 powerset 對數機率（說話者時間軸用）。"""
        return self._seg.run(None, {self._seg_input: np.ascontiguousarray(chunks[:, None, :], dtype=np.float32)})[0]

    def change_points(self, audio: np.ndarray) -> list[float]:
        """一段音訊裡換人的時間點（秒，相對開頭）。10 秒一窗、每 5 秒一窗，窗裡的說話者編號各自獨立。"""
        n = len(audio)
        points: list[float] = []
        starts = list(range(0, max(1, n - SEG_WINDOW + SEG_STEP), SEG_STEP)) if n > SEG_WINDOW else [0]
        for a in starts:
            chunk = np.zeros(SEG_WINDOW, dtype=np.float32)
            piece = audio[a:a + SEG_WINDOW]
            chunk[:len(piece)] = piece
            logits = self._seg.run(None, {self._seg_input: chunk[None, None, :]})[0][0]
            frame_sec = SEG_WINDOW / SR / logits.shape[0]
            valid = int(math.ceil(len(piece) / SR / frame_sec))
            for t in window_changes(logits.argmax(axis=1)[:valid], frame_sec):
                points.append(a / SR + t)
        return merge_close(sorted(points), CHANGE_MERGE_SEC)


def window_changes(classes: np.ndarray, frame_sec: float) -> list[float]:
    """一窗裡每格的 powerset 類別 → 換人點：前後兩位單獨講話的區間各 ≥ 0.5 秒、而且是不同人，換人點取中間空檔的中點。"""
    runs: list[tuple[int, int, int]] = []  # (說話者, 開始格, 結束格)，只看單獨一人在講的格
    for i, c in enumerate(classes):
        who = _POWERSET[int(c)]
        if len(who) != 1:
            continue
        if runs and runs[-1][0] == who[0] and runs[-1][2] == i:
            runs[-1] = (who[0], runs[-1][1], i + 1)
        else:
            runs.append((who[0], i, i + 1))
    # 同一人中間被空檔或重疊隔開的接回去，短的雜訊區間丟掉
    min_frames = CHANGE_MIN_SIDE_SEC / frame_sec
    merged: list[list[int]] = []
    for who, a, b in runs:
        if merged and merged[-1][0] == who:
            merged[-1][2] = b
            merged[-1][3] += b - a
        else:
            merged.append([who, a, b, b - a])
    kept = [m for m in merged if m[3] >= min_frames]
    out = []
    for prev, nxt in zip(kept, kept[1:]):
        if prev[0] != nxt[0]:
            out.append((prev[2] + nxt[1]) / 2 * frame_sec)
    return out


def merge_close(points: list[float], gap: float) -> list[float]:
    out: list[float] = []
    for p in points:
        if out and p - out[-1] < gap:
            out[-1] = (out[-1] + p) / 2
        else:
            out.append(p)
    return out


def normalize(v: np.ndarray) -> np.ndarray:
    n = float(np.linalg.norm(v))
    return (v / n).astype(np.float32) if n > 0 else v.astype(np.float32)


def mean_voiceprint(vectors: Sequence[np.ndarray], weights: Sequence[float] | None = None) -> np.ndarray:
    m = np.asarray(vectors, dtype=np.float64)
    w = np.ones(len(m)) if weights is None else np.asarray(weights, dtype=np.float64)
    return normalize((m * w[:, None]).sum(axis=0))


def cluster(vectors: Sequence[np.ndarray], weights: Sequence[float], threshold: float) -> list[int]:
    """凝聚式分群：每次合併群中心最像的兩群，直到最像的也 < threshold。群中心＝依權重（秒數）加總後正規化。

    回傳每個向量的群編號（0 起，依該群第一個向量出現的順序編）。說話者數量自動決定（第 4 條）。
    """
    n = len(vectors)
    if n == 0:
        return []
    sums = np.asarray(vectors, dtype=np.float64) * np.asarray(weights, dtype=np.float64)[:, None]
    alive = np.ones(n, dtype=bool)
    owner = list(range(n))

    def unit(rows: np.ndarray) -> np.ndarray:
        norms = np.linalg.norm(rows, axis=-1, keepdims=True)
        return rows / np.where(norms > 0, norms, 1)

    centers = unit(sums)
    sim = centers @ centers.T
    np.fill_diagonal(sim, -np.inf)
    while alive.sum() > 1:
        flat = int(np.argmax(sim))
        i, j = divmod(flat, n)
        if sim[i, j] < threshold:
            break
        i, j = min(i, j), max(i, j)
        sums[i] += sums[j]
        alive[j] = False
        sim[j, :] = -np.inf
        sim[:, j] = -np.inf
        owner = [i if o == j else o for o in owner]
        c = unit(sums[i])
        row = centers @ c
        centers[i] = c
        row[~alive] = -np.inf
        row[i] = -np.inf
        sim[i, :] = row
        sim[:, i] = row
    order: dict[int, int] = {}
    return [order.setdefault(o, len(order)) for o in owner]


# ---- 「我」的聲紋（第 1 條）----

@dataclass(frozen=True)
class MeSample:
    voiceprint: np.ndarray
    voiced_sec: float
    recorded_at: str  # ISO8601；只用來比新舊（同一時區格式時字串比較即可，app 一律送 UTC）


def me_profile(samples: Sequence[MeSample]) -> dict:
    """樣本集分群，取有聲音秒數最多的那群（一樣多取最新樣本所在的那群）的平均當「我」的聲紋。

    回傳 {"voiceprint": list|None, "state": learning|ambiguous|learned, "largest_sec", "total_sec", "largest_count"}。
    第四種狀態（學不起來）由 app 數失敗次數決定，不在這裡。
    """
    total = float(sum(s.voiced_sec for s in samples))
    if not samples:
        return {"voiceprint": None, "state": "learning", "largest_sec": 0.0, "total_sec": 0.0, "largest_count": 0}
    labels = cluster([s.voiceprint for s in samples], [s.voiced_sec for s in samples], ME_CLUSTER_SIM)
    groups: dict[int, list[MeSample]] = {}
    for lab, s in zip(labels, samples):
        groups.setdefault(lab, []).append(s)
    best = max(groups.values(), key=lambda g: (round(sum(s.voiced_sec for s in g), 6), max(s.recorded_at for s in g)))
    largest = float(sum(s.voiced_sec for s in best))
    if largest < ME_LEARNED_SEC:
        state = "learning"
    elif largest < ME_LEARNED_SHARE * total:
        state = "ambiguous"
    else:
        state = "learned"
    vp = mean_voiceprint([s.voiceprint for s in best], [s.voiced_sec for s in best])
    return {"voiceprint": [round(float(x), 5) for x in vp], "state": state, "largest_sec": round(largest, 2),
            "total_sec": round(total, 2), "largest_count": len(best)}


# ---- 整理逐字稿時誰講了哪一段（第 3、4、5 條）----

@dataclass
class SpokenSegment:
    track: str  # "me" 或 "them"
    start_sec: float
    end_sec: float
    voiceprint: np.ndarray | None

    @property
    def duration(self) -> float:
        return self.end_sec - self.start_sec


@dataclass(frozen=True)
class KnownPerson:
    id: str
    voiceprint: np.ndarray  # 他的樣本平均（`mean_voiceprint`）


@dataclass
class Labeling:
    """`speakers[i]`：第 i 段的代號（"me"、"s1"…），被當成漏網回音刪掉的是 None。"""
    speakers: list[str | None]
    groups: list[dict] = field(default_factory=list)  # [{"id": "s1", "person_id": str|None}]，依第一次開口排

    @property
    def echo_dropped(self) -> int:
        return sum(1 for s in self.speakers if s is None)


def label_speakers(segs: Sequence[SpokenSegment], me: np.ndarray | None, people: Sequence[KnownPerson],
                   timeline: Sequence[Turn] | None = None) -> Labeling:
    """`me` 是「已學好」的「我」的聲紋；不是已學好就傳 None（第 3 條最後一點：麥克風那軌全標「我」）。

    `timeline` 是電腦聲音那軌的說話者時間軸（第 4 條）；None 或空的、或電腦那軌沒有任何段跟它重疊時，電腦那軌照第一版分群。
    """
    out: list[str | None] = ["me"] * len(segs)
    clusters: list[list[int]] = []  # 每群的段索引
    them = [i for i, s in enumerate(segs) if s.track == "them"]
    has_them_track = any(s.track == "them" for s in segs)
    them_groups = _label_by_timeline(segs, them, timeline) if timeline else None
    if them_groups is None:
        them_groups = _cluster_track(segs, them)
    clusters += them_groups
    them_centers = [c for c in (group_voiceprint(segs, g) for g in them_groups) if c is not None]

    room: list[int] = []
    if me is not None:
        for i, s in enumerate(segs):
            if s.track != "me" or s.voiceprint is None:
                continue
            if float(s.voiceprint @ me) >= NOT_ME_SIM or s.duration < ROOM_MIN_SEC:
                continue  # ≥「是我」門檻、介於兩個門檻之間、或太短 → 都標「我」
            if has_them_track and them_centers and max(float(s.voiceprint @ c) for c in them_centers) >= ECHO_SIM:
                out[i] = None  # 漏網的喇叭回音
            else:
                room.append(i)
    clusters += [[room[k] for k in grp] for grp in _groups(cluster([segs[i].voiceprint for i in room],
                                                                     [segs[i].duration for i in room],
                                                                     NOTE_CLUSTER_SIM))] if room else []

    clusters.sort(key=lambda g: min(segs[i].start_sec for i in g))
    persons = recognize([group_voiceprint(segs, g) for g in clusters], people)
    groups = []
    for k, g in enumerate(clusters):
        code = f"s{k + 1}"
        for i in g:
            out[i] = code
        groups.append({"id": code, "person_id": persons[k]})
    return Labeling(out, groups)


def group_voiceprint(segs: Sequence[SpokenSegment], idx: list[int]) -> np.ndarray | None:
    """一位說話者的聲紋平均（第 4 條，回音比對與認出用）：他不短於 1 秒的段每段等權平均；全都短於 1 秒時才用短段。"""
    have = [i for i in idx if segs[i].voiceprint is not None]
    long = [i for i in have if segs[i].duration >= SHORT_SEC]
    use = long or have
    if not use:
        return None
    return mean_voiceprint([segs[i].voiceprint for i in use])


def recognize(centers: Sequence[np.ndarray | None], people: Sequence[KnownPerson]) -> list[str | None]:
    """群→記住的人：所有達門檻的配對依相似度由高到低決定，群和人都還沒配過才配（第 5 條）。"""
    pairs = sorted(((float(c @ p.voiceprint), k, p.id) for k, c in enumerate(centers) if c is not None
                    for p in people),
                   key=lambda x: -x[0])
    out: list[str | None] = [None] * len(centers)
    used: set[str] = set()
    for sim, k, pid in pairs:
        if sim < RECOGNIZE_SIM:
            break
        if out[k] is None and pid not in used:
            out[k] = pid
            used.add(pid)
    return out


def _label_by_timeline(segs: Sequence[SpokenSegment], idx: list[int], timeline: Sequence[Turn]
                       ) -> list[list[int]] | None:
    """電腦那軌照時間軸標（第 4 條「轉錄的段怎麼標」）。沒有任何段跟時間軸重疊時回 None（走第一版）。

    跟時間軸有重疊的段，不論長短都標重疊最多的那位（一樣多取段開頭那位）；完全沒重疊的段，往前、往後各找最近一段
    有重疊的段，併給這兩位裡跟這段聲紋比較像的那位（拿段對段的聲紋比）。時間軸上有、但沒有任何段標給他的人不出現。
    """
    order = sorted(idx, key=lambda i: (segs[i].start_sec, segs[i].end_sec))
    owner = {i: who for i in order if (who := _most_overlap(segs[i], timeline)) is not None}
    if not owner:
        return None
    covered = [i for i in order if i in owner]
    label = dict(owner)
    for i in order:
        if i in owner:
            continue
        before = next((j for j in reversed(covered) if segs[j].start_sec < segs[i].start_sec), None)
        after = next((j for j in covered if segs[j].start_sec >= segs[i].start_sec), None)
        label[i] = owner[_more_similar(segs, i, before, after)]
    members: dict[int, list[int]] = {}
    for i in order:
        members.setdefault(label[i], []).append(i)
    return list(members.values())


def _most_overlap(seg: SpokenSegment, timeline: Sequence[Turn]) -> int | None:
    """跟這段時間重疊最多的那位；一樣多取在段裡最早開口的那位（段開頭那位）。沒重疊回 None。"""
    overlap: dict[int, float] = {}
    first: dict[int, float] = {}
    for t in timeline:
        ov = min(seg.end_sec, t.end) - max(seg.start_sec, t.start)
        if ov > 0:
            overlap[t.speaker] = overlap.get(t.speaker, 0.0) + ov
            first[t.speaker] = min(first.get(t.speaker, np.inf), max(seg.start_sec, t.start))
    if not overlap:
        return None
    return min(overlap, key=lambda s: (-round(overlap[s], 6), first[s]))


def _more_similar(segs: Sequence[SpokenSegment], i: int, before: int | None, after: int | None) -> int:
    """前後兩段裡聲紋跟第 i 段比較像的那段（一樣像、或比不了時取前面那段；只有一邊有就是那段）。"""
    choices = [j for j in (before, after) if j is not None]
    vp = segs[i].voiceprint
    if len(choices) == 1 or vp is None:
        return choices[0]
    sims = [float(vp @ segs[j].voiceprint) if segs[j].voiceprint is not None else -np.inf for j in choices]
    return choices[1] if sims[1] > sims[0] else choices[0]


def _cluster_track(segs: Sequence[SpokenSegment], idx: list[int]) -> list[list[int]]:
    """第一版（時間軸空白時的退路，第 4 條）：≥ 1 秒的段分群；短段併給前後最近的長段裡聲紋比較像的那位；整軌都短就合成一位。"""
    if not idx:
        return []
    order = sorted(idx, key=lambda i: segs[i].start_sec)
    long = [i for i in order if segs[i].duration >= SHORT_SEC and segs[i].voiceprint is not None]
    if not long:
        return [order]
    labels = cluster([segs[i].voiceprint for i in long], [segs[i].duration for i in long], NOTE_CLUSTER_SIM)
    owner = dict(zip(long, labels))
    groups = _groups(labels)
    members = [[long[k] for k in g] for g in groups]
    centers = [_weighted_center(segs, m) for m in members]
    pos = {i: p for p, i in enumerate(order)}
    for i in order:
        if i in owner:
            continue
        before = next((owner[j] for j in reversed(order[:pos[i]]) if j in owner), None)
        after = next((owner[j] for j in order[pos[i] + 1:] if j in owner), None)
        choices = [c for c in (before, after) if c is not None]
        if len(set(choices)) == 2 and segs[i].voiceprint is not None:
            pick = max(choices, key=lambda c: float(segs[i].voiceprint @ centers[c]))
        else:
            pick = choices[0]
        members[pick].append(i)
    return members


def _groups(labels: list[int]) -> list[list[int]]:
    out: dict[int, list[int]] = {}
    for k, lab in enumerate(labels):
        out.setdefault(lab, []).append(k)
    return list(out.values())


def _weighted_center(segs: Sequence[SpokenSegment], idx: list[int]) -> np.ndarray | None:
    """第一版的群中心（依段長加權）：只用在第一版退路裡短段併給哪位。"""
    have = [i for i in idx if segs[i].voiceprint is not None]
    if not have:
        return None
    return mean_voiceprint([segs[i].voiceprint for i in have], [segs[i].duration for i in have])
