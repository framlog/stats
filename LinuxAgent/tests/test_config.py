"""Unit tests for configuration precedence and machine ID resolution."""

import json
import tempfile
import unittest
from pathlib import Path

from stats_agent.config import load_config, resolve_machine_id


class ConfigTests(unittest.TestCase):
    def test_precedence_cli_over_env_over_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg_file = root / "config.json"
            cfg_file.write_text(
                json.dumps({"host": "0.0.0.0", "port": 9000, "interval": 3.0, "name": "from-file"}),
                encoding="utf-8",
            )
            env = {
                "STATS_AGENT_PORT": "9100",
                "STATS_AGENT_NAME": "from-env",
            }
            cli = {"port": 9200}

            cfg = load_config(cli_overrides=cli, env=env, config_path=str(cfg_file), state_dir=root / "state")
            self.assertEqual(cfg.host, "0.0.0.0")
            self.assertEqual(cfg.port, 9200)
            self.assertEqual(cfg.interval, 3.0)
            self.assertEqual(cfg.machine_name, "from-env")

    def test_token_file_and_tls_validation(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            token_path = root / "token"
            token_path.write_text("  my-file-token \n", encoding="utf-8")

            cfg = load_config(
                cli_overrides={"token_file": str(token_path)},
                env={},
                state_dir=root / "state",
            )
            self.assertEqual(cfg.token, "my-file-token")

            with self.assertRaises(ValueError):
                load_config(cli_overrides={"tls_cert": "/tmp/cert.pem"}, env={}, state_dir=root / "state")

    def test_resolve_machine_id_deterministic_from_etc(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            etc = root / "etc"
            etc.mkdir()
            (etc / "machine-id").write_text("abcdef1234567890abcdef1234567890\n", encoding="utf-8")

            id1 = resolve_machine_id(etc_root=str(etc), state_dir=root / "state")
            id2 = resolve_machine_id(etc_root=str(etc), state_dir=root / "state")
            self.assertEqual(id1, id2)
            self.assertEqual(len(id1), 36)

    def test_toml_config_file_with_comments_and_slots(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            toml_file = root / "config.toml"
            toml_file.write_text(
                '# Linux dev machine agent config\n'
                'host = "0.0.0.0"\n'
                'port = 9199\n'
                'interval = 1.5\n'
                'idle_interval = 10.0\n'
                'sensor_interval = 4.0\n'
                'name = "devbox-toml"\n'
                'enable_gpu = false\n',
                encoding="utf-8",
            )
            cfg = load_config(env={}, config_path=str(toml_file), state_dir=root / "state")
            self.assertEqual(cfg.host, "0.0.0.0")
            self.assertEqual(cfg.port, 9199)
            self.assertEqual(cfg.interval, 1.5)
            self.assertEqual(cfg.idle_interval, 10.0)
            self.assertEqual(cfg.sensor_interval, 4.0)
            self.assertEqual(cfg.machine_name, "devbox-toml")
            self.assertFalse(cfg.enable_gpu)
            self.assertFalse(hasattr(cfg, "__dict__"))


if __name__ == "__main__":
    unittest.main()
