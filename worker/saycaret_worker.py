"""SayCaret 轉錄程序：stdin／stdout 一行一個 JSON（CONTRACT 3.2、筆記 CONTRACT 3.2）。

讀 stdin 的執行緒只收訊息、記收到時間，永遠不會因為載模型或轉錄而停下；
處理執行緒載好模型（輕量模式：暖機後卸載）後送 ready，之後每一輪挑一件最優先的事做（一次只跑一次 ASR）：
聽寫 > 筆記段落定稿 > 會後整理 > 灰字 > 聽寫取聲紋（筆記 CONTRACT 決策 4；speakers 第 1 條取樣在背景做，T28）。
聽寫的 start 到 final 之間不開始新的整理、灰字與取樣；整理一次一份、其他排隊，每做完一小件就回來查收件匣。
"""

import argparse
import base64
import gc
import json
import types
import os
import queue
import sys
import threading
import time
import traceback
from collections import deque
from collections.abc import Callable, Generator
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import memstat  # noqa: E402
from memstat import MemSnapshot  # noqa: E402
from note_finalize import SpeakerInput, TrackFile, dictation_audio, finalize_note, open_pcm  # noqa: E402
from segmenter import Segment, StreamSegmenter  # noqa: E402
from speakers import (SAMPLE_MIN_VOICED_SEC, KnownPerson, MeSample, SpeakerModels, SpeakerUnavailable,  # noqa: E402
                      me_profile, mean_voiceprint, normalize)
from textproc import build_prompt, made_up, parse_vocab, strip_asr_punct, tidy  # noqa: E402

HERE = Path(__file__).resolve().parent
PUNCT_MODEL = Path.home() / ".cache/punct/sherpa-onnx-punct-ct-transformer-zh-en-vocab272727-2024-04-12-int8"
MLX_CACHE_LIMIT = 256 * 1024 * 1024  # 使用者裁決：常駐模型、暫存設上限

PARTIAL_MIN_GROWTH_SEC = 0.5  # 決策 7：未定稿那段的有聲音至少比上次多這麼多才轉灰字
PARTIAL_MIN_INTERVAL_SEC = 1.0
PARTIAL_COST_FACTOR = 1.8  # 決策 7 是 ×2；PRD T20 門檻也是 ×2，留 10% 給「到期時剛好在轉段落」的等待（DECISIONS 主控第 18 條）
LIVE_GAP_BACKLOG_SEC = 60.0  # 決策 7：待轉的定稿段超過這麼多秒，跳過最舊的
SLOW_STEP_SEC = 1.0  # 聽寫以外的步驟花這麼久以上才記進 worker.log（聽寫一律記一行；lean-memory DECISIONS 37）


def log(msg: str) -> None:
    print(msg, file=sys.stderr, flush=True)


def _ms(sec: float) -> int:
    return round(sec * 1000)


def default_model_dir() -> Path:
    """語音模型只寫在腳本旁的 asr_model.txt（lean-memory 第 7 條），app 與轉錄程序讀同一份。"""
    return Path.home() / ".cache" / (HERE / "asr_model.txt").read_text(encoding="utf-8").strip()


def stub_timing_module() -> None:
    """lean-memory 第 6 條：`mlx_whisper.transcribe` 頂端 import 的逐字時間戳模組會帶進 numba、scipy（+66MB、
    啟動多 3.5 秒），我們不開 `word_timestamps` 用不到。在 import 語音函式庫前先放替身；函式庫升版後失效由 T13 擋下。"""
    if "mlx_whisper.timing" in sys.modules:
        return
    stub = types.ModuleType("mlx_whisper.timing")

    def add_word_timestamps(*_args, **_kwargs):
        raise RuntimeError("逐字時間戳沒有載入（lean-memory 第 6 條）")

    stub.add_word_timestamps = add_word_timestamps
    sys.modules["mlx_whisper.timing"] = stub


class Protocol:
    """stdout 只放協定訊息。函式庫若 print 到 stdout 會弄壞協定，所以把 fd 1 導去 stderr，協定改走複製出來的 fd。"""

    def __init__(self):
        self._out = os.fdopen(os.dup(1), "w", encoding="utf-8", buffering=1)
        os.dup2(2, 1)
        sys.stdout = sys.stderr
        self._lock = threading.Lock()

    def send(self, msg: dict) -> None:
        with self._lock:
            self._out.write(json.dumps(msg, ensure_ascii=False) + "\n")
            self._out.flush()


