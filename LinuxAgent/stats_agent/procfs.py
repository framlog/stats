"""Deep Linux kernel and hardware readers (/proc, /sys, statvfs, NVML/DRM GPU).

Design notes (APOSD):
- Hides all Linux procfs/sysfs file formats, edge cases, and vendor quirks
  behind small, immutable slotted dataclasses.
- Defines errors out of existence: vanishing PIDs, missing hwmon labels,
  absent GPUs, or restricted sysfs files return safe empty/None values instead
  of throwing exceptions into the sampling loop.
- Accepts injectable proc/sys/etc roots so every parser can be deterministically
  unit-tested without touching host state.
"""

from __future__ import annotations

import ctypes
import fcntl
import os
import platform
import re
import shutil
import socket
import struct
import subprocess
import threading
from dataclasses import dataclass
from pathlib import Path


# Filesystems that represent kernel virtual state or container layers rather than real storage.
IGNORED_FILESYSTEMS = frozenset({
    "autofs",
    "binfmt_misc",
    "bpf",
    "cgroup",
    "cgroup2",
    "configfs",
    "debugfs",
    "devpts",
    "devtmpfs",
    "efivarfs",
    "fuse.gvfsd-fuse",
    "fuse.lxcfs",
    "fuse.portal",
    "fusectl",
    "hugetlbfs",
    "mqueue",
    "nsfs",
    "overlay",
    "proc",
    "pstore",
    "ramfs",
    "rpc_pipefs",
    "securityfs",
    "selinuxfs",
    "squashfs",
    "sysfs",
    "tmpfs",
    "tracefs",
})

NETWORK_FILESYSTEMS = frozenset({
    "ceph",
    "cifs",
    "fuse.sshfs",
    "glusterfs",
    "lustre",
    "nfs",
    "nfs4",
    "smb3",
    "sshfs",
})

VIRTUAL_NET_PREFIXES = (
    "lo",
    "veth",
    "docker",
    "br-",
    "virbr",
    "cni",
    "flannel",
    "cali",
    "kube-ipvs",
)

CPU_SENSOR_DRIVERS = frozenset({
    "coretemp",
    "k10temp",
    "zenpower",
    "cpu_thermal",
    "x86_pkg_temp",
})

SIOCGIFADDR = 0x8915
SECTOR_SIZE_BYTES = 512

_OCTAL_ESCAPE_RE = re.compile(r"\\([0-7]{3})")
_CLOCK_TICKS = os.sysconf("SC_CLK_TCK") if hasattr(os, "sysconf") else 100
_PAGE_SIZE = os.sysconf("SC_PAGE_SIZE") if hasattr(os, "sysconf") else 4096


@dataclass(frozen=True, slots=True)
class CpuTicks:
    user: int
    nice: int
    system: int
    idle: int
    iowait: int
    irq: int
    softirq: int
    steal: int

    @property
    def total(self) -> int:
        return (
            self.user
            + self.nice
            + self.system
            + self.idle
            + self.iowait
            + self.irq
            + self.softirq
            + self.steal
        )

    @property
    def active(self) -> int:
        return self.total - self.idle - self.iowait


@dataclass(frozen=True, slots=True)
class CpuStatSample:
    aggregate: CpuTicks
    per_core: list[CpuTicks]


@dataclass(frozen=True, slots=True)
class LoadAverage:
    load1: float
    load5: float
    load15: float
    procs_running: int
    procs_total: int


@dataclass(frozen=True, slots=True)
class MemorySample:
    total: int
    used: int
    free: int
    available: int
    cached: int
    buffers: int
    swap_total: int
    swap_used: int
    pressure: float | None = None


@dataclass(frozen=True, slots=True)
class MountSample:
    id: str
    device: str
    block_name: str
    mount_point: str
    fs_type: str
    total: int
    used: int
    free: int


@dataclass(frozen=True, slots=True)
class DiskIoCounter:
    read_bytes: int
    write_bytes: int


@dataclass(frozen=True, slots=True)
class NetInterfaceCounter:
    name: str
    rx_bytes: int
    tx_bytes: int
    up: bool
    speed_mbps: int | None
    ipv4: str | None


@dataclass(frozen=True, slots=True)
class SensorReading:
    id: str
    name: str
    category: str  # "temperature", "fan", "power", "voltage"
    value: float
    unit: str


@dataclass(frozen=True, slots=True)
class GpuReading:
    id: str
    name: str
    utilization: float  # 0.0 .. 1.0
    memory_used: int | None = None
    memory_total: int | None = None
    temperature: float | None = None
    power_watts: float | None = None
    power_limit_watts: float | None = None
    fan_percent: float | None = None


@dataclass(frozen=True, slots=True)
class ProcessSample:
    pid: int
    name: str
    state: str
    cpu_jiffies: int
    memory_bytes: int


@dataclass(frozen=True, slots=True)
class StaticSystemInfo:
    hostname: str
    os_name: str
    os_version: str
    kernel: str
    arch: str
    model: str
    cpu_name: str
    physical_cores: int
    logical_cores: int


