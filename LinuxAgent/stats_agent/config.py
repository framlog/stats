"""Configuration loading and persistent machine identity for stats-agent.

Design notes (APOSD):
- Single deep module responsible for resolving configuration from CLI flags,
  environment variables, optional TOML/JSON config file, and sane defaults.
- Callers receive an immutable, slotted AgentConfig with all invariants validated.
"""

from __future__ import annotations

import json
import os
import socket
import tomllib
import uuid
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path
from typing import Any


DEFAULT_HOST = "127.0.0.1"
DEFAULT_PORT = 9108
DEFAULT_INTERVAL = 1.0
DEFAULT_IDLE_INTERVAL = 5.0
DEFAULT_GPU_INTERVAL = 2.0
DEFAULT_SENSOR_INTERVAL = 3.0
DEFAULT_TOP_PROCESSES = 8
DEFAULT_STATE_DIR = Path.home() / ".local" / "share" / "stats-agent"


@dataclass(frozen=True, slots=True)
class AgentConfig:
    """Validated, immutable runtime configuration for the Linux monitoring agent."""

    host: str = DEFAULT_HOST
    port: int = DEFAULT_PORT
    interval: float = DEFAULT_INTERVAL
    idle_interval: float = DEFAULT_IDLE_INTERVAL
    gpu_interval: float = DEFAULT_GPU_INTERVAL
    sensor_interval: float = DEFAULT_SENSOR_INTERVAL
    top_processes: int = DEFAULT_TOP_PROCESSES
    token: str | None = None
    machine_id: str = ""
    machine_name: str = ""
    tls_cert: str | None = None
    tls_key: str | None = None
    enable_gpu: bool = True
    enable_processes: bool = True
    enable_sensors: bool = True
    proc_root: str = "/proc"
    sys_root: str = "/sys"
    etc_root: str = "/etc"


def resolve_machine_id(
    explicit_id: str | None = None,
    etc_root: str = "/etc",
    state_dir: Path = DEFAULT_STATE_DIR,
) -> str:
    """Return a deterministic, stable machine identifier.

    Precedence:
    1. Explicit ID provided via CLI/env/config.
    2. Deterministic UUIDv5 derived from /etc/machine-id (or /var/lib/dbus/machine-id).
    3. Cached random UUIDv4 persisted under state_dir/machine-id.
    4. Ephemeral UUIDv4 fallback if filesystem is read-only.
    """
    if explicit_id and explicit_id.strip():
        return explicit_id.strip()

    for candidate in (Path(etc_root) / "machine-id", Path("/var/lib/dbus/machine-id")):
        try:
            raw = candidate.read_text(encoding="utf-8").strip()
            if raw:
                return str(uuid.uuid5(uuid.NAMESPACE_DNS, f"stats-linux-agent:{raw}"))
        except OSError:
            continue

    id_file = state_dir / "machine-id"
    try:
        if id_file.exists():
            raw = id_file.read_text(encoding="utf-8").strip()
            if raw:
                return raw
        generated = str(uuid.uuid4())
        state_dir.mkdir(parents=True, exist_ok=True)
        id_file.write_text(generated + "\n", encoding="utf-8")
        return generated
    except OSError:
        return str(uuid.uuid4())


def _parse_bool(value: Any, default: bool) -> bool:
    match value:
        case None:
            return default
        case bool():
            return value
        case int() | float():
            return bool(value)
        case str():
            match value.strip().lower():
                case "1" | "true" | "yes" | "on":
                    return True
                case "0" | "false" | "no" | "off":
                    return False
                case _:
                    return default
        case _:
            return default


def _load_config_file(path: str | None) -> dict[str, Any]:
    if not path:
        return {}
    file_path = Path(path)
    if file_path.suffix.lower() == ".toml":
        with file_path.open("rb") as fh:
            data = tomllib.load(fh)
    else:
        with file_path.open("r", encoding="utf-8") as fh:
            data = json.load(fh)
    if not isinstance(data, dict):
        raise ValueError(f"Config file must contain a mapping/object: {path}")
    return data


