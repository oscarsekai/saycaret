"""說話者時間軸（speakers 第 4 條，2026-12-04 修訂）：電腦聲音那軌整軌排出「誰在什麼時候講」。

第一版逐段算聲紋、依序併群，最大那群會一路把別人吞進來（滾雪球）；改成照 3D-Speaker 官方 diarization pipeline
的預設（第 1–3、5 步），再加拆出講得少的人（第 4 步）與收掉零碎的群（第 6 步）。規格沒寫到的細節以比較實驗的
參考實作為準（repo 外 `saycaret-notes/bench/diar-bakeoff/`：`run_fix2.py --split 0.6 --segpost` 加 `postfilter.py --min 2`）。

純運算：模型從參數進來（`segment` 一批 10 秒音訊 → 每格 powerset 對數機率；`embed` 音訊 → 正規化聲紋），
音訊是 16kHz int16（可以是 memmap，用到哪段才轉 float）。寫成 generator：每做完一小批就 yield，讓轉錄程序
回去插聽寫（T9 整理中聽寫門檻）。
"""

import mmap
from collections.abc import Callable, Generator, Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from itertools import permutations
from typing import Protocol

import numpy as np

# scipy 在用到時才載入：轉錄程序一啟動就 import 這個模組，輕量程序不該多載 scipy（lean-memory）

SR = 16000
# pyannote segmentation 3.0：10 秒一窗、每窗 589 格（每格 270 個樣本），7 類 powerset（最多 3 位、同時最多 2 位）
CHUNK = 10 * SR
CHUNK_HOP = SR
FRAME_SEC = 270 / SR
CHUNK_FRAMES = 589
POWERSET = ((), (0,), (1,), (2,), (0, 1), (0, 2), (1, 2))
_MEMBER = np.array([[k in p for k in range(3)] for p in POWERSET])
SEG_BATCH = 1  # 一次餵幾窗：8 窗一批快約 20%，但 onnxruntime 的記憶體池多長約 170MB（T9 記憶體 ≤ 320MB，DECISIONS 56、62）

# 第 4 條第 1–6 步的數值：比較實驗用的值，獨立於第 13 條校準的門檻；改任何一個，T2、T25、T34、T39、T41 都要照樣過
SPEECH_PROB = 0.5  # 第 1 步
EMB_WIN_SEC = 1.5  # 第 2 步
EMB_HOP_SEC = 0.75
SPECTRAL_MIN_WINDOWS = 40  # 第 3 步
AHC_SIM = 0.4
PRUNE_RATIO = 0.988
PRUNE_MIN_KEEP = 6
EIGEN_MAX = 16
MINOR_WINDOWS = 4
MERGE_SIM = 0.8
SPLIT_MIN_WINDOWS = 6  # 第 4 步
SPLIT_AHC_SIM = 0.5
SPLIT_MIN_SEC = 2.0
SPLIT_SIM = 0.6
TINY_SPEAKER_SEC = 2.0  # 第 6 步
KMEANS_SEED = 0  # 同一份錄音每次結果相同
KMEANS_INIT = 10
KMEANS_ITERS = 100

EMBED_PER_YIELD = 8  # 一窗聲紋約 0.01–0.02 秒
REFINE_PER_YIELD = 400
PROGRESS_STEP = 0.05  # 每處理完約 5% 的錄音長度回報一次（第 2 條）
# 進度：切分模型那一步佔時間軸的比例（1 小時的電腦那軌實測 110.7／165.1 秒，DECISIONS 43）
SEG_PART = 0.65
EMB_PART = 0.9  # 聲紋窗算到這裡；剩下的分群、拆小組、細修邊界各報一次，進度不停在同一個數字（第 2 條）
_BLOCK = 256  # 相似度矩陣分塊運算的列數
_FRAME_BLOCK = 20000  # 細修邊界逐格挑人時一次處理的格數


@dataclass(frozen=True)
class Turn:
    """時間軸上的一塊：`speaker` 是這份錄音裡的編號（0 起），跟逐字稿的「說話者 N」無關。"""
    start: float
    end: float
    speaker: int


