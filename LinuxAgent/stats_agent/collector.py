"""Stateful metric collector with monotonic delta math, adaptive cadence, and SSE pub/sub.

Design notes (APOSD):
- Pulls sampling cadence (idle vs active), delta calculation, counter-regression
  protection, sensor/GPU throttling, and subscriber fan-out into one deep module.
- Idle mode (0 live /v1/machine/sse subscribers): polls lightweight core counters
  (CPU, RAM, disk, network) at idle_interval (default 5s) and skips process scans,
  hwmon/NVMe sensor reads, and GPU polling to keep background overhead near zero.
- Active mode (>=1 live subscriber): immediately wakes on subscribe and collects
  full metrics at interval (default 1s) with throttled sensor/GPU refresh.
"""

from __future__ import annotations

import datetime
import json
import logging
import queue
import threading
import time
from typing import Any, Callable, Dict, List, Optional, Tuple

from .config import AgentConfig
from .procfs import (
    CpuStatSample,
    CpuTicks,
    DiskIoCounter,
    GpuReading,
    LinuxProcReader,
    ProcessSample,
    SensorReading,
    StaticSystemInfo,
)

LOGGER = logging.getLogger("stats_agent.collector")


def _compute_cpu_ratios(prev: CpuTicks, curr: CpuTicks) -> Tuple[float, float, float, float, float]:
    """Return (total_usage, user, system, iowait, idle) in 0.0..1.0."""
    d_user = max(0, (curr.user - prev.user) + (curr.nice - prev.nice))
    d_sys = max(0, (curr.system - prev.system) + (curr.irq - prev.irq) + (curr.softirq - prev.softirq) + (curr.steal - prev.steal))
    d_iowait = max(0, curr.iowait - prev.iowait)
    d_idle = max(0, curr.idle - prev.idle)
    d_total = d_user + d_sys + d_iowait + d_idle
    if d_total <= 0:
        return (0.0, 0.0, 0.0, 0.0, 1.0)
    user = d_user / d_total
    system = d_sys / d_total
    iowait = d_iowait / d_total
    idle = d_idle / d_total
    usage = min(1.0, max(0.0, user + system))
    return (
        round(usage, 4),
        round(user, 4),
        round(system, 4),
        round(iowait, 4),
        round(idle, 4),
    )


def _compute_rate(curr: int, prev: Optional[int], elapsed: float) -> float:
    """Compute non-negative bytes/sec, rebaselining cleanly on counter regression."""
    if prev is None or elapsed <= 0 or curr < prev:
        return 0.0
    return round((curr - prev) / elapsed, 1)