def load_config(
    cli_overrides: Mapping[str, Any] | None = None,
    env: Mapping[str, str] | None = None,
    config_path: str | None = None,
    state_dir: Path = DEFAULT_STATE_DIR,
) -> AgentConfig:
    """Merge config_file (TOML/JSON) < environment < CLI overrides into a validated AgentConfig."""
    env_map = env if env is not None else os.environ
    cli_map = cli_overrides or {}

    resolved_config_path = (
        config_path
        or cli_map.get("config")
        or env_map.get("STATS_AGENT_CONFIG")
    )
    file_cfg = _load_config_file(resolved_config_path)

    def pick(key: str, env_key: str, default: Any) -> Any:
        if key in cli_map and cli_map[key] is not None:
            return cli_map[key]
        if env_key in env_map and env_map[env_key] != "":
            return env_map[env_key]
        if key in file_cfg and file_cfg[key] is not None:
            return file_cfg[key]
        return default

    host = str(pick("host", "STATS_AGENT_HOST", DEFAULT_HOST)).strip() or DEFAULT_HOST
    port = int(pick("port", "STATS_AGENT_PORT", DEFAULT_PORT))
    if not (1 <= port <= 65535):
        raise ValueError(f"port must be in 1..65535, got {port}")

    interval = float(pick("interval", "STATS_AGENT_INTERVAL", DEFAULT_INTERVAL))
    if interval < 0.25:
        raise ValueError(f"interval must be >= 0.25s, got {interval}")

    idle_interval = float(pick("idle_interval", "STATS_AGENT_IDLE_INTERVAL", DEFAULT_IDLE_INTERVAL))
    if idle_interval < interval:
        idle_interval = interval

    gpu_interval = float(pick("gpu_interval", "STATS_AGENT_GPU_INTERVAL", DEFAULT_GPU_INTERVAL))
    if gpu_interval < 0.5:
        gpu_interval = 0.5

    sensor_interval = float(pick("sensor_interval", "STATS_AGENT_SENSOR_INTERVAL", DEFAULT_SENSOR_INTERVAL))
    if sensor_interval < 0.5:
        sensor_interval = 0.5

    top_processes = int(pick("top_processes", "STATS_AGENT_TOP_PROCESSES", DEFAULT_TOP_PROCESSES))
    if top_processes < 0:
        top_processes = 0

    raw_token = pick("token", "STATS_AGENT_TOKEN", None)
    token = str(raw_token).strip() if raw_token is not None else None
    if token == "":
        token = None

    token_file = pick("token_file", "STATS_AGENT_TOKEN_FILE", None)
    if token is None and token_file:
        token_text = Path(str(token_file)).read_text(encoding="utf-8").strip()
        if token_text:
            token = token_text

    tls_cert = pick("tls_cert", "STATS_AGENT_TLS_CERT", None)
    tls_key = pick("tls_key", "STATS_AGENT_TLS_KEY", None)
    if bool(tls_cert) != bool(tls_key):
        raise ValueError("Both tls_cert and tls_key must be provided together")

    etc_root = str(pick("etc_root", "STATS_AGENT_ETC_ROOT", "/etc"))
    proc_root = str(pick("proc_root", "STATS_AGENT_PROC_ROOT", "/proc"))
    sys_root = str(pick("sys_root", "STATS_AGENT_SYS_ROOT", "/sys"))

    machine_id = resolve_machine_id(
        explicit_id=pick("machine_id", "STATS_AGENT_MACHINE_ID", None),
        etc_root=etc_root,
        state_dir=state_dir,
    )
    machine_name = str(pick("name", "STATS_AGENT_NAME", "")).strip() or socket.gethostname()

    return AgentConfig(
        host=host,
        port=port,
        interval=interval,
        idle_interval=idle_interval,
        gpu_interval=gpu_interval,
        sensor_interval=sensor_interval,
        top_processes=top_processes,
        token=token,
        machine_id=machine_id,
        machine_name=machine_name,
        tls_cert=str(tls_cert) if tls_cert else None,
        tls_key=str(tls_key) if tls_key else None,
        enable_gpu=_parse_bool(pick("enable_gpu", "STATS_AGENT_ENABLE_GPU", True), True),
        enable_processes=_parse_bool(pick("enable_processes", "STATS_AGENT_ENABLE_PROCESSES", True), True),
        enable_sensors=_parse_bool(pick("enable_sensors", "STATS_AGENT_ENABLE_SENSORS", True), True),
        proc_root=proc_root,
        sys_root=sys_root,
        etc_root=etc_root,
    )