class TimelineModels(Protocol):
    def segment(self, chunks: np.ndarray) -> np.ndarray:
        """[批次, 160000] float32 → [批次, 589, 7] 對數機率。"""

    def embed(self, audio: np.ndarray) -> np.ndarray:
        """float32 音訊 → L2 正規化的聲紋。"""


def speaker_timeline(pcm: np.ndarray, models: TimelineModels, progress: Callable[[float], None]
                     ) -> Generator[None, None, list[Turn]]:
    """整軌排說話者時間軸（第 4 條第 1–6 步）。`progress(0–1)` 每處理完約 5% 的錄音長度叫一次。

    回傳依開始時間排的 `Turn`，同一格只標一位；整軌沒抓到講話時回傳空的（呼叫端走第一版的退路）。
    模型出錯直接丟出例外，由呼叫端轉成「分說話者失敗」。
    """
    if len(pcm) == 0:
        return []
    seg = yield from _segment_track(pcm, models, lambda f: progress(SEG_PART * f))
    windows = [w for a, b in _spans(seg.speech > SPEECH_PROB) for w in _windows(a, b)]
    if not windows:
        progress(1.0)
        return []
    emb = yield from _embed_windows(pcm, windows, models, lambda f: progress(SEG_PART + (EMB_PART - SEG_PART) * f))
    cover = np.minimum(np.array([b - a for a, b in windows]), EMB_HOP_SEC)
    labels = cluster_windows(emb)
    progress(EMB_PART + (1 - EMB_PART) / 3)
    yield
    labels = split_rare(emb, cover, labels)
    progress(EMB_PART + 2 * (1 - EMB_PART) / 3)
    yield
    turns = yield from _refine(_own(windows, labels), int(labels.max()) + 1, seg)
    progress(1.0)
    return absorb_tiny_speakers(turns)


# ---- 第 1 步：哪裡有人講話（切分模型整軌每 10 秒一窗、每次往後移 1 秒）----

@dataclass
class _Segmentation:
    local: list[np.ndarray]  # 每窗每格的局部說話者 [589, 3] bool（第 5 步用）
    offsets: list[int]  # 每窗第一格的全域格號
    speech: np.ndarray  # 每格有人講的機率（蓋到這格的各窗平均）
    count: np.ndarray  # 每格估的人數（蓋到這格的各窗平均、四捨五入）


def _segment_track(pcm: np.ndarray, models: TimelineModels, progress: Callable[[float], None]
                   ) -> Generator[None, None, _Segmentation]:
    n = len(pcm)
    starts = list(range(0, max(1, n - CHUNK + CHUNK_HOP), CHUNK_HOP))
    total = int(n / SR / FRAME_SEC) + CHUNK_FRAMES + 1
    speech, people, cover = np.zeros(total), np.zeros(total), np.zeros(total)
    local: list[np.ndarray] = []
    offsets: list[int] = []
    reported = 0.0
    for i in range(0, len(starts), SEG_BATCH):
        batch = starts[i:i + SEG_BATCH]
        x = np.zeros((len(batch), CHUNK), dtype=np.float32)
        lengths = []
        for r, a in enumerate(batch):
            piece = pcm[a:a + CHUNK]
            x[r, :len(piece)] = _float(piece)
            lengths.append(len(piece))
        logp = models.segment(x)
        for r, a in enumerate(batch):
            p = np.exp(logp[r])
            act = _MEMBER[np.argmax(logp[r], axis=1)]
            f0 = int(round(a / SR / FRAME_SEC))
            valid = min(CHUNK_FRAMES, int(np.ceil(lengths[r] / SR / FRAME_SEC)))
            speech[f0:f0 + valid] += 1 - p[:valid, 0]
            people[f0:f0 + valid] += act[:valid].sum(axis=1)
            cover[f0:f0 + valid] += 1
            act[valid:] = False
            local.append(act)
            offsets.append(f0)
        done = min(1.0, (batch[-1] + CHUNK) / n)
        if done - reported >= PROGRESS_STEP or done >= 1.0:
            reported = done
            progress(done)
        yield
    cover = np.maximum(cover, 1)
    return _Segmentation(local, offsets, speech / cover, np.rint(people / cover).astype(int))


