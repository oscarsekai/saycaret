"""這個程序的記憶體計數（macOS `task_info`），給 worker.log 的延遲拆解用：慢的時候是不是在把記憶體讀回來。

- `faults`：缺頁次數（含從壓縮區解壓、從 swap 讀回、第一次碰到的零頁）。
- `pageins`：要讀磁碟的缺頁（檔案或 swap）。
- `compressed_mb`：目前在壓縮區（含已換到 swap）的量；變少＝被讀回來或釋放。
- `footprint_mb`：phys_footprint，含 MLX 的 Metal 緩衝區（`ps` 的 RSS 不含，看 RSS 會以為權重被換掉了）。
讀不到（非 macOS）時回 None，呼叫端不記這段。
"""

from __future__ import annotations

import ctypes
import sys
from dataclasses import dataclass

TASK_EVENTS_INFO = 2
TASK_VM_INFO = 22
MB = 1024 * 1024


class _Events(ctypes.Structure):
    _fields_ = [(n, ctypes.c_int32) for n in
                ("faults", "pageins", "cow_faults", "messages_sent", "messages_received", "syscalls_mach",
                 "syscalls_unix", "csw")]


class _VM(ctypes.Structure):
    _fields_ = [("virtual_size", ctypes.c_uint64), ("region_count", ctypes.c_int32), ("page_size", ctypes.c_int32)] + [
        (n, ctypes.c_uint64) for n in
        ("resident_size", "resident_size_peak", "device", "device_peak", "internal", "internal_peak", "external",
         "external_peak", "reusable", "reusable_peak", "purgeable_volatile_pmap", "purgeable_volatile_resident",
         "purgeable_volatile_virtual", "compressed", "compressed_peak", "compressed_lifetime", "phys_footprint")]


@dataclass(frozen=True)
class MemSnapshot:
    faults: int
    pageins: int
    compressed_mb: float
    footprint_mb: float

    def since(self, before: MemSnapshot) -> str:
        """`before` 到這一刻的變化，一段給 log 的中文。"""
        return (f"缺頁 +{self.faults - before.faults}（讀盤 +{self.pageins - before.pageins}）、"
                f"壓縮區 {before.compressed_mb:.0f}→{self.compressed_mb:.0f}MB、"
                f"footprint {before.footprint_mb:.0f}→{self.footprint_mb:.0f}MB")


def _load():
    if sys.platform != "darwin":
        return None
    libc = ctypes.CDLL(None)
    libc.task_info.argtypes = [ctypes.c_uint32, ctypes.c_int32, ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32)]
    return libc, ctypes.c_uint32.in_dll(libc, "mach_task_self_").value


_LIB = _load()


def _info(flavor: int, struct):
    libc, task = _LIB
    count = ctypes.c_uint32(ctypes.sizeof(struct) // 4)
    if libc.task_info(task, flavor, ctypes.byref(struct), ctypes.byref(count)) != 0:
        raise OSError(f"task_info({flavor}) 失敗")
    return struct


def snapshot() -> MemSnapshot | None:
    if _LIB is None:
        return None
    ev, vm = _info(TASK_EVENTS_INFO, _Events()), _info(TASK_VM_INFO, _VM())
    return MemSnapshot(ev.faults, ev.pageins, vm.compressed / MB, vm.phys_footprint / MB)