class Models:
    """標點模型、tokenizer 啟動就載；語音模型由 Worker 決定何時載入、卸載（lean-memory 第 4 條）。"""

    def __init__(self, model_dir: Path):
        stub_timing_module()
        import mlx.core as mx
        import mlx_whisper
        import sherpa_onnx
        from mlx_whisper.tokenizer import get_tokenizer
        from mlx_whisper.transcribe import ModelHolder
        from opencc import OpenCC

        mx.set_cache_limit(MLX_CACHE_LIMIT)
        self._mx = mx
        self._holder = ModelHolder
        self._model_dir = model_dir
        self._transcribe = mlx_whisper.transcribe
        # 只為了數提示的 token；語言數照 mlx_whisper ModelDimensions 的算法從 config 推，不必為此多載一次模型
        n_vocab = json.loads((model_dir / "config.json").read_text())["n_vocab"]
        self._tokenizer = get_tokenizer(multilingual=n_vocab >= 51865, num_languages=n_vocab - 51765 - 1,
                                        language="zh", task="transcribe")
        self._s2tw = OpenCC("s2twp")
        cfg = sherpa_onnx.OfflinePunctuationConfig(
            model=sherpa_onnx.OfflinePunctuationModelConfig(ct_transformer=str(PUNCT_MODEL / "model.int8.onnx")))
        self._punct = sherpa_onnx.OfflinePunctuation(cfg)

    @property
    def asr_loaded(self) -> bool:
        return self._holder.model is not None

    def load_asr(self) -> None:
        # 跟 mlx_whisper.transcribe 內部取模型用同一個路徑字串與 dtype（fp16 預設），之後轉錄直接沿用不重載
        self._holder.get_model(str(self._model_dir), self._mx.float16)

    def warm_up(self) -> None:
        self.asr(np.zeros(16000, dtype=np.float32), "暖機")  # 第一次推論要編譯，先做掉

    def unload_asr(self) -> None:
        """MLX 權重卸載後記憶體會還（facts 1.3：2200→290–570MB，反覆不累積）；同程序再載入不用重新編譯。"""
        self._holder.model = None
        self._holder.model_path = None
        gc.collect()
        self._mx.clear_cache()

    def count_tokens(self, prompt: str) -> int:
        return len(self._tokenizer.encode(" " + prompt.strip()))

    def asr(self, audio: np.ndarray, prompt: str, strict: bool = False) -> str:
        """`strict`（筆記）：另外擋掉雜音編出來的字（`made_up`，驗收修正 3-A）；聽寫只用 Whisper 的標準幻覺判斷。"""
        # 不因平均 logprob 低升溫重試：含糊的短句會再解 5 次（放開後 6–26 秒），回來的是高溫抽樣、不比較準
        # （lean-memory DECISIONS 38）；筆記也一樣（第 16 條：雜音處每段可能多解 5 次，聽寫要排在後面），
        # made_up ③ 改看溫度 0 的平均 logprob。重複迴圈照預設重試；靜音由下面同一條規則擋（筆記另有 made_up）
        r = self._transcribe(audio, path_or_hf_repo=str(self._model_dir), language="zh", initial_prompt=prompt,
                             condition_on_previous_text=False, logprob_threshold=None, no_speech_threshold=None)
        # Whisper 的標準幻覺判斷：大概是靜音、而且模型自己也沒把握的段落就丟掉（同 stt-bench）
        text = "".join(s["text"] for s in r["segments"]
                       if not (made_up(s) if strict else s["no_speech_prob"] > 0.6 and s["avg_logprob"] < -1.0))
        return self._s2tw.convert(text.strip())

    def punctuate(self, text: str) -> str:
        bare = strip_asr_punct(text)
        return tidy(self._punct.add_punctuation(bare)) if bare else ""


@dataclass
class Recording:
    """一次聽寫。"""
    id: str
    vocab_path: str | None
    segmenter: StreamSegmenter = field(default_factory=StreamSegmenter)
    pending_audio: list[bytes] = field(default_factory=list)
    todo: deque = field(default_factory=deque)
    parts: list[tuple[Segment, str]] = field(default_factory=list)
    prompt: tuple[str, int, bool] | None = None
    ended_at: float | None = None  # 收到 end 的時刻（讀 stdin 的執行緒）
    end_seen_at: float | None = None  # 處理執行緒做完手上那一步、看到 end 的時刻
    mem_at_end: MemSnapshot | None = None
    asr_sec: float = 0.0  # 放開後花在 ASR 的時間