def _utc_now_iso() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class MetricCollector:
    """Single background sampler producing Stats-compatible machine & metric payloads."""

    def __init__(
        self,
        config: AgentConfig,
        reader: Optional[LinuxProcReader] = None,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self.config = config
        self.reader = reader or LinuxProcReader(
            proc_root=config.proc_root,
            sys_root=config.sys_root,
            etc_root=config.etc_root,
        )
        self._clock = clock
        self._static: StaticSystemInfo = self.reader.read_static_info(config.machine_name)

        self._lock = threading.Lock()
        self._stop_event = threading.Event()
        self._wake_event = threading.Event()
        self._thread: Optional[threading.Thread] = None

        # Previous counters for delta computation.
        self._prev_ts: Optional[float] = None
        self._prev_cpu: Optional[CpuStatSample] = None
        self._prev_disk: Dict[str, DiskIoCounter] = {}
        self._prev_net: Dict[str, Tuple[int, int]] = {}
        self._prev_procs: Dict[int, ProcessSample] = {}
        self._prev_procs_ts: Optional[float] = None

        # Throttled hardware caches.
        self._last_gpu_ts: float = -1e9
        self._cached_gpus: List[GpuReading] = []
        self._last_sensor_ts: float = -1e9
        self._cached_sensors: List[SensorReading] = []
        self._cached_cpu_temp: Optional[float] = None
        self._cached_processes: List[Dict[str, Any]] = []

        # Cached serialized payloads.
        self._latest_machine: Dict[str, Any] = {}
        self._latest_update: Dict[str, Any] = {}

        # Bounded subscriber queues for SSE streaming (None sentinel signals shutdown).
        self._metric_subscribers: List[queue.Queue[Optional[str]]] = []
        self._overview_subscribers: List[queue.Queue[Optional[str]]] = []
        self._last_overview_push_ts: float = 0.0

        # Take an immediate full baseline sample so requests never see empty state.
        self.collect_once(full=True)

    @property
    def static_info(self) -> StaticSystemInfo:
        return self._static

    @property
    def is_active(self) -> bool:
        with self._lock:
            return len(self._metric_subscribers) > 0

    def start(self) -> None:
        """Start the background sampling thread (idempotent)."""
        with self._lock:
            if self._thread is not None and self._thread.is_alive():
                return
            self._stop_event.clear()
            self._wake_event.clear()
            self._thread = threading.Thread(target=self._run_loop, name="stats-collector", daemon=True)
            self._thread.start()

    def stop(self) -> None:
        """Stop background sampling, wake all SSE subscribers, and release native handles."""
        self._stop_event.set()
        self._wake_event.set()
        thread: Optional[threading.Thread]
        with self._lock:
            thread = self._thread
            for sub in list(self._metric_subscribers):
                self._push_nonblocking(sub, None)
            for sub in list(self._overview_subscribers):
                self._push_nonblocking(sub, None)
        if thread is not None and thread.is_alive():
            thread.join(timeout=3.0)
        close_fn = getattr(self.reader, "close", None)
        if callable(close_fn):
            close_fn()

    def _run_loop(self) -> None:
        while not self._stop_event.is_set():
            active = self.is_active
            wait_sec = self.config.interval if active else self.config.idle_interval
            woken = self._wake_event.wait(timeout=wait_sec)
            if self._stop_event.is_set():
                break
            if woken:
                self._wake_event.clear()
            try:
                self.collect_once(full=self.is_active)
            except Exception:
                LOGGER.exception("Unexpected error during metric collection tick")

    def latest_machine_payload(self) -> Dict[str, Any]:
        with self._lock:
            return dict(self._latest_machine)

    def latest_update_payload(self) -> Dict[str, Any]:
        with self._lock:
            return dict(self._latest_update)

    def subscribe_metrics(self) -> Tuple[str, queue.Queue[Optional[str]]]:
        """Return (initial_snapshot_sse_json, live_update_queue) and wake sampler immediately."""
        q: queue.Queue[Optional[str]] = queue.Queue(maxsize=4)
        with self._lock:
            was_idle = len(self._metric_subscribers) == 0
            initial = json.dumps({"snapshot": [self._latest_update]}, separators=(",", ":"))
            self._metric_subscribers.append(q)
        if was_idle:
            self._wake_event.set()
        return initial, q

    def unsubscribe_metrics(self, q: queue.Queue[Optional[str]]) -> None:
        with self._lock:
            if q in self._metric_subscribers:
                self._metric_subscribers.remove(q)

    def subscribe_overview(self) -> Tuple[str, queue.Queue[Optional[str]]]:
        """Return (initial_overview_snapshot_json, overview_update_queue)."""
        q: queue.Queue[Optional[str]] = queue.Queue(maxsize=4)
        with self._lock:
            initial = json.dumps({"machines": [self._latest_machine], "hosts": []}, separators=(",", ":"))
            self._overview_subscribers.append(q)
        return initial, q

    def unsubscribe_overview(self, q: queue.Queue[Optional[str]]) -> None:
        with self._lock:
            if q in self._overview_subscribers:
                self._overview_subscribers.remove(q)

    def collect_once(self, full: Optional[bool] = None) -> Dict[str, Any]:
        """Collect one telemetry tick, update caches, and broadcast to SSE clients.

        When full=False (idle mode), skips expensive /proc/<pid> process scans,
        hwmon/NVMe sensor reads, and GPU polling while keeping core CPU/RAM/Disk/Net
        telemetry fresh for menu bar status widgets.
        """
        do_full = True if full is None else full
        now = self._clock()
        elapsed = (now - self._prev_ts) if self._prev_ts is not None else 0.0

        cpu_stat = self.reader.read_cpu_stat()
        loadavg = self.reader.read_loadavg()
        uptime = self.reader.read_uptime()
        mem = self.reader.read_memory()
        mounts = self.reader.read_mounts()
        diskstats = self.reader.read_diskstats()
        net_counters = self.reader.read_network()
        freq_mhz = self.reader.read_cpu_frequency_mhz() if do_full else None

        if do_full and self.config.enable_sensors and (now - self._last_sensor_ts) >= self.config.sensor_interval:
            self._cached_sensors, self._cached_cpu_temp = self.reader.read_sensors()
            self._last_sensor_ts = now
        sensors_list = self._cached_sensors
        cpu_temp = self._cached_cpu_temp

        if do_full and self.config.enable_gpu and (now - self._last_gpu_ts) >= self.config.gpu_interval:
            self._cached_gpus = self.reader.read_gpus()
            self._last_gpu_ts = now

        # CPU utilization delta.
        cpu_usage = 0.0
        cpu_user = 0.0
        cpu_system = 0.0
        cpu_iowait = 0.0
        cpu_idle = 1.0
        per_core_usage: List[float] = []
        if cpu_stat is not None:
            if self._prev_cpu is not None:
                cpu_usage, cpu_user, cpu_system, cpu_iowait, cpu_idle = _compute_cpu_ratios(
                    self._prev_cpu.aggregate, cpu_stat.aggregate
                )
                if len(self._prev_cpu.per_core) == len(cpu_stat.per_core):
                    for prev_c, curr_c in zip(self._prev_cpu.per_core, cpu_stat.per_core):
                        per_core_usage.append(_compute_cpu_ratios(prev_c, curr_c)[0])
            else:
                per_core_usage = [0.0 for _ in cpu_stat.per_core]
            self._prev_cpu = cpu_stat

        cpu_entry: Dict[str, Any] = {
            "usage": cpu_usage,
            "user": cpu_user,
            "system": cpu_system,
            "iowait": cpu_iowait,
            "idle": cpu_idle,
        }
        if per_core_usage:
            cpu_entry["perCore"] = per_core_usage
        if freq_mhz is not None:
            cpu_entry["frequencyMHz"] = freq_mhz
        if loadavg is not None:
            cpu_entry["load1"] = loadavg.load1
            cpu_entry["load5"] = loadavg.load5
            cpu_entry["load15"] = loadavg.load15
        if cpu_temp is not None:
            cpu_entry["temperature"] = cpu_temp

        # GPU module.
        gpu_module: Optional[Dict[str, Any]] = None
        if self._cached_gpus:
            gpu_module = {}
            for g in self._cached_gpus:
                entry: Dict[str, Any] = {
                    "name": g.name,
                    "utilization": round(g.utilization, 4),
                }
                if g.memory_used is not None:
                    entry["memoryUsed"] = g.memory_used
                if g.memory_total is not None:
                    entry["memoryTotal"] = g.memory_total
                if g.temperature is not None:
                    entry["temperature"] = g.temperature
                if g.power_watts is not None:
                    entry["powerWatts"] = g.power_watts
                if g.power_limit_watts is not None:
                    entry["powerLimitWatts"] = g.power_limit_watts
                if g.fan_percent is not None:
                    entry["fanPercent"] = g.fan_percent
                gpu_module[g.id] = entry

        # Memory module.
        ram_module: Optional[Dict[str, Any]] = None
        ram_pct_str: Optional[str] = None
        if mem is not None:
            ram_module = {
                "total": mem.total,
                "used": mem.used,
                "free": mem.free,
                "available": mem.available,
                "cached": mem.cached,
                "buffers": mem.buffers,
                "swapTotal": mem.swap_total,
                "swapUsed": mem.swap_used,
            }
            if mem.pressure is not None:
                ram_module["pressure"] = round(mem.pressure, 4)
            if mem.total > 0:
                ram_pct_str = f"{round((mem.used / mem.total) * 100)}%"

        # Disk module (capacity + real-time I/O rates).
        disk_module: Dict[str, Any] = {}
        hardware_disks: List[Dict[str, Any]] = []
        for m in mounts:
            disk_entry: Dict[str, Any] = {
                "name": m.device,
                "mountPaths": [m.mount_point],
                "fileSystem": m.fs_type,
                "total": m.total,
                "used": m.used,
                "free": m.free,
            }
            io_curr = diskstats.get(m.block_name)
            io_prev = self._prev_disk.get(m.block_name)
            if io_curr is not None:
                disk_entry["readBytesPerSec"] = _compute_rate(
                    io_curr.read_bytes, io_prev.read_bytes if io_prev else None, elapsed
                )
                disk_entry["writeBytesPerSec"] = _compute_rate(
                    io_curr.write_bytes, io_prev.write_bytes if io_prev else None, elapsed
                )
            disk_module[m.id] = disk_entry
            hardware_disks.append({"id": m.id, "name": m.mount_point})
        self._prev_disk = diskstats

        # Network module.
        network_module: Dict[str, Any] = {}
        next_net: Dict[str, Tuple[int, int]] = {}
        for iface in net_counters:
            prev_pair = self._prev_net.get(iface.name)
            rx_rate = _compute_rate(iface.rx_bytes, prev_pair[0] if prev_pair else None, elapsed)
            tx_rate = _compute_rate(iface.tx_bytes, prev_pair[1] if prev_pair else None, elapsed)
            next_net[iface.name] = (iface.rx_bytes, iface.tx_bytes)
            net_entry: Dict[str, Any] = {
                "interface": iface.name,
                "rxBytesPerSec": rx_rate,
                "txBytesPerSec": tx_rate,
                "rxTotal": iface.rx_bytes,
                "txTotal": iface.tx_bytes,
                "up": iface.up,
            }
            if iface.ipv4:
                net_entry["ipv4"] = iface.ipv4
            if iface.speed_mbps is not None:
                net_entry["speedMbps"] = iface.speed_mbps
            network_module[iface.name] = net_entry
        self._prev_net = next_net

        # Sensors module.
        sensors_payload = [
            {
                "id": s.id,
                "name": s.name,
                "category": s.category,
                "value": s.value,
                "unit": s.unit,
            }
            for s in sensors_list
        ]

        # Top processes (active mode only; idle mode releases previous PID map).
        if do_full and self.config.enable_processes and self.config.top_processes > 0:
            self._cached_processes = self._collect_top_processes(now)
        elif not do_full:
            self._prev_procs = {}
            self._prev_procs_ts = None
        processes_payload = self._cached_processes

        # System summary metrics.
        system_metrics: Dict[str, Any] = {
            "kernel": self._static.kernel,
            "hostname": self._static.hostname,
        }
        if uptime is not None:
            system_metrics["uptimeSeconds"] = round(uptime, 1)
        if loadavg is not None:
            system_metrics["processesTotal"] = loadavg.procs_total
            system_metrics["processesRunning"] = loadavg.procs_running

        modules: Dict[str, Any] = {
            "cpu": {"0": cpu_entry},
            "system": system_metrics,
        }
        if gpu_module:
            modules["gpu"] = gpu_module
        if ram_module is not None:
            modules["ram"] = ram_module
        if disk_module:
            modules["disk"] = disk_module
        if network_module:
            modules["network"] = network_module
        if sensors_payload:
            modules["sensors"] = sensors_payload
        if processes_payload:
            modules["processes"] = processes_payload

        preview: Dict[str, Any] = {"cpu": f"{round(cpu_usage * 100)}%"}
        if ram_pct_str is not None:
            preview["ram"] = ram_pct_str

        update_payload: Dict[str, Any] = {
            "machineID": self.config.machine_id,
            "preview": preview,
            "modules": modules,
        }

        machine_payload: Dict[str, Any] = {
            "id": self.config.machine_id,
            "name": self.config.machine_name,
            "online": True,
            "groupID": None,
            "lastSeenTS": _utc_now_iso(),
            "details": {
                "system": {
                    "platform": "linux",
                    "model": self._static.model,
                    "os": {
                        "name": self._static.os_name,
                        "version": self._static.os_version,
                    },
                },
                "hardware": {
                    "disk": hardware_disks,
                },
            },
            "modules": modules,
        }

        self._prev_ts = now

        update_json = json.dumps(update_payload, separators=(",", ":"))
        should_push_overview = (now - self._last_overview_push_ts) >= self.config.idle_interval
        overview_json = (
            json.dumps(machine_payload, separators=(",", ":"))
            if should_push_overview
            else None
        )

        with self._lock:
            self._latest_update = update_payload
            self._latest_machine = machine_payload
            for sub in list(self._metric_subscribers):
                self._push_nonblocking(sub, update_json)
            if overview_json is not None:
                self._last_overview_push_ts = now
                for sub in list(self._overview_subscribers):
                    self._push_nonblocking(sub, overview_json)

        return update_payload

    def _collect_top_processes(self, now: float) -> List[Dict[str, Any]]:
        curr_procs = self.reader.read_processes()
        clk_tck = max(1, self.reader.clock_ticks)
        max_gap = max(10.0, self.config.interval * 5.0)
        proc_elapsed = (now - self._prev_procs_ts) if self._prev_procs_ts is not None else 0.0
        use_prev = 0.0 < proc_elapsed <= max_gap

        ranked: List[Tuple[float, int, ProcessSample]] = []
        for pid, proc in curr_procs.items():
            prev = self._prev_procs.get(pid) if use_prev else None
            cpu_pct = 0.0
            if prev is not None and proc.cpu_jiffies >= prev.cpu_jiffies:
                delta_sec = (proc.cpu_jiffies - prev.cpu_jiffies) / clk_tck
                cpu_pct = round((delta_sec / proc_elapsed) * 100.0, 1)
            ranked.append((cpu_pct, proc.memory_bytes, proc))

        self._prev_procs = curr_procs
        self._prev_procs_ts = now
        ranked.sort(key=lambda item: (item[0], item[1]), reverse=True)

        return [
            {
                "pid": proc.pid,
                "name": proc.name,
                "cpu": cpu_pct,
                "memoryBytes": proc.memory_bytes,
                "state": proc.state,
            }
            for cpu_pct, _, proc in ranked[: self.config.top_processes]
        ]

    @staticmethod
    def _push_nonblocking(q: queue.Queue[Optional[str]], item: Optional[str]) -> None:
        try:
            q.put_nowait(item)
        except queue.Full:
            try:
                q.get_nowait()
            except queue.Empty:
                pass
            try:
                q.put_nowait(item)
            except queue.Full:
                pass