def _spans(mask: np.ndarray) -> list[tuple[float, float]]:
    """連續為真的格 → (開始秒, 結束秒)。"""
    edges = np.flatnonzero(np.diff(np.concatenate([[0], mask.astype(np.int8), [0]])))
    return [(a * FRAME_SEC, b * FRAME_SEC) for a, b in zip(edges[::2], edges[1::2])]


# ---- 第 2 步：聲紋窗 ----

def _windows(a: float, b: float) -> list[tuple[float, float]]:
    """從頭每 0.75 秒取一個 1.5 秒的窗，最後一窗截到塊尾（短於 0.75 秒的塊沒有窗，同參考實作）。"""
    out, t = [], a
    while t + EMB_WIN_SEC < b + EMB_HOP_SEC:
        out.append((t, min(t + EMB_WIN_SEC, b)))
        t += EMB_HOP_SEC
    return out


def _embed_windows(pcm: np.ndarray, windows: list[tuple[float, float]], models: TimelineModels,
                   progress: Callable[[float], None]) -> Generator[None, None, np.ndarray]:
    total = len(pcm) / SR
    out = []
    reported = 0.0
    for k, (a, b) in enumerate(windows):
        out.append(models.embed(_float(pcm[int(a * SR):int(b * SR)])))
        if (k + 1) % EMBED_PER_YIELD == 0 or k == len(windows) - 1:
            done = 1.0 if k == len(windows) - 1 else b / total
            if done - reported >= PROGRESS_STEP or done >= 1.0:
                reported = done
                progress(done)
            yield
    return np.stack(out).astype(np.float32)


# ---- 第 3 步：分群 ----

def cluster_windows(x: np.ndarray) -> np.ndarray:
    """窗數 < 40 平均連結階層分群；≥ 40 譜分群。之後 ≤ 4 窗的小群併給中心最像的大群，中心 ≥ 0.8 的兩群合併。

    回傳每窗的群編號（0 起連號）。
    """
    n = len(x)
    if n <= 1:
        return np.zeros(n, dtype=int)
    xn = _unit(x)
    lab = _first_seen(_ahc(xn, AHC_SIM)) if n < SPECTRAL_MIN_WINDOWS else _spectral(xn)
    groups = np.unique(lab)
    minor = {c for c in groups if (lab == c).sum() <= MINOR_WINDOWS}
    major = [c for c in groups if c not in minor]
    if not major:
        return np.zeros(n, dtype=int)
    centers = _unit(np.stack([x[lab == c].mean(axis=0) for c in major]))
    for i in range(n):
        if lab[i] in minor:
            lab[i] = major[int(np.argmax(centers @ xn[i]))]
    while True:
        groups = np.unique(lab)
        if len(groups) == 1:
            break
        c = _unit(np.stack([x[lab == g].mean(axis=0) for g in groups]))
        aff = np.triu(c @ c.T, 1)
        i, j = np.unravel_index(np.argmax(aff), aff.shape)
        if aff[i, j] < MERGE_SIM:
            break
        lab[lab == groups[j]] = groups[i]
    return np.unique(lab, return_inverse=True)[1]


def _spectral(xn: np.ndarray) -> np.ndarray:
    """3D-Speaker 預設的譜分群（照參考實作用稠密矩陣求特徵值；稀疏解法試過，結果會有落差，DECISIONS 56）。"""
    n = len(xn)
    with _scratch((n, n)) as a:
        labels = _spectral_in(xn, a)
        del a  # 放掉參照，離開時才關得掉 mmap
    return labels


