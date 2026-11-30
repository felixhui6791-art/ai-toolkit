"""Read macOS per-process physical footprint without summing shared RSS pages."""
import ctypes
from functools import lru_cache


class RUsageInfoV0(ctypes.Structure):
    _fields_ = [("uuid", ctypes.c_uint8 * 16)] + [(name, ctypes.c_uint64) for name in (
        "user_time", "system_time", "pkg_idle_wkups", "interrupt_wkups", "pageins", "wired_size",
        "resident_size", "phys_footprint", "proc_start_abstime", "proc_exit_abstime")]


@lru_cache(maxsize=1)
def library():
    try:
        lib = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
        lib.proc_pid_rusage.argtypes = (ctypes.c_int, ctypes.c_int, ctypes.c_void_p)
        lib.proc_pid_rusage.restype = ctypes.c_int
        return lib
    except (OSError, AttributeError):
        return None


def physical_memory(pid):
    lib = library()
    if lib is None:
        return None
    usage = RUsageInfoV0()
    if lib.proc_pid_rusage(pid, 0, ctypes.byref(usage)) != 0 or usage.proc_exit_abstime:
        return None
    return int(usage.phys_footprint)