def _read_text(path: Path) -> str | None:
    try:
        return path.read_text(encoding="utf-8", errors="replace").strip()
    except OSError:
        return None


def _read_float(path: Path) -> float | None:
    raw = _read_text(path)
    if not raw:
        return None
    try:
        return float(raw)
    except ValueError:
        return None


def _read_int(path: Path) -> int | None:
    raw = _read_text(path)
    if not raw:
        return None
    try:
        return int(raw)
    except ValueError:
        return None


def _unescape_mount_path(path: str) -> str:
    return _OCTAL_ESCAPE_RE.sub(lambda m: chr(int(m.group(1), 8)), path)


def parse_os_release(content: str) -> tuple[str, str]:
    """Parse /etc/os-release into (os_name, os_version)."""
    values: dict[str, str] = {}
    for raw_line in content.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, val = line.split("=", 1)
        val = val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
            val = val[1:-1]
        values[key.strip()] = val

    name = values.get("NAME") or values.get("ID") or "Linux"
    version = values.get("VERSION_ID") or values.get("VERSION") or ""
    if not version and "PRETTY_NAME" in values:
        version = values["PRETTY_NAME"].removeprefix(name).strip()
    return name, version


def parse_cpuinfo(content: str) -> tuple[str, int, int]:
    """Parse /proc/cpuinfo into (model_name, physical_cores, logical_cores)."""
    model_name = ""
    logical = 0
    physical_pairs: set[tuple[str, str]] = set()
    current_phys: str | None = None
    current_core: str | None = None
    reported_cpu_cores: int | None = None

    for raw_line in content.splitlines():
        line = raw_line.strip()
        if not line:
            if current_phys is not None and current_core is not None:
                physical_pairs.add((current_phys, current_core))
            current_phys = None
            current_core = None
            continue
        if ":" not in line:
            continue
        key, val = (part.strip() for part in line.split(":", 1))
        match key.lower():
            case "processor":
                logical += 1
            case "model name" | "hardware" | "model" if not model_name:
                model_name = val
            case "physical id":
                current_phys = val
            case "core id":
                current_core = val
            case "cpu cores" if reported_cpu_cores is None:
                try:
                    reported_cpu_cores = int(val)
                except ValueError:
                    pass

    if current_phys is not None and current_core is not None:
        physical_pairs.add((current_phys, current_core))

    if logical == 0:
        logical = os.cpu_count() or 1
    physical = len(physical_pairs) or reported_cpu_cores or logical
    return model_name or platform.processor() or "Linux CPU", physical, logical


def parse_proc_stat(content: str) -> CpuStatSample | None:
    """Parse /proc/stat CPU tick lines into aggregate and per-core CpuTicks."""
    aggregate: CpuTicks | None = None
    per_core: list[tuple[int, CpuTicks]] = []

    for line in content.splitlines():
        if not line.startswith("cpu"):
            continue
        parts = line.split()
        if len(parts) < 5:
            continue
        label = parts[0]
        try:
            nums = [int(x) for x in parts[1:9]]
        except ValueError:
            continue
        while len(nums) < 8:
            nums.append(0)
        ticks = CpuTicks(*nums[:8])
        if label == "cpu":
            aggregate = ticks
        else:
            suffix = label.removeprefix("cpu")
            if suffix.isdigit():
                per_core.append((int(suffix), ticks))

    if aggregate is None:
        return None
    per_core.sort(key=lambda pair: pair[0])
    return CpuStatSample(aggregate=aggregate, per_core=[t for _, t in per_core])


def parse_loadavg(content: str) -> LoadAverage | None:
    """Parse /proc/loadavg."""
    parts = content.strip().split()
    if len(parts) < 4:
        return None
    try:
        l1, l5, l15 = float(parts[0]), float(parts[1]), float(parts[2])
        running_s, total_s = parts[3].split("/", 1)
        return LoadAverage(
            load1=l1,
            load5=l5,
            load15=l15,
            procs_running=int(running_s),
            procs_total=int(total_s),
        )
    except (ValueError, IndexError):
        return None