@contextmanager
def _scratch(shape: tuple[int, int]) -> Iterator[np.ndarray]:
    """n×n 的 float32 暫存放在匿名 mmap，用完立刻還給系統。一般配置放掉後 malloc 會留著，後面拆小組的配置
    疊上去，整理時的記憶體峰值多約 20MB（T9，DECISIONS 56）。"""
    buf = mmap.mmap(-1, max(1, shape[0] * shape[1] * 4))
    try:
        yield np.frombuffer(buf, dtype=np.float32, count=shape[0] * shape[1]).reshape(shape)
    finally:
        try:
            buf.close()
        except BufferError:  # 還有 view 沒放掉（例外中途離開時）：mmap 會在最後一個 view 消失時自己關
            pass


def _spectral_in(xn: np.ndarray, a: np.ndarray) -> np.ndarray:
    """相似度矩陣只有 `a` 這一份 float32、原地改（剪枝、對稱化、拉普拉斯都分塊做，不建 n×n 的暫存）。"""
    from scipy.linalg import eigh

    n = len(xn)
    np.matmul(xn, xn.T, out=a)
    k = min(int(PRUNE_RATIO * n), n - PRUNE_MIN_KEEP)  # 每列把最不像的這麼多個設成 0
    for r in range(0, n, _BLOCK):
        rows = a[r:r + _BLOCK]
        np.put_along_axis(rows, np.argpartition(rows, k - 1, axis=1)[:, :k], 0, axis=1)
    for i in range(0, n, _BLOCK):  # 對稱化 (a + aᵀ) / 2
        for j in range(i, n, _BLOCK):
            mean = (a[i:i + _BLOCK, j:j + _BLOCK] + a[j:j + _BLOCK, i:i + _BLOCK].T) * 0.5
            a[i:i + _BLOCK, j:j + _BLOCK] = mean
            a[j:j + _BLOCK, i:i + _BLOCK] = mean.T
    np.fill_diagonal(a, 0)
    degree = np.concatenate([np.abs(a[r:r + _BLOCK]).sum(axis=1) for r in range(0, n, _BLOCK)])
    a *= -1
    a[np.diag_indices(n)] = degree  # 未正規化的拉普拉斯矩陣
    w, v = eigh(a.T, subset_by_index=[0, min(EIGEN_MAX, n) - 1], overwrite_a=True, check_finite=False)
    est = int(np.argmax(np.diff(w))) + 1
    return _kmeans(v[:, :est], est) if est > 1 else np.zeros(n, dtype=int)


def _kmeans(x: np.ndarray, k: int) -> np.ndarray:
    rng = np.random.default_rng(KMEANS_SEED)
    best: tuple[float, np.ndarray] | None = None
    for _ in range(KMEANS_INIT):
        c = x[rng.choice(len(x), k, replace=False)]
        for _ in range(KMEANS_ITERS):
            lab = np.argmin(((x[:, None, :] - c[None]) ** 2).sum(-1), axis=1)
            nc = np.stack([x[lab == j].mean(axis=0) if (lab == j).any() else c[j] for j in range(k)])
            if np.allclose(nc, c):
                break
            c = nc
        inertia = float(((x - c[lab]) ** 2).sum())
        if best is None or inertia < best[0]:
            best = (inertia, lab)
    return best[1]


def _first_seen(lab: np.ndarray) -> np.ndarray:
    """群編號改成依第一次出現的順序（同參考實作的階層分群；後面平手時取編號小的，編號會影響結果）。"""
    order: dict[int, int] = {}
    return np.array([order.setdefault(int(v), len(order)) for v in lab], dtype=int)


def _ahc(xn: np.ndarray, sim: float) -> np.ndarray:
    """平均連結階層分群，合併到兩群平均相似度 < sim 為止。編號是 scipy 的（第 4 步拆小組沿用，同參考實作）。"""
    from scipy.cluster.hierarchy import fcluster, linkage
    from scipy.spatial.distance import pdist
    if len(xn) <= 1:
        return np.zeros(len(xn), dtype=int)
    dist = pdist(xn, "cosine")
    np.maximum(dist, 0, out=dist)  # 浮點誤差的負值；原地改，不多一份 n²/2 的暫存
    z = linkage(dist, "average")
    return fcluster(z, 1 - sim, "distance") - 1