@dataclass
class NoteStream:
    """筆記的一個串流（`<note id>/me` 或 `/them`）：只出 segment／partial，不出 final。"""
    id: str
    vocab_path: str | None
    offset_sec: float
    segmenter: StreamSegmenter = field(default_factory=StreamSegmenter)
    pending_audio: list[bytes] = field(default_factory=list)
    todo: deque = field(default_factory=deque)  # (Segment, 排進來的時間)
    ending: bool = False
    partial_mark: tuple[float, float] | None = None  # 上次灰字的（那段開始秒數, 有聲音秒數）

    @property
    def note_id(self) -> str:
        return self.id.rsplit("/", 1)[0]

    def backlog_sec(self) -> float:
        return sum(s.end_sec - s.start_sec for s, _ in self.todo)


@dataclass
class FinalizeJob:
    note_id: str
    tracks: list[TrackFile]
    vocab_path: str | None
    speakers: SpeakerInput | None = None
    gen: Generator | None = None
    started_at: float = 0.0


def parse_speakers(raw: dict | None) -> SpeakerInput | None:
    """`note_finalize` 的 `speakers`（speakers 第 7 條）。沒帶就不分說話者（舊版 app）。"""
    if raw is None:
        return None
    me = raw.get("me") or None
    vec = lambda v: normalize(np.asarray(v, dtype=np.float32))  # noqa: E731
    people = [KnownPerson(p["id"], mean_voiceprint([vec(x) for x in p["samples"]]))
              for p in raw.get("people", []) if p.get("samples")]
    return SpeakerInput(vec(me["voiceprint"]) if me and me.get("learned") and me.get("voiceprint") else None, people)


