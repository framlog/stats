"""Zero-dependency HTTP + SSE server implementing Stats Remote protocol.

Endpoints (strict backward-compatible superset of Stats Remote API):
- GET /v1/health        -> reachability & auth verification
- GET /v1/machine       -> [RemoteMachine] metadata + latest module snapshot
- GET /v1/metrics       -> latest RemoteMachineUpdate JSON
- GET /v1/overview/sse  -> SSE fleet status stream (event: snapshot / machine.updated)
- GET /v1/machine/sse   -> SSE live telemetry stream (initial snapshot + periodic updates)
"""

from __future__ import annotations

import hmac
import http.server
import json
import logging
import queue
import ssl
import urllib.parse
from typing import Any, Optional, Tuple

from . import __version__
from .collector import MetricCollector
from .config import AgentConfig

LOGGER = logging.getLogger("stats_agent.server")

KEEPALIVE_INTERVAL_SECONDS = 15.0


class StatsAgentHTTPServer(http.server.ThreadingHTTPServer):
    """Multi-threaded HTTP/1.1 server configured for long-lived SSE streams."""

    allow_reuse_address = True
    daemon_threads = True
    request_queue_size = 32

    def __init__(
        self,
        server_address: Tuple[str, int],
        config: AgentConfig,
        collector: MetricCollector,
    ) -> None:
        self.agent_config = config
        self.collector = collector
        super().__init__(server_address, StatsAgentRequestHandler)

        if config.tls_cert and config.tls_key:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(certfile=config.tls_cert, keyfile=config.tls_key)
            self.socket = ctx.wrap_socket(self.socket, server_side=True)


class StatsAgentRequestHandler(http.server.BaseHTTPRequestHandler):
    """HTTP/SSE handler delegating all sampling to MetricCollector."""

    protocol_version = "HTTP/1.1"
    server: StatsAgentHTTPServer  # type: ignore[assignment]

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        LOGGER.debug("%s - %s", self.address_string(), format % args)

    def _is_authorized(self) -> bool:
        expected = self.server.agent_config.token
        if not expected:
            return True
        header = self.headers.get("Authorization", "")
        if not header.startswith("Bearer "):
            return False
        provided = header[7:].strip()
        return hmac.compare_digest(provided, expected)

    def _send_json(self, status: int, payload: Any) -> None:
        body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _begin_sse(self) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "keep-alive")
        self.send_header("X-Accel-Buffering", "no")
        self.end_headers()

    def _write_sse_frame(self, data: str, event: Optional[str] = None) -> None:
        lines = []
        if event:
            lines.append(f"event: {event}\n")
        lines.append(f"data: {data}\n\n")
        self.wfile.write("".join(lines).encode("utf-8"))
        self.wfile.flush()

    def _write_sse_keepalive(self) -> None:
        self.wfile.write(b": keepalive\n\n")
        self.wfile.flush()

    def do_GET(self) -> None:  # noqa: N802
        if not self._is_authorized():
            self._send_json(401, {"error": "unauthorized"})
            return

        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path.rstrip("/") or "/"

        if path in ("/health", "/v1/health"):
            info = self.server.collector.static_info
            self._send_json(
                200,
                {
                    "status": "ok",
                    "version": __version__,
                    "machineID": self.server.agent_config.machine_id,
                    "name": self.server.agent_config.machine_name,
                    "platform": "linux",
                    "os": f"{info.os_name} {info.os_version}".strip(),
                    "kernel": info.kernel,
                },
            )
            return

        if path == "/v1/machine":
            self._send_json(200, [self.server.collector.latest_machine_payload()])
            return

        if path == "/v1/metrics":
            self._send_json(200, self.server.collector.latest_update_payload())
            return

        if path == "/v1/overview/sse":
            self._serve_overview_sse()
            return

        if path == "/v1/machine/sse":
            self._serve_machine_sse()
            return

        self._send_json(404, {"error": "not_found"})

    def _serve_overview_sse(self) -> None:
        collector = self.server.collector
        initial, sub = collector.subscribe_overview()
        try:
            self._begin_sse()
            self._write_sse_frame(initial, event="snapshot")
            while True:
                try:
                    item = sub.get(timeout=KEEPALIVE_INTERVAL_SECONDS)
                except queue.Empty:
                    self._write_sse_keepalive()
                    continue
                if item is None:
                    break
                self._write_sse_frame(item, event="machine.updated")
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            collector.unsubscribe_overview(sub)

    def _serve_machine_sse(self) -> None:
        collector = self.server.collector
        initial, sub = collector.subscribe_metrics()
        try:
            self._begin_sse()
            self._write_sse_frame(initial)
            while True:
                try:
                    item = sub.get(timeout=KEEPALIVE_INTERVAL_SECONDS)
                except queue.Empty:
                    self._write_sse_keepalive()
                    continue
                if item is None:
                    break
                self._write_sse_frame(item)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass
        finally:
            collector.unsubscribe_metrics(sub)