def parse_meminfo(content: str, psi_content: str | None = None) -> MemorySample | None:
    """Parse /proc/meminfo (and optional /proc/pressure/memory) into MemorySample."""
    values_kb: dict[str, int] = {}
    for line in content.splitlines():
        if ":" not in line:
            continue
        key, rest = line.split(":", 1)
        tokens = rest.strip().split()
        if not tokens:
            continue
        try:
            values_kb[key.strip()] = int(tokens[0])
        except ValueError:
            continue

    total_kb = values_kb.get("MemTotal")
    if not total_kb or total_kb <= 0:
        return None

    free_kb = values_kb.get("MemFree", 0)
    buffers_kb = values_kb.get("Buffers", 0)
    cached_kb = values_kb.get("Cached", 0) + values_kb.get("SReclaimable", 0)
    if "MemAvailable" in values_kb:
        available_kb = min(total_kb, max(0, values_kb["MemAvailable"]))
    else:
        available_kb = min(total_kb, max(0, free_kb + buffers_kb + cached_kb))

    used_kb = max(0, total_kb - available_kb)
    swap_total_kb = values_kb.get("SwapTotal", 0)
    swap_free_kb = values_kb.get("SwapFree", 0)
    swap_used_kb = max(0, swap_total_kb - swap_free_kb)

    pressure = parse_psi_some_avg10(psi_content) if psi_content else None

    return MemorySample(
        total=total_kb * 1024,
        used=used_kb * 1024,
        free=free_kb * 1024,
        available=available_kb * 1024,
        cached=cached_kb * 1024,
        buffers=buffers_kb * 1024,
        swap_total=swap_total_kb * 1024,
        swap_used=swap_used_kb * 1024,
        pressure=pressure,
    )


def parse_psi_some_avg10(content: str) -> float | None:
    """Extract normalized 0..1 pressure ratio from /proc/pressure/memory 'some avg10=...'."""
    for line in content.splitlines():
        if line.startswith("some "):
            for token in line.split():
                if token.startswith("avg10="):
                    try:
                        pct = float(token.removeprefix("avg10="))
                        return max(0.0, min(1.0, pct / 100.0))
                    except ValueError:
                        return None
    return None


def parse_diskstats(content: str) -> dict[str, DiskIoCounter]:
    """Parse /proc/diskstats into device_name -> DiskIoCounter."""
    result: dict[str, DiskIoCounter] = {}
    for line in content.splitlines():
        parts = line.split()
        if len(parts) < 10:
            continue
        name = parts[2]
        try:
            sectors_read = int(parts[5])
            sectors_written = int(parts[9])
        except ValueError:
            continue
        result[name] = DiskIoCounter(
            read_bytes=sectors_read * SECTOR_SIZE_BYTES,
            write_bytes=sectors_written * SECTOR_SIZE_BYTES,
        )
    return result


def parse_net_dev(content: str) -> dict[str, tuple[int, int]]:
    """Parse /proc/net/dev into iface -> (rx_bytes, tx_bytes)."""
    result: dict[str, tuple[int, int]] = {}
    for line in content.splitlines()[2:]:
        if ":" not in line:
            continue
        iface, rest = line.split(":", 1)
        iface = iface.strip()
        cols = rest.split()
        if len(cols) < 9:
            continue
        try:
            rx_bytes = int(cols[0])
            tx_bytes = int(cols[8])
        except ValueError:
            continue
        result[iface] = (rx_bytes, tx_bytes)
    return result


def parse_nvidia_smi_csv(content: str) -> list[GpuReading]:
    """Parse nvidia-smi CSV output into GpuReading entries."""
    gpus: list[GpuReading] = []

    def opt_float(raw: str) -> float | None:
        text = raw.strip()
        if not text or text.upper() in ("N/A", "[N/A]", "[NOT SUPPORTED]"):
            return None
        try:
            return float(text)
        except ValueError:
            return None

    for line in content.splitlines():
        line = line.strip()
        if not line:
            continue
        cols = [c.strip() for c in line.split(",")]
        if len(cols) < 5:
            continue
        idx = cols[0]
        name = cols[1] or f"NVIDIA GPU {idx}"
        util_pct = opt_float(cols[2])
        if util_pct is None:
            continue
        mem_used_mb = opt_float(cols[3])
        mem_total_mb = opt_float(cols[4])
        temp = opt_float(cols[5]) if len(cols) > 5 else None
        power = opt_float(cols[6]) if len(cols) > 6 else None
        power_limit = opt_float(cols[7]) if len(cols) > 7 else None
        fan = opt_float(cols[8]) if len(cols) > 8 else None

        gpus.append(
            GpuReading(
                id=f"nvidia-{idx}",
                name=name,
                utilization=max(0.0, min(1.0, util_pct / 100.0)),
                memory_used=int(mem_used_mb * 1024 * 1024) if mem_used_mb is not None else None,
                memory_total=int(mem_total_mb * 1024 * 1024) if mem_total_mb is not None else None,
                temperature=temp,
                power_watts=power,
                power_limit_watts=power_limit,
                fan_percent=fan,
            )
        )
    return gpus


