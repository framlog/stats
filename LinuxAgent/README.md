# Stats Linux Agent (`stats-agent`)

Lightweight, zero-dependency Linux telemetry daemon (Python 3.12+) designed to stream live system metrics directly to the macOS **Stats** app via the extended **Remote** module — no cloud account required. Supports both `.toml` and `.json` configuration files via stdlib `tomllib`/`json`.

## Architecture

```
Linux Dev Machine (stats-agent)                 macOS (Stats / Modules/Remote)
┌──────────────────────────────────┐            ┌──────────────────────────────────────┐
│ procfs.py (/proc, /sys, statvfs, │            │ RemoteNodeStore (Store + Keychain)   │
│            hwmon, DRM, nvidia)   │            │ DirectNodesController (/overview/sse)│
│              │                   │            │              │                       │
│ collector.py (1s delta sampler   │  HTTP+SSE  │ DataReader (Cloud + Direct merge)    │
│               + bounded pub/sub) │ ─────────> │              │                       │
│              │                   │  Bearer    │ Popup (on-demand /machine/sse +      │
│ server.py (HTTP/1.1 + SSE + TLS) │            │        expandable rich telemetry)    │
└──────────────────────────────────┘            └──────────────────────────────────────┘
```

### Design Principles (*A Philosophy of Software Design*)

- **Deep modules & information hiding**: `procfs.py` isolates every Linux kernel/sysfs quirk (mount octal unescaping, bind-mount deduplication, `/proc/<pid>/stat` process names with parentheses, NVIDIA + AMD DRM GPUs, hwmon/thermal fallback); `collector.py` encapsulates monotonic-time delta math, counter-regression clamping, and drop-oldest SSE fan-out; `Modules/Remote/direct.swift` owns URL normalization, Keychain token storage, health probing, and direct-node lifecycle.
- **General-purpose transport**: `RemoteEventStream` and `RemoteMachineStream` accept a `RemoteAuthStrategy` (`.systemStats` or `.bearer(token)`) and optional `baseURL`, reusing the exact same SSE parser and exponential-backoff reconnect logic for both cloud and self-hosted Linux machines.
- **Backward-compatible superset protocol**: `stats-agent` speaks the same `/v1/machine`, `/v1/overview/sse`, and `/v1/machine/sse` wire format as `Modules/Remote`, adding rich optional fields (`perCore`, `load1/5/15`, `frequencyMHz`, `swap`, `pressure`, GPU VRAM/temp/power/fan, disk R/W I/O, network interfaces, hwmon sensors, uptime, top processes) without breaking existing System Stats cloud payloads.
- **Define errors out of existence**: Missing sensors, vanishing PIDs, absent GPUs, or counter resets produce safe empty/zero readings rather than crashing the daemon or breaking streams.

## Collected Metrics

- **CPU**: total / user / system / iowait / idle usage, per-core utilization, average frequency, 1/5/15m load averages, primary CPU temperature.
- **Memory**: total / used / available / free / cached / buffers, swap used/total, PSI memory pressure (`/proc/pressure/memory`).
- **GPU**: NVIDIA (in-process `libnvidia-ml.so.1` NVML via `ctypes` with `nvidia-smi` fallback) and AMD (`amdgpu` DRM sysfs) — utilization, VRAM used/total, temperature, power draw & limit, fan speed.
- **Disk**: real mounted filesystems (deduplicated, pseudo-fs filtered) with used/total/free space plus real-time read/write bytes/sec from `/proc/diskstats`.
- **Network**: active interfaces with IPv4, link speed, real-time download/upload speed, cumulative bytes from `/proc/net/dev`.
- **Sensors**: `/sys/class/hwmon` temperatures, fan RPMs, and power meters (with `/sys/class/thermal` fallback), throttled to `--sensor-interval` (default 3s) and paused when idle.
- **System & Processes**: OS distro/version, kernel, uptime, process counts, and top N processes by CPU & RSS via single-open `/proc/<pid>/stat` reads (active mode only; zero `ps`/`top` forks).
- **Adaptive Idle/Active Cadence**: automatically drops to `--idle-interval` (default 5s, skipping process/hwmon/GPU polls) when no `/v1/machine/sse` popup is open, and wakes immediately when opened.

## Quick Start on Linux

### Option 1: Install as a persistent `systemd` user service (Recommended)

```bash
cd LinuxAgent
./install.sh --host 0.0.0.0 --port 9108 --name "$(hostname)"
# Keep the service running after SSH logout:
sudo loginctl enable-linger "$USER"
```

When binding to a non-loopback address without `--no-token`, `install.sh` automatically generates a random Bearer token stored at `~/.config/stats-agent/token` (`chmod 600`) and prints it for pasting into Stats.

### Option 2: Loopback + SSH Tunnel (zero open ports)

On the Linux dev machine:

```bash
./LinuxAgent/stats-agent --host 127.0.0.1 --port 9108
```

On macOS:

```bash
ssh -fNL 9108:127.0.0.1:9108 user@your-linux-devbox
```

Then add `http://127.0.0.1:9108` in **Stats → Remote → Direct**.

### Option 3: Tailscale / LAN with Bearer Token (and optional TLS)

```bash
./LinuxAgent/stats-agent \
  --host 0.0.0.0 \
  --port 9108 \
  --token "your-secret-token" \
  --tls-cert /path/to/cert.pem \
  --tls-key /path/to/key.pem
```

## Setup in macOS Stats

1. Build and run **Stats** from `Stats.xcodeproj`.
2. Open **Settings → Remote** and enable the **Remote** module (optionally enable the `state` dot or `text` summary widget for the menu bar).
3. Go to the **Direct** tab, enter:
   - **Name**: e.g. `Linux Dev Box`
   - **Endpoint URL**: e.g. `http://192.168.1.50:9108` (or `http://127.0.0.1:9108`)
   - **Bearer token**: token printed by `install.sh` (stored in macOS Keychain, never exported in UserDefaults)
   - **Group**: optional group name (e.g. `Linux`)
4. Click **Test** to verify connectivity & auth, then click **Add node**.
5. Click the Remote icon in your macOS menu bar — click the machine header to expand/collapse the full live metrics drawer.

## HTTP / SSE API

All endpoints check `Authorization: Bearer <token>` (constant-time comparison) when a token is configured.

| Endpoint | Format | Purpose |
| :--- | :--- | :--- |
| `GET /v1/health` | JSON | Health, auth verification, OS/kernel metadata |
| `GET /v1/machine` | JSON | `[RemoteMachine]` metadata and latest metrics |
| `GET /v1/metrics` | JSON | Latest `RemoteMachineUpdate` payload |
| `GET /v1/overview/sse` | SSE | Background online/offline status & periodic `machine.updated` |
| `GET /v1/machine/sse` | SSE | High-frequency live telemetry stream (`snapshot` + per-tick updates) |

## Running Tests

```bash
python3 -m unittest discover -s LinuxAgent/tests -t LinuxAgent -v
```
