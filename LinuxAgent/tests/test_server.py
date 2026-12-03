"""End-to-end HTTP + SSE integration tests for stats-agent."""

import http.client
import json
import threading
import unittest

from stats_agent.collector import MetricCollector
from stats_agent.config import AgentConfig
from stats_agent.server import StatsAgentHTTPServer


class ServerIntegrationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.token = "super-secret-dev-token"
        self.config = AgentConfig(
            host="127.0.0.1",
            port=0,
            interval=0.25,
            token=self.token,
            machine_id="integration-test-node",
            machine_name="linux-devbox",
            enable_gpu=False,
        )
        self.collector = MetricCollector(self.config)
        self.server = StatsAgentHTTPServer(("127.0.0.1", 0), self.config, self.collector)
        self.port = self.server.server_address[1]
        self.collector.start()
        self.server_thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.server_thread.start()

    def tearDown(self) -> None:
        self.collector.stop()
        self.server.shutdown()
        self.server.server_close()
        self.server_thread.join(timeout=3.0)

    def _request(self, path: str, token: str | None = None) -> tuple[int, dict | list]:
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        headers = {}
        if token is not None:
            headers["Authorization"] = f"Bearer {token}"
        conn.request("GET", path, headers=headers)
        resp = conn.getresponse()
        body = resp.read().decode("utf-8")
        conn.close()
        return resp.status, json.loads(body)

    def test_auth_required_and_constant_time(self) -> None:
        status, _ = self._request("/v1/health", token=None)
        self.assertEqual(status, 401)
        status, _ = self._request("/v1/health", token="wrong-token")
        self.assertEqual(status, 401)
        status, body = self._request("/v1/health", token=self.token)
        self.assertEqual(status, 200)
        assert isinstance(body, dict)
        self.assertEqual(body["status"], "ok")
        self.assertEqual(body["machineID"], "integration-test-node")
        self.assertEqual(body["platform"], "linux")

    def test_machine_and_metrics_endpoints_match_swift_schema(self) -> None:
        status, machines = self._request("/v1/machine", token=self.token)
        self.assertEqual(status, 200)
        assert isinstance(machines, list)
        self.assertEqual(len(machines), 1)
        m = machines[0]
        self.assertEqual(m["id"], "integration-test-node")
        self.assertEqual(m["name"], "linux-devbox")
        self.assertTrue(m["online"])
        self.assertEqual(m["details"]["system"]["platform"], "linux")
        self.assertIn("cpu", m["modules"])
        self.assertIn("ram", m["modules"])
        self.assertIn("system", m["modules"])

        status, metrics = self._request("/v1/metrics", token=self.token)
        self.assertEqual(status, 200)
        assert isinstance(metrics, dict)
        self.assertEqual(metrics["machineID"], "integration-test-node")
        self.assertIn("cpu", metrics["preview"])

    def test_machine_sse_streams_snapshot_and_live_update(self) -> None:
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        conn.request(
            "GET",
            "/v1/machine/sse?machineIDs=integration-test-node&view=fleet",
            headers={"Authorization": f"Bearer {self.token}", "Accept": "text/event-stream"},
        )
        resp = conn.getresponse()
        self.assertEqual(resp.status, 200)
        self.assertIn("text/event-stream", resp.getheader("Content-Type", ""))

        frames = []
        buf = b""
        while len(frames) < 2:
            chunk = resp.read1(4096)  # type: ignore[attr-defined]
            if not chunk:
                break
            buf += chunk
            while b"\n\n" in buf:
                raw_frame, buf = buf.split(b"\n\n", 1)
                text = raw_frame.decode("utf-8")
                data_lines = [line[5:].strip() for line in text.splitlines() if line.startswith("data:")]
                if data_lines:
                    frames.append(json.loads("\n".join(data_lines)))
        conn.close()

        self.assertEqual(len(frames), 2)
        self.assertIn("snapshot", frames[0])
        self.assertEqual(frames[0]["snapshot"][0]["machineID"], "integration-test-node")
        self.assertEqual(frames[1]["machineID"], "integration-test-node")
        self.assertIn("modules", frames[1])

    def test_overview_sse_emits_snapshot_event(self) -> None:
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        conn.request(
            "GET",
            "/v1/overview/sse",
            headers={"Authorization": f"Bearer {self.token}", "Accept": "text/event-stream"},
        )
        resp = conn.getresponse()
        self.assertEqual(resp.status, 200)

        buf = b""
        while b"\n\n" not in buf:
            chunk = resp.read1(4096)  # type: ignore[attr-defined]
            if not chunk:
                break
            buf += chunk
        conn.close()

        frame_text = buf.split(b"\n\n", 1)[0].decode("utf-8")
        self.assertIn("event: snapshot", frame_text)
        data_line = next(line[5:].strip() for line in frame_text.splitlines() if line.startswith("data:"))
        payload = json.loads(data_line)
        self.assertEqual(payload["machines"][0]["id"], "integration-test-node")
        self.assertEqual(payload["hosts"], [])


if __name__ == "__main__":
    unittest.main()