def parse_proc_pid_stat(
    stat_text: str,
    statm_text: str | None = None,
    page_size: int = _PAGE_SIZE,
) -> ProcessSample | None:
    """Parse /proc/<pid>/stat (and optional statm) safely (handles parens/spaces in comm)."""
    rparen = stat_text.rfind(")")
    lparen = stat_text.find("(")
    if lparen == -1 or rparen == -1 or rparen <= lparen:
        return None
    try:
        pid = int(stat_text[:lparen].strip())
    except ValueError:
        return None
    name = stat_text[lparen + 1:rparen]
    after = stat_text[rparen + 2:].split()
    # In /proc/[pid]/stat, after ') ': index 0 is state, index 11 is utime, index 12 is stime, index 21 is rss.
    if len(after) < 13:
        return None
    state = after[0]
    try:
        utime = int(after[11])
        stime = int(after[12])
    except ValueError:
        return None

    rss_bytes = 0
    if statm_text:
        parts = statm_text.split()
        if len(parts) >= 2:
            try:
                rss_bytes = int(parts[1]) * page_size
            except ValueError:
                rss_bytes = 0
    elif len(after) >= 22:
        try:
            rss_bytes = int(after[21]) * page_size
        except ValueError:
            rss_bytes = 0

    return ProcessSample(
        pid=pid,
        name=name,
        state=state,
        cpu_jiffies=utime + stime,
        memory_bytes=rss_bytes,
    )


class _NvmlUtilization(ctypes.Structure):
    _fields_ = [("gpu", ctypes.c_uint), ("memory", ctypes.c_uint)]


class _NvmlMemory(ctypes.Structure):
    _fields_ = [
        ("total", ctypes.c_ulonglong),
        ("free", ctypes.c_ulonglong),
        ("used", ctypes.c_ulonglong),
    ]


class _NvmlClient:
    """In-process ctypes wrapper over libnvidia-ml.so.1 (eliminates nvidia-smi fork overhead)."""

    NVML_SUCCESS = 0
    NVML_TEMPERATURE_GPU = 0

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._lib: ctypes.CDLL | None = None
        self._handles: list[tuple[int, ctypes.c_void_p, str]] = []
        self._initialized = False
        self._available: bool | None = None

    def _ensure_init(self) -> bool:
        if self._available is not None:
            return self._available
        try:
            lib = ctypes.CDLL("libnvidia-ml.so.1")
        except OSError:
            self._available = False
            return False

        init_fn = getattr(lib, "nvmlInit_v2", None) or getattr(lib, "nvmlInit", None)
        shutdown_fn = getattr(lib, "nvmlShutdown", None)
        count_fn = getattr(lib, "nvmlDeviceGetCount_v2", None) or getattr(lib, "nvmlDeviceGetCount", None)
        handle_fn = getattr(lib, "nvmlDeviceGetHandleByIndex_v2", None) or getattr(lib, "nvmlDeviceGetHandleByIndex", None)
        name_fn = getattr(lib, "nvmlDeviceGetName", None)
        util_fn = getattr(lib, "nvmlDeviceGetUtilizationRates", None)
        mem_fn = getattr(lib, "nvmlDeviceGetMemoryInfo", None)
        temp_fn = getattr(lib, "nvmlDeviceGetTemperature", None)
        if not all((init_fn, shutdown_fn, count_fn, handle_fn, name_fn, util_fn, mem_fn, temp_fn)):
            self._available = False
            return False

        init_fn.argtypes = []
        init_fn.restype = ctypes.c_int
        shutdown_fn.argtypes = []
        shutdown_fn.restype = ctypes.c_int
        count_fn.argtypes = [ctypes.POINTER(ctypes.c_uint)]
        count_fn.restype = ctypes.c_int
        handle_fn.argtypes = [ctypes.c_uint, ctypes.POINTER(ctypes.c_void_p)]
        handle_fn.restype = ctypes.c_int
        name_fn.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint]
        name_fn.restype = ctypes.c_int
        util_fn.argtypes = [ctypes.c_void_p, ctypes.POINTER(_NvmlUtilization)]
        util_fn.restype = ctypes.c_int
        mem_fn.argtypes = [ctypes.c_void_p, ctypes.POINTER(_NvmlMemory)]
        mem_fn.restype = ctypes.c_int
        temp_fn.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.POINTER(ctypes.c_uint)]
        temp_fn.restype = ctypes.c_int

        power_fn = getattr(lib, "nvmlDeviceGetPowerUsage", None)
        if power_fn is not None:
            power_fn.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint)]
            power_fn.restype = ctypes.c_int
        limit_fn = getattr(lib, "nvmlDeviceGetPowerManagementLimit", None)
        if limit_fn is not None:
            limit_fn.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint)]
            limit_fn.restype = ctypes.c_int
        fan_fn = getattr(lib, "nvmlDeviceGetFanSpeed", None)
        if fan_fn is not None:
            fan_fn.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint)]
            fan_fn.restype = ctypes.c_int

        if init_fn() != self.NVML_SUCCESS:
            self._available = False
            return False

        self._lib = lib
        self._shutdown_fn = shutdown_fn
        self._util_fn = util_fn
        self._mem_fn = mem_fn
        self._temp_fn = temp_fn
        self._power_fn = power_fn
        self._limit_fn = limit_fn
        self._fan_fn = fan_fn
        self._initialized = True

        count = ctypes.c_uint(0)
        if count_fn(ctypes.byref(count)) != self.NVML_SUCCESS:
            self._available = False
            self.close()
            return False

        handles: list[tuple[int, ctypes.c_void_p, str]] = []
        for idx in range(count.value):
            handle = ctypes.c_void_p()
            if handle_fn(idx, ctypes.byref(handle)) != self.NVML_SUCCESS:
                continue
            buf = ctypes.create_string_buffer(96)
            gpu_name = f"NVIDIA GPU {idx}"
            if name_fn(handle, buf, 96) == self.NVML_SUCCESS:
                decoded = buf.value.decode("utf-8", errors="replace").strip()
                if decoded:
                    gpu_name = decoded
            handles.append((idx, handle, gpu_name))

        self._handles = handles
        self._available = True
        return True

    def read(self) -> list[GpuReading] | None:
        """Return GPU readings via NVML, or None if NVML is unavailable (caller may fall back)."""
        with self._lock:
            if not self._ensure_init():
                return None
            out: list[GpuReading] = []
            for idx, handle, gpu_name in self._handles:
                util = _NvmlUtilization()
                if self._util_fn(handle, ctypes.byref(util)) != self.NVML_SUCCESS:
                    continue

                mem = _NvmlMemory()
                mem_used: int | None = None
                mem_total: int | None = None
                if self._mem_fn(handle, ctypes.byref(mem)) == self.NVML_SUCCESS:
                    mem_used = int(mem.used)
                    mem_total = int(mem.total)

                temp_val = ctypes.c_uint(0)
                temp: float | None = None
                if self._temp_fn(handle, self.NVML_TEMPERATURE_GPU, ctypes.byref(temp_val)) == self.NVML_SUCCESS:
                    temp = float(temp_val.value)

                power: float | None = None
                if self._power_fn is not None:
                    pwr_mw = ctypes.c_uint(0)
                    if self._power_fn(handle, ctypes.byref(pwr_mw)) == self.NVML_SUCCESS:
                        power = round(pwr_mw.value / 1000.0, 1)

                power_limit: float | None = None
                if self._limit_fn is not None:
                    lim_mw = ctypes.c_uint(0)
                    if self._limit_fn(handle, ctypes.byref(lim_mw)) == self.NVML_SUCCESS:
                        power_limit = round(lim_mw.value / 1000.0, 1)

                fan: float | None = None
                if self._fan_fn is not None:
                    fan_pct = ctypes.c_uint(0)
                    if self._fan_fn(handle, ctypes.byref(fan_pct)) == self.NVML_SUCCESS:
                        fan = float(fan_pct.value)

                out.append(
                    GpuReading(
                        id=f"nvidia-{idx}",
                        name=gpu_name,
                        utilization=max(0.0, min(1.0, util.gpu / 100.0)),
                        memory_used=mem_used,
                        memory_total=mem_total,
                        temperature=temp,
                        power_watts=power,
                        power_limit_watts=power_limit,
                        fan_percent=fan,
                    )
                )
            return out

    def close(self) -> None:
        with self._lock:
            if self._initialized and self._lib is not None:
                try:
                    self._shutdown_fn()
                except Exception:
                    pass
                self._initialized = False
                self._handles = []


