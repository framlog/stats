"""CLI entrypoint and signal lifecycle for stats-agent (Python 3.12+)."""

from __future__ import annotations

import argparse
import logging
import signal
import sys
import threading

from . import __version__
from .collector import MetricCollector
from .config import (
    DEFAULT_GPU_INTERVAL,
    DEFAULT_HOST,
    DEFAULT_IDLE_INTERVAL,
    DEFAULT_INTERVAL,
    DEFAULT_PORT,
    DEFAULT_SENSOR_INTERVAL,
    DEFAULT_TOP_PROCESSES,
    load_config,
)
from .server import StatsAgentHTTPServer


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="stats-agent",
        description="Lightweight Linux telemetry agent for Stats Remote (requires Python 3.12+).",
    )
    parser.add_argument("--version", action="version", version=f"stats-agent {__version__}")
    parser.add_argument("--config", help="Path to optional TOML or JSON configuration file")
    parser.add_argument("--host", help=f"Bind address (default: {DEFAULT_HOST})")
    parser.add_argument("--port", type=int, help=f"Bind port (default: {DEFAULT_PORT})")
    parser.add_argument("--interval", type=float, help=f"Active sampling interval in seconds (default: {DEFAULT_INTERVAL})")
    parser.add_argument("--idle-interval", type=float, help=f"Idle sampling interval when no popup is open (default: {DEFAULT_IDLE_INTERVAL})")
    parser.add_argument("--gpu-interval", type=float, help=f"GPU polling interval in seconds (default: {DEFAULT_GPU_INTERVAL})")
    parser.add_argument("--sensor-interval", type=float, help=f"Sensor polling interval in seconds (default: {DEFAULT_SENSOR_INTERVAL})")
    parser.add_argument("--top-processes", type=int, help=f"Number of top processes to report (default: {DEFAULT_TOP_PROCESSES})")
    parser.add_argument("--name", help="Display name reported to Stats (default: hostname)")
    parser.add_argument("--machine-id", help="Explicit stable machine ID (default: derived from /etc/machine-id)")
    parser.add_argument("--token", help="Bearer token required in Authorization header")
    parser.add_argument("--token-file", help="Read Bearer token from file")
    parser.add_argument("--tls-cert", help="Path to TLS certificate PEM file")
    parser.add_argument("--tls-key", help="Path to TLS private key PEM file")
    parser.add_argument("--no-gpu", dest="enable_gpu", action="store_false", default=None, help="Disable GPU telemetry")
    parser.add_argument("--no-processes", dest="enable_processes", action="store_false", default=None, help="Disable process telemetry")
    parser.add_argument("--no-sensors", dest="enable_sensors", action="store_false", default=None, help="Disable hwmon/thermal sensors")
    parser.add_argument("--log-level", default="INFO", choices=["DEBUG", "INFO", "WARNING", "ERROR"])
    return parser


def main(argv: list[str] | None = None) -> int:
    if sys.version_info < (3, 12):
        sys.stderr.write(f"stats-agent requires Python 3.12+, found {sys.version.split()[0]}\n")
        return 1

    parser = build_parser()
    args = parser.parse_args(argv)

    logging.basicConfig(
        level=getattr(logging, args.log_level),
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    logger = logging.getLogger("stats_agent")

    try:
        config = load_config(cli_overrides=vars(args))
    except ValueError as exc:
        logger.error("Invalid configuration: %s", exc)
        return 2

    collector = MetricCollector(config)
    server = StatsAgentHTTPServer((config.host, config.port), config, collector)
    collector.start()

    scheme = "https" if config.tls_cert else "http"
    auth_mode = "bearer-token" if config.token else "none (bind to loopback or VPN recommended)"
    logger.info(
        "stats-agent %s listening on %s://%s:%d (machine=%s, id=%s, auth=%s)",
        __version__,
        scheme,
        config.host,
        config.port,
        config.machine_name,
        config.machine_id,
        auth_mode,
    )

    shutdown_once = threading.Event()

    def _handle_signal(signum: int, _frame: object) -> None:
        if shutdown_once.is_set():
            return
        shutdown_once.set()
        logger.info("Received signal %d, shutting down...", signum)
        collector.stop()
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGINT, _handle_signal)
    signal.signal(signal.SIGTERM, _handle_signal)

    try:
        server.serve_forever(poll_interval=0.5)
    finally:
        collector.stop()
        server.server_close()
        logger.info("stats-agent stopped")
    return 0


if __name__ == "__main__":
    sys.exit(main())
