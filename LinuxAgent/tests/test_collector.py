"""Unit tests for MetricCollector delta math, counter regression, and pub/sub."""

import unittest
from typing import Dict, List, Optional, Tuple

from stats_agent.collector import MetricCollector
from stats_agent.config import AgentConfig
from stats_agent.procfs import (
    CpuStatSample,
    CpuTicks,
    DiskIoCounter,
    GpuReading,
    LoadAverage,
    MemorySample,
    MountSample,
    NetInterfaceCounter,
    ProcessSample,
    SensorReading,
    StaticSystemInfo,
)


class FakeProcReader:
    """Deterministic fake LinuxProcReader for testing delta calculations."""

    def __init__(self) -> None:
        self.clock_ticks = 100
        self.step = 0
        self.calls: Dict[str, int] = {
            "freq": 0,
            "sensors": 0,
            "gpus": 0,
            "processes": 0,
            "close": 0,
        }

    def close(self) -> None:
        self.calls["close"] += 1

    def read_static_info(self, machine_name: Optional[str] = None) -> StaticSystemInfo:
        return StaticSystemInfo(
            hostname=machine_name or "devbox",
            os_name="Ubuntu",
            os_version="24.04",
            kernel="6.8.0-generic",
            arch="x86_64",
            model="Dev Workstation",
            cpu_name="AMD Ryzen 9",
            physical_cores=2,
            logical_cores=2,
        )

    def read_cpu_stat(self) -> Optional[CpuStatSample]:
        if self.step == 0:
            agg = CpuTicks(100, 0, 50, 850, 0, 0, 0, 0)
            c0 = CpuTicks(50, 0, 25, 425, 0, 0, 0, 0)
            c1 = CpuTicks(50, 0, 25, 425, 0, 0, 0, 0)
        else:
            # +200 user, +50 system, +50 iowait, +700 idle = 1000 ticks -> usage=0.25
            agg = CpuTicks(300, 0, 100, 1550, 50, 0, 0, 0)
            c0 = CpuTicks(200, 0, 50, 675, 25, 0, 0, 0)
            c1 = CpuTicks(100, 0, 50, 875, 25, 0, 0, 0)
        return CpuStatSample(aggregate=agg, per_core=[c0, c1])

    def read_cpu_frequency_mhz(self) -> Optional[float]:
        self.calls["freq"] += 1
        return 3800.0

    def read_loadavg(self) -> Optional[LoadAverage]:
        return LoadAverage(1.5, 1.1, 0.9, 2, 320)

    def read_uptime(self) -> Optional[float]:
        return 86400.0 + self.step * 2.0

    def read_memory(self) -> Optional[MemorySample]:
        return MemorySample(
            total=16_000_000_000,
            used=8_000_000_000,
            free=4_000_000_000,
            available=8_000_000_000,
            cached=3_500_000_000,
            buffers=500_000_000,
            swap_total=4_000_000_000,
            swap_used=500_000_000,
            pressure=0.02,
        )

    def read_mounts(self) -> List[MountSample]:
        return [
            MountSample(
                id="/",
                device="/dev/nvme0n1p2",
                block_name="nvme0n1p2",
                mount_point="/",
                fs_type="ext4",
                total=500_000_000_000,
                used=200_000_000_000,
                free=280_000_000_000,
            )
        ]

    def read_diskstats(self) -> Dict[str, DiskIoCounter]:
        if self.step == 0:
            return {"nvme0n1p2": DiskIoCounter(read_bytes=10_000, write_bytes=20_000)}
        if self.step == 1:
            return {"nvme0n1p2": DiskIoCounter(read_bytes=14_000, write_bytes=28_000)}
        # Step 2 tests counter regression (reset to smaller value).
        return {"nvme0n1p2": DiskIoCounter(read_bytes=1_000, write_bytes=2_000)}

    def read_network(self) -> List[NetInterfaceCounter]:
        rx = 1_000_000 if self.step == 0 else 3_000_000
        tx = 500_000 if self.step == 0 else 1_500_000
        return [
            NetInterfaceCounter(
                name="eth0",
                rx_bytes=rx,
                tx_bytes=tx,
                up=True,
                speed_mbps=1000,
                ipv4="10.0.0.10",
            )
        ]

    def read_sensors(self) -> Tuple[List[SensorReading], Optional[float]]:
        self.calls["sensors"] += 1
        return (
            [SensorReading(id="hwmon0:temp1", name="CPU Tctl", category="temperature", value=55.0, unit="C")],
            55.0,
        )

    def read_gpus(self) -> List[GpuReading]:
        self.calls["gpus"] += 1
        return [
            GpuReading(
                id="nvidia-0",
                name="RTX 4090",
                utilization=0.5,
                memory_used=4_000_000_000,
                memory_total=24_000_000_000,
                temperature=60.0,
                power_watts=180.0,
                power_limit_watts=450.0,
                fan_percent=40.0,
            )
        ]

    def read_processes(self) -> Dict[int, ProcessSample]:
        self.calls["processes"] += 1
        j = 100 if self.step == 0 else 250
        return {
            101: ProcessSample(pid=101, name="rustc", state="R", cpu_jiffies=j, memory_bytes=1_000_000_000),
            102: ProcessSample(pid=102, name="python3", state="S", cpu_jiffies=10, memory_bytes=200_000_000),
        }