class Worker:
    """`light`（輕量模式，lean-memory 第 4 條）：暖機後卸載語音模型才送 `ready`，收到需要它的工作再載入。"""

    def __init__(self, proto, models=None, clock: Callable[[], float] = time.perf_counter,
                 speaker_models: Callable[[], SpeakerModels] = SpeakerModels, light: bool = False,
                 model_dir: Path | None = None, mem: Callable[[], MemSnapshot | None] = memstat.snapshot):
        """`mem`：讀這個程序的記憶體計數，worker.log 的延遲拆解用（測試換成替身）。"""
        self.proto = proto
        self.mem = mem
        self.models = models
        self.clock = clock
        self.light = light
        self._model_dir = model_dir
        self._asr_wanted = False  # 收過需要語音模型的工作（聽寫 start、筆記 start、note_finalize）
        self._make_speaker_models = speaker_models
        self._speaker_models: SpeakerModels | None = None
        self.voice_queue: deque[tuple[str, str]] = deque()
        self.inbox: queue.Queue = queue.Queue()
        self.dictations: deque[Recording] = deque()
        self.streams: dict[str, NoteStream] = {}
        self.partials_on: set[str] = set()
        self.finalize_queue: deque[FinalizeJob] = deque()
        self.finalizing: FinalizeJob | None = None
        self._vocab_cache: dict[str, tuple[float, list[str]]] = {}
        self._prompt_cache: dict[str, tuple[list[str], tuple[str, int, bool]]] = {}
        self._partial_next_at = 0.0  # 灰字最早什麼時候可以再開始
        self._partial_last_id: str | None = None

    # ---- 收訊息 ----

    def read_stdin(self) -> None:
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            try:
                msg = json.loads(line)
            except json.JSONDecodeError:
                log(f"看不懂的訊息：{line[:200]}")
                continue
            self.inbox.put((msg, time.perf_counter()))
        self.inbox.put((None, time.perf_counter()))

    def run(self) -> None:
        threading.Thread(target=self.read_stdin, daemon=True).start()
        if self.models is None:
            self.models = Models(self._model_dir or default_model_dir())
        if not self.prepare():
            return
        while True:
            status = self.poll(0)
            if status == "eof":
                return
            if status == "idle" and not self._drain(self._partial_wait()):
                return

    def prepare(self) -> bool:
        """載入語音模型、暖機；輕量模式再卸載（lean-memory 第 4 條），然後送 `ready`。stdin 已關回傳 False（不送）。
        `ready` 的意思是「可以收工作」，取代 saycaret-mvp CONTRACT 3.2 的「模型載好」（第 5 條）；
        `asr_loaded` 說語音模型在不在，app 靠它決定載入期間不算逾時（CONTRACT 2.3）。"""
        self._load_asr("暖機" if self.light else "完整")
        self.models.warm_up()
        if self.light:
            # 暖機中途不處理訊息；卸載前先看收件匣，已經有要用語音模型的工作就留著直接用
            if not self._drain(0):
                return False
            if not self._asr_wanted:
                self.models.unload_asr()
        self.proto.send({"type": "ready", "asr_loaded": self.models.asr_loaded})
        return True

    def _load_asr(self, why: str) -> None:
        """載入失敗不接：丟出去讓程序以非 0 結束，管理者照當掉重啟（第 4 條）。"""
        t0, m0 = self.clock(), self.mem()
        self.models.load_asr()
        log(f"模型載入完成（{why}）{_ms(self.clock() - t0)}ms{self._mem_since(m0)}")

    def _mem_since(self, before: MemSnapshot | None) -> str:
        after = self.mem()
        return f"；{after.since(before)}" if before and after else ""

    def poll(self, timeout: float | None) -> str:
        """收一輪訊息再做一件事。回傳 "eof"（stdin 關了）、"worked"、"idle"（沒有事可做）。"""
        if not self._drain(timeout):
            return "eof"
        if self._asr_wanted and not self.models.asr_loaded:
            self._load_asr("需要時")  # 收音的執行緒照常收，音訊在收件匣排隊不會掉
            self.proto.send({"type": "asr_loaded"})  # app 從這刻起才算聽寫、整理逾時（CONTRACT 2.3）
        self._ingest()
        picked = self._pick()
        if picked is None:
            return "idle"
        name, work = picked
        t0, m0 = self.clock(), self.mem()
        work()
        # 擋在聽寫前面的步驟慢在哪：排隊多久看聽寫那行的「等前一件」，原因看這行（lean-memory DECISIONS 37）
        if name != "聽寫" and self.clock() - t0 >= SLOW_STEP_SEC:
            log(f"慢步驟 {name} {_ms(self.clock() - t0)}ms{self._mem_since(m0)}")
        return "worked"

    def _drain(self, timeout: float | None) -> bool:
        """處理收件匣裡的訊息（timeout 秒內等第一則，0 不等，None 一直等）；收到 EOF 回傳 False。"""
        try:
            item = self.inbox.get_nowait() if timeout == 0 else self.inbox.get(timeout=timeout)
        except queue.Empty:
            return True
        while True:
            msg, at = item
            if msg is None:
                return False
            self._apply(msg, at)
            try:
                item = self.inbox.get_nowait()
            except queue.Empty:
                return True

    def _apply(self, msg: dict, at: float) -> None:
        kind, rid = msg.get("type"), msg.get("id")
        if kind in ("start", "note_finalize"):
            self._asr_wanted = True
        if kind == "start":
            if msg.get("kind") == "note":
                self.streams[rid] = NoteStream(rid, msg.get("vocab_path"), float(msg.get("offset_sec", 0)))
            else:
                self.dictations.append(Recording(rid, msg.get("vocab_path")))
        elif kind == "partials":
            (self.partials_on.add if msg.get("on") else self.partials_on.discard)(rid)
        elif kind == "note_finalize":
            self._cancel_finalize(rid)
            tracks = [TrackFile(t["track"], t["path"]) for t in msg.get("tracks", [])]
            self.finalize_queue.append(FinalizeJob(rid, tracks, msg.get("vocab_path"), parse_speakers(msg.get("speakers"))))
        elif kind == "voice_sample":
            self.voice_queue.append((rid, msg.get("path", "")))
        elif kind == "me_profile":
            self._me_profile(rid, msg.get("samples", []))
        elif kind == "cancel":
            self._cancel(rid)
        elif kind in ("audio", "end"):
            self._apply_stream(kind, rid, msg, at)

    def _apply_stream(self, kind: str, rid: str, msg: dict, at: float) -> None:
        st = self.streams.get(rid)
        if st is not None:
            if kind == "audio":
                st.pending_audio.append(base64.b64decode(msg["pcm16"]))
            else:
                st.ending = True  # 協定沒定義筆記串流的 end；當成「剩下的都定稿」（DECISIONS-a）
            return
        rec = next((r for r in self.dictations if r.id == rid), None)
        if rec is None:
            return
        if kind == "audio":
            rec.pending_audio.append(base64.b64decode(msg["pcm16"]))
        else:
            rec.ended_at = at
            rec.end_seen_at = self.clock()
            rec.mem_at_end = self.mem()

    def _cancel(self, rid: str) -> None:
        """筆記 id：取消兩個串流與整理；串流 id：只取消那個串流；聽寫 id：照舊。"""
        self.streams.pop(rid, None)
        for sid in [s for s in self.streams if s.rsplit("/", 1)[0] == rid]:
            del self.streams[sid]
        self.partials_on.discard(rid)
        self._cancel_finalize(rid)
        self.dictations = deque(r for r in self.dictations if r.id != rid)

    def _cancel_finalize(self, note_id: str) -> None:
        self.finalize_queue = deque(j for j in self.finalize_queue if j.note_id != note_id)
        if self.finalizing is not None and self.finalizing.note_id == note_id:
            self.finalizing.gen.close()
            self.finalizing = None

    # ---- 排程 ----

    def _ingest(self) -> None:
        """筆記串流收到的音訊餵進切段器（只是運算，不佔 ASR）；待轉太多就跳過最舊的段。"""
        for st in list(self.streams.values()):
            if st.pending_audio:
                pcm = np.frombuffer(b"".join(st.pending_audio), dtype=np.int16).astype(np.float32) / 32768
                st.pending_audio.clear()
                now = self.clock()
                st.todo.extend((s, now) for s in st.segmenter.feed(pcm))
            if st.ending:
                st.todo.extend((s, self.clock()) for s in st.segmenter.finish())
                st.ending = False
                st.pending_audio.clear()
            while st.backlog_sec() > LIVE_GAP_BACKLOG_SEC:
                seg, _ = st.todo.popleft()
                self.proto.send({"type": "live_gap", "id": st.id, "start_sec": round(seg.start_sec + st.offset_sec, 2),
                                 "end_sec": round(seg.end_sec + st.offset_sec, 2)})

    def _pick(self) -> tuple[str, Callable[[], None]] | None:
        """下一步做什麼：（log 用的名字, 要做的事）。"""
        if self.dictations and self._dictation_has_work(self.dictations[0]):
            return "聽寫", lambda: self._step(self.dictations[0])
        queued = [st for st in self.streams.values() if st.todo]
        if queued:
            st = min(queued, key=lambda s: s.todo[0][1])
            return "筆記段落", lambda: self._transcribe_segment(st)
        if not self.dictations and (self.finalizing or self.finalize_queue):
            return "整理", self._finalize_step
        if not self.dictations and not self.finalize_queue and self.finalizing is None:
            st = self._partial_candidate()
            if st is not None and self.clock() >= self._partial_next_at:
                return "灰字", lambda: self._partial(st)
            if self.voice_queue:
                return "取聲紋", self._voice_sample
        return None

    def _partial_wait(self) -> float | None:
        """閒下來時最多等多久：有灰字可轉但間隔還沒到就等到那時；沒有就一直等訊息。"""
        if self.dictations or self.finalize_queue or self.finalizing or self._partial_candidate() is None:
            return None
        return max(0.0, self._partial_next_at - self.clock())

    # ---- 聽寫（一次一個，先到先做） ----

    @staticmethod
    def _dictation_has_work(rec: Recording) -> bool:
        return bool(rec.pending_audio or rec.todo or rec.ended_at is not None)

    def _step(self, rec: Recording) -> None:
        try:
            if rec.pending_audio:
                pcm = np.frombuffer(b"".join(rec.pending_audio), dtype=np.int16).astype(np.float32) / 32768
                rec.pending_audio.clear()
                rec.todo.extend(rec.segmenter.feed(pcm))
            if rec.todo:
                self._transcribe_next(rec)
                return
            if rec.ended_at is not None:
                rec.todo.extend(rec.segmenter.finish())
                while rec.todo:
                    self._transcribe_next(rec)
                self._finalize_dictation(rec)
        except Exception as e:  # 一次錄音失敗不拖垮程序：回報 error，Swift 存成失敗紀錄
            log(traceback.format_exc())
            self.proto.send({"type": "error", "id": rec.id, "message": f"{type(e).__name__}: {e}"})
            self.dictations.remove(rec)

    def _transcribe_next(self, rec: Recording) -> None:
        seg = rec.todo.popleft()
        t0 = self.clock()
        rec.parts.append((seg, self.models.asr(seg.audio, self._prompt(rec)[0])))
        if rec.ended_at is not None:
            rec.asr_sec += self.clock() - t0

    def _prompt(self, rec: Recording) -> tuple[str, int, bool]:
        if rec.prompt is None:
            rec.prompt = build_prompt(self._vocab(rec.vocab_path), self.models.count_tokens)
        return rec.prompt

    def _finalize_dictation(self, rec: Recording) -> None:
        prompt, n, truncated = self._prompt(rec)
        kept = [(s, t) for s, t in rec.parts if t]
        t0 = self.clock()
        text = self.models.punctuate(" ".join(t for _, t in kept))
        punct_sec = self.clock() - t0
        self.proto.send({
            "type": "final", "id": rec.id, "text": text,
            "segments": [{"start_sec": s.start_sec, "end_sec": s.end_sec, "text": t} for s, t in kept],
            "prompt": prompt, "vocab_word_count": n, "vocab_truncated": truncated,
            "release_latency_ms": round((time.perf_counter() - rec.ended_at) * 1000),
        })
        self.dictations.remove(rec)
        # 放開後慢在哪：排在別的步驟後面（等前一件）、自己轉、還是在把記憶體讀回來（lean-memory DECISIONS 37）
        log(f"聽寫 {rec.id}：放開到 final {_ms(self.clock() - rec.ended_at)}ms："
            f"等前一件 {_ms(rec.end_seen_at - rec.ended_at)}ms、轉錄 {_ms(rec.asr_sec)}ms、標點 {_ms(punct_sec)}ms"
            f"{self._mem_since(rec.mem_at_end)}")

    # ---- 筆記：即時逐字稿與灰字 ----

    def _transcribe_segment(self, st: NoteStream) -> None:
        seg, _ = st.todo.popleft()
        try:
            text = self.models.asr(seg.audio, self._prompt_for(st.vocab_path)[0], strict=True)
            text = self.models.punctuate(text) if text else ""
        except Exception as e:  # 一段失敗不停掉整個串流：回報 error，下一段照做
            self._stream_error(st, e)
            return
        if text:
            self.proto.send({"type": "segment", "id": st.id, "start_sec": round(seg.start_sec + st.offset_sec, 2),
                             "end_sec": round(seg.end_sec + st.offset_sec, 2), "text": text})

    def _partial_candidate(self) -> NoteStream | None:
        """灰字開著的串流裡，未定稿那段有聲音、比上次多 ≥0.5 秒的一軌；從上次轉的下一軌開始輪流。"""
        ids = sorted(self.streams)
        if self._partial_last_id in ids:
            k = ids.index(self._partial_last_id) + 1
            ids = ids[k:] + ids[:k]
        for sid in ids:
            st = self.streams[sid]
            info = st.segmenter.open_info() if st.note_id in self.partials_on else None
            if info is None:
                continue
            start, voiced = info
            last = st.partial_mark[1] if st.partial_mark and st.partial_mark[0] == start else 0.0
            if voiced - last >= PARTIAL_MIN_GROWTH_SEC:
                return st
        return None

    def _partial(self, st: NoteStream) -> None:
        audio, start, voiced = st.segmenter.open_audio()
        st.partial_mark = (start, voiced)
        self._partial_last_id = st.id
        began = self.clock()
        try:
            text = self.models.asr(audio, self._prompt_for(st.vocab_path)[0], strict=True)
        except Exception as e:
            self._stream_error(st, e)
            text = ""
        cost = self.clock() - began
        # 間隔＝max(1 秒, 這次花的時間×係數)，從這次開始算（決策 7）
        self._partial_next_at = began + max(PARTIAL_MIN_INTERVAL_SEC, PARTIAL_COST_FACTOR * cost)
        if text:
            # infer_ms：3.2 之外多帶的欄位，給模擬模式算 T20 的「單次灰字花的時間」（DECISIONS 主控第 9 條）
            self.proto.send({"type": "partial", "id": st.id, "start_sec": round(start + st.offset_sec, 2), "text": text,
                             "infer_ms": round(cost * 1000)})

    def _stream_error(self, st: NoteStream, e: Exception) -> None:
        log(traceback.format_exc())
        self.proto.send({"type": "error", "id": st.id, "message": f"{type(e).__name__}: {e}"})

    # ---- 筆記：會後整理 ----

    def _finalize_step(self) -> None:
        if self.finalizing is None:
            job = self.finalize_queue.popleft()
            job.started_at = self.clock()
            job.gen = finalize_note(
                job.tracks,
                lambda audio: self.models.asr(audio, self._prompt_for(job.vocab_path)[0], strict=True),
                self.models.punctuate,
                lambda done, total: self.proto.send({"type": "note_progress", "id": job.note_id,
                                                     "done_sec": done, "total_sec": total}),
                self.clock, job.speakers, self._speakers)
            self.finalizing = job
        job = self.finalizing
        try:
            next(job.gen)
        except StopIteration as done:
            self.finalizing = None
            self.proto.send({"type": "note_final", "id": job.note_id, **done.value,
                             "latency_ms": round((self.clock() - job.started_at) * 1000)})
        except Exception as e:  # 整理失敗：回報 error（id 是筆記 id），Swift 寫 finalize_error
            log(traceback.format_exc())
            self.finalizing = None
            self.proto.send({"type": "error", "id": job.note_id, "message": f"{type(e).__name__}: {e}"})

    # ---- 說話者（speakers 第 1 條）----

    def _speakers(self) -> SpeakerModels:
        """載過就沿用；載不起來（模型檔不在）丟 SpeakerUnavailable，下次再試（模型放回去後就成功，T32）。"""
        if self._speaker_models is None:
            self._speaker_models = self._make_speaker_models()
        return self._speaker_models

    def _voice_sample(self) -> None:
        rid, path = self.voice_queue.popleft()
        reply = {"type": "voice_sample", "id": rid}
        try:
            audio, voiced = dictation_audio(open_pcm(path))
            reply["voiced_sec"] = round(voiced, 2)
            if voiced < SAMPLE_MIN_VOICED_SEC:
                reply["skipped"] = True
            else:
                reply["voiceprint"] = [round(float(x), 5) for x in self._speakers().embed(audio)]
        except SpeakerUnavailable as e:
            reply["error"] = str(e)
        except (OSError, ValueError):
            log(traceback.format_exc())
            reply["error"] = "聽寫錄音讀不到"
        except Exception:  # noqa: BLE001 — 取樣失敗不影響聽寫，回報原因給 app 計數（第 1 條）
            log(traceback.format_exc())
            reply["error"] = "算聲紋時出錯"
        self.proto.send(reply)

    def _me_profile(self, rid: str, samples: list[dict]) -> None:
        try:
            parsed = [MeSample(normalize(np.asarray(s["voiceprint"], dtype=np.float32)), float(s["voiced_sec"]),
                               str(s.get("recorded_at", ""))) for s in samples]
            self.proto.send({"type": "me_profile", "id": rid, **me_profile(parsed)})
        except Exception as e:  # noqa: BLE001
            log(traceback.format_exc())
            self.proto.send({"type": "error", "id": rid, "message": f"{type(e).__name__}: {e}"})

    # ---- 詞庫 ----

    def _prompt_for(self, path: str | None) -> tuple[str, int, bool]:
        """筆記用：詞庫檔變了下一次就用新詞（2.7）；沒變沿用算好的提示。"""
        words = self._vocab(path)
        cached = self._prompt_cache.get(path or "")
        if cached is None or cached[0] is not words:
            cached = (words, build_prompt(words, self.models.count_tokens))
            self._prompt_cache[path or ""] = cached
        return cached[1]

    def _vocab(self, path: str | None) -> list[str]:
        if not path:
            return _NO_WORDS
        try:
            mtime = os.stat(path).st_mtime
            cached = self._vocab_cache.get(path)
            if cached is None or cached[0] != mtime:  # 修改時間變了才重讀，下一次轉錄就用新詞（2.7）
                cached = (mtime, parse_vocab(Path(path).read_text(encoding="utf-8")))
                self._vocab_cache[path] = cached
            return cached[1]
        except FileNotFoundError:
            return _NO_WORDS  # 檔案不存在當成空詞庫（CONTRACT 3 詞庫檔）


_NO_WORDS: list[str] = []


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--light", action="store_true", help="輕量模式：暖機後卸載語音模型才送 ready（只有閒置重開用）")
    ap.add_argument("--model-dir", type=Path, help="覆寫語音模型資料夾（只給評估用）")
    args = ap.parse_args()
    proto = Protocol()
    try:
        Worker(proto, light=args.light, model_dir=args.model_dir).run()
    except Exception:
        log(traceback.format_exc())
        sys.exit(1)


if __name__ == "__main__":
    main()