# ---- 第 4 步：拆出講得少的人 ----

def split_rare(x: np.ndarray, cover: np.ndarray, lab: np.ndarray) -> np.ndarray:
    """譜分群的特徵值看不到講得很少的人。窗數 ≥ 6 的群內部再分小組，涵蓋時間最多的小組是主人；其他小組涵蓋 ≥ 2 秒、
    而且中心跟群裡不屬於它的所有窗的中心 < 0.6，就拆成新的一群。拆完不再合併。"""
    lab = lab.copy()
    xn = _unit(x)
    nxt = int(lab.max()) + 1
    for c in range(int(lab.max()) + 1):
        idx = np.flatnonzero(lab == c)
        if len(idx) < SPLIT_MIN_WINDOWS:
            continue
        sub = _ahc(xn[idx], SPLIT_AHC_SIM)
        sizes = {g: float(cover[idx[sub == g]].sum()) for g in np.unique(sub)}
        main = max(sizes, key=sizes.get)
        for g, sec in sizes.items():
            if g == main or sec < SPLIT_MIN_SEC:
                continue
            mine, rest = idx[sub == g], idx[sub != g]
            if float(_unit(x[mine].mean(axis=0)) @ _unit(x[rest].mean(axis=0))) < SPLIT_SIM:
                lab[mine] = nxt
                nxt += 1
    return np.unique(lab, return_inverse=True)[1]


# ---- 第 5 步：細修邊界 ----

def _own(windows: list[tuple[float, float]], labels: np.ndarray) -> list[Turn]:
    """聲紋窗的標記鋪到時間上：每個窗只負責到它跟前、後窗重疊部分的中點，相鄰同一人接起來。"""
    items = sorted(zip(windows, (int(v) for v in labels)))
    out: list[Turn] = []
    for k, ((a, b), lab) in enumerate(items):
        lo = a if k == 0 or items[k - 1][0][1] <= a else (items[k - 1][0][1] + a) / 2
        hi = b if k == len(items) - 1 or items[k + 1][0][0] >= b else (b + items[k + 1][0][0]) / 2
        if out and out[-1].speaker == lab and abs(out[-1].end - lo) < 1e-6:
            out[-1] = Turn(out[-1].start, hi, lab)
        else:
            out.append(Turn(lo, hi, lab))
    return out


def _refine(owned: list[Turn], k: int, seg: _Segmentation
            ) -> Generator[None, None, list[Turn]]:
    """切分模型每窗的局部說話者用匈牙利法依重疊格數對到全域的群、逐格累加；每格依估的人數留累加值最高的幾位，
    最後只標最高的一位。切分模型認為有人講、但對不到任何群的格，沿用聲紋窗的標記。"""
    total = len(seg.count)
    by_window = np.zeros((total, k), dtype=bool)
    for t in owned:
        by_window[int(round(t.start / FRAME_SEC)):int(round(t.end / FRAME_SEC)), t.speaker] = True
    votes = np.zeros((total, k), dtype=np.float32)
    for n_done, (act, f0) in enumerate(zip(seg.local, seg.offsets), 1):
        part = by_window[f0:f0 + CHUNK_FRAMES]
        act = act[:len(part)]
        cost = act.T.astype(np.int64) @ part.astype(np.int64)  # [局部說話者, 全域群] 重疊格數
        cost = np.where(act.any(axis=0)[:, None], cost, -1).astype(float)
        for j, c in _assign(cost):
            if cost[j, c] > 0:
                votes[f0:f0 + len(part), c] += act[:, j]
        if n_done % REFINE_PER_YIELD == 0:
            yield
    top = np.full(total, -1)
    for r in range(0, total, _FRAME_BLOCK):  # 分塊挑，暫存不隨錄音長度變大（T9）
        top[r:r + _FRAME_BLOCK] = _top_speaker(votes[r:r + _FRAME_BLOCK], seg.count[r:r + _FRAME_BLOCK],
                                               by_window[r:r + _FRAME_BLOCK])
    turns = [Turn(a, b, c) for c in range(k) for a, b in _spans(top == c)]
    return sorted(turns, key=lambda t: (t.start, t.end, t.speaker))