class LinuxProcReader:
    """Cohesive interface over Linux /proc, /sys, statvfs, and GPU telemetry."""

    def __init__(
        self,
        proc_root: str = "/proc",
        sys_root: str = "/sys",
        etc_root: str = "/etc",
    ) -> None:
        self.proc = Path(proc_root)
        self.sys = Path(sys_root)
        self.etc = Path(etc_root)
        self._nvml = _NvmlClient()
        self._nvidia_smi = shutil.which("nvidia-smi")
        self._nvidia_failed = False

    def close(self) -> None:
        """Release any native handles (e.g. NVML)."""
        self._nvml.close()

    def read_static_info(self, machine_name: str | None = None) -> StaticSystemInfo:
        hostname = machine_name or socket.gethostname()
        os_content = _read_text(self.etc / "os-release") or ""
        os_name, os_version = parse_os_release(os_content)

        cpuinfo_content = _read_text(self.proc / "cpuinfo") or ""
        cpu_name, phys_cores, log_cores = parse_cpuinfo(cpuinfo_content)

        dmi_product = _read_text(self.sys / "devices" / "virtual" / "dmi" / "id" / "product_name")
        if dmi_product and dmi_product.lower() in (
            "to be filled by o.e.m.",
            "default string",
            "system product name",
            "not specified",
        ):
            dmi_product = None

        model = dmi_product or cpu_name
        uname = os.uname()
        return StaticSystemInfo(
            hostname=hostname,
            os_name=os_name,
            os_version=os_version,
            kernel=uname.release,
            arch=uname.machine,
            model=model,
            cpu_name=cpu_name,
            physical_cores=phys_cores,
            logical_cores=log_cores,
        )

    def read_cpu_stat(self) -> CpuStatSample | None:
        content = _read_text(self.proc / "stat")
        return parse_proc_stat(content) if content else None

    def read_cpu_frequency_mhz(self) -> float | None:
        cpu_dir = self.sys / "devices" / "system" / "cpu"
        freqs: list[float] = []
        if cpu_dir.is_dir():
            for entry in cpu_dir.iterdir():
                suffix = entry.name.removeprefix("cpu")
                if suffix == entry.name or not suffix.isdigit():
                    continue
                khz = _read_float(entry / "cpufreq" / "scaling_cur_freq")
                if khz and khz > 0:
                    freqs.append(khz / 1000.0)
        if freqs:
            return round(sum(freqs) / len(freqs), 1)

        content = _read_text(self.proc / "cpuinfo")
        if content:
            for line in content.splitlines():
                if line.lower().startswith("cpu mhz") and ":" in line:
                    try:
                        freqs.append(float(line.split(":", 1)[1].strip()))
                    except ValueError:
                        continue
        if freqs:
            return round(sum(freqs) / len(freqs), 1)
        return None

    def read_loadavg(self) -> LoadAverage | None:
        content = _read_text(self.proc / "loadavg")
        return parse_loadavg(content) if content else None

    def read_uptime(self) -> float | None:
        content = _read_text(self.proc / "uptime")
        if not content:
            return None
        try:
            return float(content.split()[0])
        except (ValueError, IndexError):
            return None

    def read_memory(self) -> MemorySample | None:
        content = _read_text(self.proc / "meminfo")
        if not content:
            return None
        psi = _read_text(self.proc / "pressure" / "memory")
        return parse_meminfo(content, psi_content=psi)

    def read_mounts(self) -> list[MountSample]:
        content = _read_text(self.proc / "mounts")
        if not content:
            return []

        # Deduplicate bind mounts by canonical device; prefer "/" or the shortest mount path.
        by_device: dict[str, tuple[str, str, str, str]] = {}
        for line in content.splitlines():
            parts = line.split()
            if len(parts) < 3:
                continue
            device, raw_mount, fs_type = parts[0], parts[1], parts[2]
            if fs_type in IGNORED_FILESYSTEMS:
                continue
            if not device.startswith("/") and fs_type not in NETWORK_FILESYSTEMS:
                continue
            mount_point = _unescape_mount_path(raw_mount)
            if (
                mount_point in ("/boot/efi", "/efi")
                or mount_point.startswith(("/boot/efi/", "/efi/", "/snap/", "/var/lib/docker/", "/run/docker/", "/proc/", "/sys/"))
            ):
                continue

            canonical_dev = os.path.realpath(device) if device.startswith("/") else device
            existing = by_device.get(canonical_dev)
            if existing is None:
                by_device[canonical_dev] = (device, canonical_dev, mount_point, fs_type)
            else:
                prev_mount = existing[2]
                if mount_point == "/" or (prev_mount != "/" and len(mount_point) < len(prev_mount)):
                    by_device[canonical_dev] = (device, canonical_dev, mount_point, fs_type)

        mounts: list[MountSample] = []
        for device, canonical_dev, mount_point, fs_type in by_device.values():
            try:
                st = os.statvfs(mount_point)
            except OSError:
                continue
            total = st.f_blocks * st.f_frsize
            if total <= 0:
                continue
            free = st.f_bavail * st.f_frsize
            used = max(0, (st.f_blocks - st.f_bfree) * st.f_frsize)
            block_name = os.path.basename(canonical_dev) if canonical_dev.startswith("/dev/") else ""
            mounts.append(
                MountSample(
                    id=mount_point,
                    device=device,
                    block_name=block_name,
                    mount_point=mount_point,
                    fs_type=fs_type,
                    total=total,
                    used=used,
                    free=free,
                )
            )

        mounts.sort(key=lambda m: (0 if m.mount_point == "/" else 1, m.mount_point))
        return mounts

    def read_diskstats(self) -> dict[str, DiskIoCounter]:
        content = _read_text(self.proc / "diskstats")
        return parse_diskstats(content) if content else {}

    def read_network(self) -> list[NetInterfaceCounter]:
        content = _read_text(self.proc / "net" / "dev")
        if not content:
            return []
        raw_counters = parse_net_dev(content)

        net_root = self.sys / "class" / "net"
        primary: list[NetInterfaceCounter] = []
        fallback: list[NetInterfaceCounter] = []

        for iface, (rx_bytes, tx_bytes) in raw_counters.items():
            if iface == "lo":
                continue
            operstate = (_read_text(net_root / iface / "operstate") or "").lower()
            is_up = operstate in ("up", "unknown")
            speed_raw = _read_int(net_root / iface / "speed")
            speed = speed_raw if speed_raw is not None and speed_raw > 0 else None
            ipv4 = self._read_ipv4(iface) if is_up else None

            counter = NetInterfaceCounter(
                name=iface,
                rx_bytes=rx_bytes,
                tx_bytes=tx_bytes,
                up=is_up,
                speed_mbps=speed,
                ipv4=ipv4,
            )
            if iface.startswith(VIRTUAL_NET_PREFIXES):
                fallback.append(counter)
            else:
                primary.append(counter)

        selected = primary if primary else fallback
        selected.sort(key=lambda c: (0 if c.up else 1, 0 if c.ipv4 else 1, c.name))
        return selected

    def _read_ipv4(self, iface: str) -> str | None:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            try:
                packed = struct.pack("256s", iface.encode("utf-8")[:15])
                info = fcntl.ioctl(sock.fileno(), SIOCGIFADDR, packed)
                return socket.inet_ntoa(info[20:24])
            except OSError:
                return None

    def read_sensors(self) -> tuple[list[SensorReading], float | None]:
        """Read hwmon (and thermal_zone fallback) sensors; return (sensors, primary_cpu_temp)."""
        readings: list[SensorReading] = []
        cpu_temp: float | None = None
        hwmon_root = self.sys / "class" / "hwmon"

        if hwmon_root.is_dir():
            for hwmon in sorted(hwmon_root.iterdir(), key=lambda p: p.name):
                driver = _read_text(hwmon / "name") or hwmon.name
                hwmon_readings = self._read_hwmon_dir(hwmon, driver)
                readings.extend(hwmon_readings)
                if driver in CPU_SENSOR_DRIVERS and cpu_temp is None:
                    temps = [r for r in hwmon_readings if r.category == "temperature"]
                    preferred = next(
                        (
                            r.value
                            for r in temps
                            if any(tag in r.name.lower() for tag in ("tctl", "tdie", "package", "cpu"))
                        ),
                        None,
                    )
                    cpu_temp = preferred if preferred is not None else (temps[0].value if temps else None)

        if not readings:
            thermal_root = self.sys / "class" / "thermal"
            if thermal_root.is_dir():
                for zone in sorted(thermal_root.iterdir(), key=lambda p: p.name):
                    if not zone.name.startswith("thermal_zone"):
                        continue
                    raw_temp = _read_float(zone / "temp")
                    if raw_temp is None:
                        continue
                    celsius = raw_temp / 1000.0 if abs(raw_temp) > 200 else raw_temp
                    if not (-40.0 <= celsius <= 150.0):
                        continue
                    label = _read_text(zone / "type") or zone.name
                    readings.append(
                        SensorReading(
                            id=f"thermal:{zone.name}",
                            name=label,
                            category="temperature",
                            value=round(celsius, 1),
                            unit="C",
                        )
                    )
                    if cpu_temp is None and any(tag in label.lower() for tag in ("cpu", "pkg", "soc", "acpi")):
                        cpu_temp = round(celsius, 1)

        if cpu_temp is None:
            cpu_temp = next((r.value for r in readings if r.category == "temperature"), None)

        return self._deduplicate_sensor_names(readings), cpu_temp

    @staticmethod
    def _deduplicate_sensor_names(readings: list[SensorReading]) -> list[SensorReading]:
        counts: dict[str, int] = {}
        for r in readings:
            counts[r.name] = counts.get(r.name, 0) + 1
        seen: dict[str, int] = {}
        result: list[SensorReading] = []
        for r in readings:
            if counts[r.name] > 1:
                idx = seen.get(r.name, 0) + 1
                seen[r.name] = idx
                result.append(
                    SensorReading(
                        id=r.id,
                        name=f"{r.name} #{idx}",
                        category=r.category,
                        value=r.value,
                        unit=r.unit,
                    )
                )
            else:
                result.append(r)
        return result

    def _read_hwmon_dir(self, hwmon: Path, driver: str) -> list[SensorReading]:
        out: list[SensorReading] = []
        try:
            entries = sorted(hwmon.iterdir(), key=lambda p: p.name)
        except OSError:
            return out

        for entry in entries:
            fname = entry.name
            if fname.startswith("temp") and fname.endswith("_input"):
                prefix = fname.removesuffix("_input")
                raw = _read_float(entry)
                if raw is None:
                    continue
                celsius = raw / 1000.0
                if not (-40.0 <= celsius <= 150.0):
                    continue
                label = _read_text(hwmon / f"{prefix}_label")
                display = self._format_sensor_name(driver, label, prefix)
                out.append(
                    SensorReading(
                        id=f"{hwmon.name}:{prefix}",
                        name=display,
                        category="temperature",
                        value=round(celsius, 1),
                        unit="C",
                    )
                )
            elif fname.startswith("fan") and fname.endswith("_input"):
                prefix = fname.removesuffix("_input")
                rpm = _read_float(entry)
                if rpm is None or rpm < 0 or rpm > 25000:
                    continue
                label = _read_text(hwmon / f"{prefix}_label")
                display = self._format_sensor_name(driver, label, prefix)
                out.append(
                    SensorReading(
                        id=f"{hwmon.name}:{prefix}",
                        name=display,
                        category="fan",
                        value=round(rpm, 0),
                        unit="RPM",
                    )
                )
            elif fname.startswith("power") and fname.endswith(("_average", "_input")):
                if fname.endswith("_average"):
                    prefix = fname.removesuffix("_average")
                else:
                    prefix = fname.removesuffix("_input")
                    # Prefer power*_average when both exist.
                    if (hwmon / f"{prefix}_average").exists():
                        continue
                uw = _read_float(entry)
                if uw is None or uw < 0:
                    continue
                watts = uw / 1_000_000.0
                label = _read_text(hwmon / f"{prefix}_label")
                display = self._format_sensor_name(driver, label, prefix)
                out.append(
                    SensorReading(
                        id=f"{hwmon.name}:{prefix}",
                        name=display,
                        category="power",
                        value=round(watts, 1),
                        unit="W",
                    )
                )
        return out

    @staticmethod
    def _format_sensor_name(driver: str, label: str | None, fallback: str) -> str:
        friendly_driver = {
            "k10temp": "CPU",
            "coretemp": "CPU",
            "zenpower": "CPU",
            "amdgpu": "AMD GPU",
            "nvme": "NVMe",
            "acpitz": "ACPI",
        }.get(driver, driver)
        if label:
            if friendly_driver.lower() in label.lower():
                return label
            return f"{friendly_driver} {label}"
        return f"{friendly_driver} {fallback}"

    def read_gpus(self) -> list[GpuReading]:
        return self._read_nvidia_gpus() + self._read_amd_drm_gpus()

    def _read_nvidia_gpus(self) -> list[GpuReading]:
        nvml_gpus = self._nvml.read()
        if nvml_gpus is not None:
            return nvml_gpus

        if not self._nvidia_smi or self._nvidia_failed:
            return []
        try:
            proc = subprocess.run(
                [
                    self._nvidia_smi,
                    "--query-gpu=index,name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw,power.limit,fan.speed",
                    "--format=csv,noheader,nounits",
                ],
                capture_output=True,
                text=True,
                timeout=2.0,
                check=False,
            )
        except (OSError, subprocess.SubprocessError):
            return []

        if proc.returncode != 0:
            # Driver not loaded or no NVIDIA hardware present (e.g. nvidia-smi installed on non-NVIDIA box).
            stderr_low = (proc.stderr or "").lower()
            if "not found" in stderr_low or "couldn't communicate" in stderr_low or "no devices" in stderr_low:
                self._nvidia_failed = True
            return []
        return parse_nvidia_smi_csv(proc.stdout)

    def _read_amd_drm_gpus(self) -> list[GpuReading]:
        drm_root = self.sys / "class" / "drm"
        if not drm_root.is_dir():
            return []

        gpus: list[GpuReading] = []
        for entry in sorted(drm_root.iterdir(), key=lambda p: p.name):
            suffix = entry.name.removeprefix("card")
            if suffix == entry.name or not suffix.isdigit():
                continue
            device = entry / "device"
            vendor = (_read_text(device / "vendor") or "").lower()
            if vendor != "0x1002":
                continue

            busy = _read_float(device / "gpu_busy_percent")
            if busy is None:
                continue
            vram_used = _read_int(device / "mem_info_vram_used")
            vram_total = _read_int(device / "mem_info_vram_total")

            temp: float | None = None
            power: float | None = None
            power_cap: float | None = None
            hwmon_dir = device / "hwmon"
            if hwmon_dir.is_dir():
                for child in sorted(hwmon_dir.iterdir(), key=lambda p: p.name):
                    if temp is None:
                        t_raw = _read_float(child / "temp1_input")
                        if t_raw is not None:
                            temp = round(t_raw / 1000.0, 1)
                    if power is None:
                        p_raw = _read_float(child / "power1_average") or _read_float(child / "power1_input")
                        if p_raw is not None:
                            power = round(p_raw / 1_000_000.0, 1)
                    if power_cap is None:
                        cap_raw = _read_float(child / "power1_cap")
                        if cap_raw is not None:
                            power_cap = round(cap_raw / 1_000_000.0, 1)

            gpu_label = _read_text(device / "product_name") or f"AMD GPU ({entry.name})"
            gpus.append(
                GpuReading(
                    id=f"amd-{entry.name}",
                    name=gpu_label,
                    utilization=max(0.0, min(1.0, busy / 100.0)),
                    memory_used=vram_used,
                    memory_total=vram_total,
                    temperature=temp,
                    power_watts=power,
                    power_limit_watts=power_cap,
                )
            )
        return gpus

    def read_processes(self) -> dict[int, ProcessSample]:
        """Scan /proc/<pid>/stat in a single file open per PID (RSS comes from field 24)."""
        procs: dict[int, ProcessSample] = {}
        try:
            entries = os.scandir(self.proc)
        except OSError:
            return procs

        with entries:
            for entry in entries:
                if not entry.name.isdigit():
                    continue
                try:
                    with open(entry.path + "/stat", "r", encoding="utf-8", errors="replace") as fh:
                        stat_text = fh.read()
                except OSError:
                    continue
                sample = parse_proc_pid_stat(stat_text)
                if sample is not None:
                    procs[sample.pid] = sample
        return procs

    @property
    def clock_ticks(self) -> int:
        return _CLOCK_TICKS