class MetricCollectorTests(unittest.TestCase):
    def test_delta_rates_and_regression(self) -> None:
        now = [100.0]
        reader = FakeProcReader()
        cfg = AgentConfig(machine_id="test-linux-1", machine_name="devbox", interval=2.0)
        collector = MetricCollector(cfg, reader=reader, clock=lambda: now[0])  # type: ignore[arg-type]

        # Tick 1 at t=102.0 (elapsed = 2.0s)
        reader.step = 1
        now[0] = 102.0
        update = collector.collect_once()

        self.assertEqual(update["machineID"], "test-linux-1")
        self.assertEqual(update["preview"]["cpu"], "25%")
        self.assertEqual(update["preview"]["ram"], "50%")

        cpu = update["modules"]["cpu"]["0"]
        self.assertAlmostEqual(cpu["usage"], 0.25)
        self.assertAlmostEqual(cpu["user"], 0.20)
        self.assertAlmostEqual(cpu["system"], 0.05)
        self.assertAlmostEqual(cpu["iowait"], 0.05)
        self.assertEqual(cpu["temperature"], 55.0)
        self.assertEqual(len(cpu["perCore"]), 2)

        disk = update["modules"]["disk"]["/"]
        self.assertAlmostEqual(disk["readBytesPerSec"], 2000.0)
        self.assertAlmostEqual(disk["writeBytesPerSec"], 4000.0)

        net = update["modules"]["network"]["eth0"]
        self.assertAlmostEqual(net["rxBytesPerSec"], 1_000_000.0)
        self.assertAlmostEqual(net["txBytesPerSec"], 500_000.0)
        self.assertEqual(net["ipv4"], "10.0.0.10")

        procs = update["modules"]["processes"]
        self.assertEqual(procs[0]["name"], "rustc")
        # 150 jiffies / 100 clk_tck / 2.0s * 100 = 75.0%
        self.assertAlmostEqual(procs[0]["cpu"], 75.0)

        # Tick 2: disk counter regresses -> rate must clamp to 0.0 cleanly.
        reader.step = 2
        now[0] = 104.0
        update2 = collector.collect_once()
        self.assertEqual(update2["modules"]["disk"]["/"]["readBytesPerSec"], 0.0)
        self.assertEqual(update2["modules"]["disk"]["/"]["writeBytesPerSec"], 0.0)

    def test_subscriber_backpressure_drops_oldest(self) -> None:
        now = [100.0]
        reader = FakeProcReader()
        cfg = AgentConfig(machine_id="test-linux-2", machine_name="devbox")
        collector = MetricCollector(cfg, reader=reader, clock=lambda: now[0])  # type: ignore[arg-type]

        initial, sub = collector.subscribe_metrics()
        self.assertIn("snapshot", initial)
        for i in range(10):
            now[0] += 1.0
            collector.collect_once()
        # Queue is bounded (maxsize=4) and never blocked collect_once.
        self.assertLessEqual(sub.qsize(), 4)
        collector.unsubscribe_metrics(sub)

    def test_idle_mode_skips_heavy_subsystems_and_resets_proc_baseline(self) -> None:
        now = [100.0]
        reader = FakeProcReader()
        cfg = AgentConfig(
            machine_id="test-idle",
            machine_name="devbox",
            interval=1.0,
            idle_interval=5.0,
            gpu_interval=2.0,
            sensor_interval=3.0,
        )
        collector = MetricCollector(cfg, reader=reader, clock=lambda: now[0])  # type: ignore[arg-type]
        # Startup baseline ran once.
        self.assertEqual(reader.calls["sensors"], 1)
        self.assertEqual(reader.calls["gpus"], 1)
        self.assertEqual(reader.calls["processes"], 1)
        self.assertEqual(reader.calls["freq"], 1)

        # Idle ticks must NOT poll processes, sensors, GPUs, or CPU frequency.
        for _ in range(3):
            now[0] += 5.0
            collector.collect_once(full=False)
        self.assertEqual(reader.calls["sensors"], 1)
        self.assertEqual(reader.calls["gpus"], 1)
        self.assertEqual(reader.calls["processes"], 1)
        self.assertEqual(reader.calls["freq"], 1)

        # Active tick right after idle re-establishes process baseline (0% instead of stale spike)
        # and refreshes throttled sensors/GPUs.
        reader.step = 1
        now[0] += 1.0
        active_1 = collector.collect_once(full=True)
        self.assertEqual(reader.calls["sensors"], 2)
        self.assertEqual(reader.calls["gpus"], 2)
        self.assertEqual(reader.calls["processes"], 2)
        self.assertEqual(active_1["modules"]["processes"][0]["cpu"], 0.0)

        # Next active tick 1s later: sensor_interval=3.0s and gpu_interval=2.0s must throttle both!
        now[0] += 1.0
        collector.collect_once(full=True)
        self.assertEqual(reader.calls["sensors"], 2)
        self.assertEqual(reader.calls["gpus"], 2)
        self.assertEqual(reader.calls["processes"], 3)

        collector.stop()
        self.assertEqual(reader.calls["close"], 1)

    def test_subscribe_metrics_wakes_idle_collector_immediately(self) -> None:
        reader = FakeProcReader()
        cfg = AgentConfig(
            machine_id="test-wake",
            machine_name="devbox",
            interval=0.25,
            idle_interval=60.0,
        )
        collector = MetricCollector(cfg, reader=reader)  # type: ignore[arg-type]
        collector.start()
        try:
            self.assertFalse(collector.is_active)
            _, sub = collector.subscribe_metrics()
            self.assertTrue(collector.is_active)
            # Despite idle_interval=60s, wakeup triggers an immediate live update well under 1s.
            item = sub.get(timeout=1.5)
            self.assertIsNotNone(item)
            collector.unsubscribe_metrics(sub)
        finally:
            collector.stop()


if __name__ == "__main__":
    unittest.main()