def _top_speaker(votes: np.ndarray, count: np.ndarray, by_window: np.ndarray) -> np.ndarray:
    """每格依估的人數留累加值最高的幾位（平手取編號小的），再只標其中最高的一位；都沒有就沿用聲紋窗的標記。-1＝沒人。"""
    order = np.argsort(-votes, axis=1, kind="stable")
    rank = np.empty_like(order)
    np.put_along_axis(rank, order, np.broadcast_to(np.arange(votes.shape[1]), order.shape), axis=1)
    keep = (rank < count[:, None]) & (votes > 0)
    fallback = ~keep.any(axis=1) & by_window.any(axis=1)
    keep[fallback] = by_window[fallback]
    return np.where(keep.any(axis=1), np.argmax(np.where(keep, votes + 1e-3, -1), axis=1), -1)


def _assign(cost: np.ndarray) -> list[tuple[int, int]]:
    """匈牙利法（重疊格數總和最大的一對一配對）。局部說話者最多 3 位，直接列舉；平手時取列舉順序裡第一個，
    跟參考實作一樣（一位局部說話者同時蓋到兩群、格數一樣多的情況不少見，平手規則會改變結果）。"""
    rows, cols = cost.shape
    if cols >= rows:
        perms = _permutations(cols, rows)
        total = sum(cost[i, perms[:, i]] for i in range(rows))
        best = perms[int(np.argmax(total))]
        return [(i, int(best[i])) for i in range(rows)]
    perms = _permutations(rows, cols)
    total = sum(cost[perms[:, j], j] for j in range(cols))
    best = perms[int(np.argmax(total))]
    return [(int(best[j]), j) for j in range(cols)]


_PERMS: dict[tuple[int, int], np.ndarray] = {}  # 局部說話者對到全域群的所有排列，依 (群數, 局部數) 快取


def _permutations(n: int, r: int) -> np.ndarray:
    if (n, r) not in _PERMS:
        _PERMS[(n, r)] = np.array(list(permutations(range(n), r)), dtype=np.int64).reshape(-1, r)
    return _PERMS[(n, r)]


# ---- 第 6 步：收掉零碎的群 ----

def absorb_tiny_speakers(turns: list[Turn]) -> list[Turn]:
    """全場合計 < 2 秒的說話者，他的每一塊各自改標時間上最近的其他說話者（距離＝這塊的中點到對方各塊的最近距離，
    在對方塊裡算 0；一樣近取時間較早的那塊）。每位都 < 2 秒時不做。"""
    total: dict[int, float] = {}
    for t in turns:
        total[t.speaker] = total.get(t.speaker, 0.0) + t.end - t.start
    tiny = {s for s, sec in total.items() if sec < TINY_SPEAKER_SEC}
    keep = sorted((t for t in turns if t.speaker not in tiny), key=lambda t: (t.start, t.end, t.speaker))
    if not keep or not tiny:
        return turns
    out = list(keep)
    for t in turns:
        if t.speaker in tiny:
            mid = (t.start + t.end) / 2
            near = min(keep, key=lambda o: 0.0 if o.start <= mid <= o.end else min(abs(o.start - mid), abs(o.end - mid)))
            out.append(Turn(t.start, t.end, near.speaker))
    return sorted(out, key=lambda t: (t.start, t.end, t.speaker))


def _float(pcm: np.ndarray) -> np.ndarray:
    return pcm.astype(np.float32) / 32768 if pcm.dtype == np.int16 else pcm.astype(np.float32)


def _unit(x: np.ndarray) -> np.ndarray:
    n = np.linalg.norm(x, axis=-1, keepdims=True)
    return x / np.where(n > 0, n, 1)
