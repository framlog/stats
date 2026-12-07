"""Unit tests for procfs/sysfs parsers and readers."""

import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from stats_agent.procfs import (
    LinuxProcReader,
    parse_cpuinfo,
    parse_diskstats,
    parse_loadavg,
    parse_meminfo,
    parse_net_dev,
    parse_nvidia_smi_csv,
    parse_os_release,
    parse_proc_pid_stat,
    parse_proc_stat,
    parse_psi_some_avg10,
)


class ProcfsParserTests(unittest.TestCase):
    def test_parse_os_release(self) -> None:
        raw = 'NAME="Ubuntu"\nVERSION_ID="24.04"\nPRETTY_NAME="Ubuntu 24.04.4 LTS"\n'
        self.assertEqual(parse_os_release(raw), ("Ubuntu", "24.04"))

    def test_parse_cpuinfo_physical_and_logical(self) -> None:
        raw = (
            "processor\t: 0\n"
            "model name\t: AMD Ryzen 9 7950X\n"
            "physical id\t: 0\n"
            "core id\t\t: 0\n\n"
            "processor\t: 1\n"
            "model name\t: AMD Ryzen 9 7950X\n"
            "physical id\t: 0\n"
            "core id\t\t: 0\n\n"
            "processor\t: 2\n"
            "model name\t: AMD Ryzen 9 7950X\n"
            "physical id\t: 0\n"
            "core id\t\t: 1\n"
        )
        name, phys, log = parse_cpuinfo(raw)
        self.assertEqual(name, "AMD Ryzen 9 7950X")
        self.assertEqual(phys, 2)
        self.assertEqual(log, 3)

    def test_parse_proc_stat(self) -> None:
        raw = (
            "cpu  100 10 50 800 20 5 15 0 0 0\n"
            "cpu0 60 5 30 400 10 2 8 0 0 0\n"
            "cpu1 40 5 20 400 10 3 7 0 0 0\n"
            "intr 12345\n"
        )
        sample = parse_proc_stat(raw)
        self.assertIsNotNone(sample)
        assert sample is not None
        self.assertEqual(sample.aggregate.total, 1000)
        self.assertEqual(len(sample.per_core), 2)
        self.assertEqual(sample.per_core[0].user, 60)
        self.assertEqual(sample.per_core[1].system, 20)

    def test_parse_loadavg(self) -> None:
        la = parse_loadavg("1.25 0.90 0.75 3/512 9988\n")
        self.assertIsNotNone(la)
        assert la is not None
        self.assertAlmostEqual(la.load1, 1.25)
        self.assertAlmostEqual(la.load5, 0.90)
        self.assertAlmostEqual(la.load15, 0.75)
        self.assertEqual(la.procs_running, 3)
        self.assertEqual(la.procs_total, 512)

    def test_parse_meminfo_and_psi(self) -> None:
        meminfo = (
            "MemTotal:       16384000 kB\n"
            "MemFree:         2000000 kB\n"
            "MemAvailable:    8192000 kB\n"
            "Buffers:          500000 kB\n"
            "Cached:          4000000 kB\n"
            "SReclaimable:     500000 kB\n"
            "SwapTotal:       4096000 kB\n"
            "SwapFree:        3096000 kB\n"
        )
        psi = "some avg10=12.50 avg60=5.00 avg300=1.00 total=1000\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n"
        sample = parse_meminfo(meminfo, psi_content=psi)
        self.assertIsNotNone(sample)
        assert sample is not None
        self.assertEqual(sample.total, 16384000 * 1024)
        self.assertEqual(sample.used, 8192000 * 1024)
        self.assertEqual(sample.cached, 4500000 * 1024)
        self.assertEqual(sample.swap_used, 1000000 * 1024)
        self.assertAlmostEqual(sample.pressure or 0.0, 0.125)
        self.assertAlmostEqual(parse_psi_some_avg10(psi) or 0.0, 0.125)

    def test_parse_diskstats(self) -> None:
        raw = " 259       0 nvme0n1 100 0 2000 50 300 0 4000 80 0 100 130\n"
        stats = parse_diskstats(raw)
        self.assertIn("nvme0n1", stats)
        self.assertEqual(stats["nvme0n1"].read_bytes, 2000 * 512)
        self.assertEqual(stats["nvme0n1"].write_bytes, 4000 * 512)

    def test_parse_net_dev(self) -> None:
        raw = (
            "Inter-|   Receive                                                |  Transmit\n"
            " face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets\n"
            "    lo: 100 1 0 0 0 0 0 0 100 1 0 0 0 0 0 0\n"
            "enp9s0: 500000 10 0 0 0 0 0 0 250000 8 0 0 0 0 0 0\n"
        )
        devs = parse_net_dev(raw)
        self.assertEqual(devs["enp9s0"], (500000, 250000))

    def test_parse_nvidia_smi_csv(self) -> None:
        csv_text = "0, NVIDIA GeForce RTX 4090, 64, 10240, 24564, 67, 290.5, 450.0, 52\n1, Tesla T4, 10, 512, 15360, 40, 25.0, 70.0, [N/A]\n"
        gpus = parse_nvidia_smi_csv(csv_text)
        self.assertEqual(len(gpus), 2)
        self.assertEqual(gpus[0].id, "nvidia-0")
        self.assertAlmostEqual(gpus[0].utilization, 0.64)
        self.assertEqual(gpus[0].memory_used, 10240 * 1024 * 1024)
        self.assertEqual(gpus[0].fan_percent, 52.0)
        self.assertIsNone(gpus[1].fan_percent)

    def test_parse_proc_pid_stat_with_parens_and_spaces(self) -> None:
        stat = "4242 (Web Content (1)) R 1 4242 4242 0 -1 4194304 100 0 0 0 320 80 0 0 20 0 4 0 100 500000 200 18446744073709551615"
        statm = "1000 250 100 1 0 150 0"
        proc = parse_proc_pid_stat(stat, statm, page_size=4096)
        self.assertIsNotNone(proc)
        assert proc is not None
        self.assertEqual(proc.pid, 4242)
        self.assertEqual(proc.name, "Web Content (1)")
        self.assertEqual(proc.state, "R")
        self.assertEqual(proc.cpu_jiffies, 400)
        self.assertEqual(proc.memory_bytes, 250 * 4096)

        # Without statm (single-file fast path), RSS comes from field 24 (200 pages).
        proc_stat_only = parse_proc_pid_stat(stat, None, page_size=4096)
        self.assertIsNotNone(proc_stat_only)
        assert proc_stat_only is not None
        self.assertEqual(proc_stat_only.memory_bytes, 200 * 4096)

    def test_read_processes_without_statm_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pid_dir = root / "proc" / "1234"
            pid_dir.mkdir(parents=True)
            (pid_dir / "stat").write_text(
                "1234 (cargo build) R 1 1234 1234 0 -1 0 0 0 0 0 50 25 0 0 20 0 1 0 10 0 512 0\n",
                encoding="utf-8",
            )
            reader = LinuxProcReader(proc_root=str(root / "proc"), sys_root=str(root / "sys"), etc_root=str(root / "etc"))
            procs = reader.read_processes()
            self.assertIn(1234, procs)
            self.assertEqual(procs[1234].name, "cargo build")
            self.assertEqual(procs[1234].cpu_jiffies, 75)
            self.assertGreater(procs[1234].memory_bytes, 0)

    def test_hwmon_and_amd_drm_synthetic_sysfs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            hwmon = root / "sys" / "class" / "hwmon" / "hwmon0"
            hwmon.mkdir(parents=True)
            (hwmon / "name").write_text("k10temp\n", encoding="utf-8")
            (hwmon / "temp1_label").write_text("Tctl\n", encoding="utf-8")
            (hwmon / "temp1_input").write_text("58500\n", encoding="utf-8")
            (hwmon / "fan1_input").write_text("1450\n", encoding="utf-8")
            (hwmon / "power1_average").write_text("45200000\n", encoding="utf-8")

            drm = root / "sys" / "class" / "drm" / "card1" / "device"
            drm.mkdir(parents=True)
            (drm / "vendor").write_text("0x1002\n", encoding="utf-8")
            (drm / "gpu_busy_percent").write_text("37\n", encoding="utf-8")
            (drm / "mem_info_vram_used").write_text("1073741824\n", encoding="utf-8")
            (drm / "mem_info_vram_total").write_text("8589934592\n", encoding="utf-8")
            drm_hwmon = drm / "hwmon" / "hwmon9"
            drm_hwmon.mkdir(parents=True)
            (drm_hwmon / "temp1_input").write_text("51000\n", encoding="utf-8")
            (drm_hwmon / "power1_average").write_text("32500000\n", encoding="utf-8")

            reader = LinuxProcReader(
                proc_root=str(root / "proc"),
                sys_root=str(root / "sys"),
                etc_root=str(root / "etc"),
            )
            sensors, cpu_temp = reader.read_sensors()
            self.assertEqual(cpu_temp, 58.5)
            categories = {s.category for s in sensors}
            self.assertEqual(categories, {"temperature", "fan", "power"})

            gpus = reader._read_amd_drm_gpus()
            self.assertEqual(len(gpus), 1)
            self.assertAlmostEqual(gpus[0].utilization, 0.37)
            self.assertEqual(gpus[0].temperature, 51.0)
            self.assertEqual(gpus[0].power_watts, 32.5)

    def test_read_mounts_filters_efi_and_deduplicates_devices(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            proc = root / "proc"
            proc.mkdir(parents=True)
            (proc / "mounts").write_text(
                "\n".join(
                    [
                        "/dev/nvme0n1p6 / ext4 rw 0 0",
                        "/dev/nvme0n1p6 /var/bind-dup ext4 rw 0 0",
                        "/dev/nvme0n1p1 /boot/efi vfat rw 0 0",
                        "/dev/nvme0n1p1 /efi vfat rw 0 0",
                        "/dev/nvme0n1p7 /home ext4 rw 0 0",
                        "tmpfs /tmp tmpfs rw 0 0",
                        "/dev/loop0 /snap/core22 squashfs ro 0 0",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            fake_stat = SimpleNamespace(f_blocks=1000, f_frsize=4096, f_bfree=600, f_bavail=550)
            reader = LinuxProcReader(proc_root=str(proc), sys_root=str(root / "sys"), etc_root=str(root / "etc"))
            with patch("stats_agent.procfs.os.path.realpath", side_effect=lambda p: p), patch(
                "stats_agent.procfs.os.statvfs", return_value=fake_stat
            ):
                mounts = reader.read_mounts()
            self.assertEqual([m.mount_point for m in mounts], ["/", "/home"])
            self.assertEqual(mounts[0].total, 1000 * 4096)
            self.assertEqual(mounts[0].used, 400 * 4096)


if __name__ == "__main__":
    unittest.main()
