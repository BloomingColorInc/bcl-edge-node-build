import contextlib
import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("dashboard_health_config", ROOT / "scripts/dashboard-health-config.py")
config = importlib.util.module_from_spec(spec)
spec.loader.exec_module(config)


class HealthConfigTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        root = Path(self.directory.name)
        self.private = root / "private"
        self.private.mkdir(mode=0o700)
        self.settings = root / "dashboard.env"
        self.gateway = root / "gateway.env"
        self.gateway.write_text("APP_GATEWAY_ENABLED_HOSTNAMES=robin.test.invalid,other.test.invalid\n")
        self.settings.write_text(
            "DASHBOARD_UID=1000\n# Preserve this comment\nDASHBOARD_HEALTH_CHECKS_ENABLED=true\n"
            """DASHBOARD_HEALTH_CHECKS_JSON='{"robin.test.invalid":{"path":"/old","statuses":[200]},"other.test.invalid":{"path":"/ready"}}'\n"""
        )
        patches = (
            mock.patch.object(config, "CONFIG", self.settings),
            mock.patch.object(config, "GATEWAY", self.gateway),
            mock.patch.object(config, "PRIVATE", self.private),
            mock.patch.object(config.sys.stdin, "isatty", return_value=True),
        )
        for patch in patches:
            patch.start()
            self.addCleanup(patch.stop)

    def run_editor(self, answers):
        output = io.StringIO()
        with mock.patch("builtins.input", side_effect=answers), contextlib.redirect_stdout(output):
            result = config.main()
        return result, output.getvalue()

    def test_select_and_save_preserves_other_settings_and_protected_backup(self):
        before = self.settings.read_bytes()
        result, output = self.run_editor(["1", "1", "/ask", "s", "y"])
        self.assertEqual(result, 0)
        self.assertIn("robin.test.invalid", output)
        overrides = config.load()[-1]
        self.assertEqual(overrides["robin.test.invalid"], {"path": "/ask", "statuses": [200]})
        self.assertEqual(overrides["other.test.invalid"], {"path": "/ready"})
        self.assertIn("# Preserve this comment", self.settings.read_text())
        self.assertIn("DASHBOARD_HEALTH_CHECKS_ENABLED=true", self.settings.read_text())
        backup = next(self.private.glob("dashboard.env.health-backup.*"))
        self.assertEqual(backup.read_bytes(), before)
        self.assertEqual(backup.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.settings.stat().st_mode & 0o777, 0o600)
        result, _ = self.run_editor(["2", "1", "/health", "s", "y"])
        self.assertEqual(result, 0)
        self.assertEqual(config.load()[-1]["other.test.invalid"], {"path": "/health"})
        self.assertEqual(config.load()[-1]["robin.test.invalid"], {"path": "/ask", "statuses": [200]})

    def test_invalid_values_and_custom_statuses(self):
        result, output = self.run_editor([
            "1", "1", "/ask?token=bad", "1", "1", " /ask ", "1", "2", "199", "1", "1", "/ask",
            "1", "2", "200, 403", "s", "y",
        ])
        self.assertEqual(result, 0)
        self.assertIn("Invalid settings", output)
        self.assertEqual(config.load()[-1]["robin.test.invalid"], {"path": "/ask", "statuses": [200, 403]})

    def test_reset_defaults_and_quote_safe_path(self):
        result, _ = self.run_editor(["1", "1", "/ask's$view", "1", "2", "default", "s", "y"])
        self.assertEqual(result, 0)
        self.assertEqual(config.load()[-1]["robin.test.invalid"], {"path": "/ask's$view"})
        self.assertIn(r"\u0027", self.settings.read_text())
        self.assertIn(r"\u0024", self.settings.read_text())
        result, _ = self.run_editor(["1", "1", "/", "s", "y"])
        self.assertEqual(result, 0)
        self.assertNotIn("robin.test.invalid", config.load()[-1])

    def test_orphan_removal_and_cancel(self):
        text = self.settings.read_text().replace(
            '"other.test.invalid":{"path":"/ready"}',
            '"other.test.invalid":{"path":"/ready"},"removed.test.invalid":{"path":"/old"}',
        )
        self.settings.write_text(text)
        result, output = self.run_editor(["1", "1", "/ask", "s", "3", "3", "s", "y"])
        self.assertEqual(result, 0)
        self.assertIn("Reset overrides for applications that are no longer enabled", output)
        self.assertNotIn("removed.test.invalid", config.load()[-1])
        before = self.settings.read_bytes()
        result, _ = self.run_editor(["1", "3", "q"])
        self.assertEqual(result, 2)
        self.assertEqual(self.settings.read_bytes(), before)

    def test_removing_last_orphan_can_be_saved(self):
        self.gateway.write_text("APP_GATEWAY_ENABLED_HOSTNAMES=\n")
        self.settings.write_text("""DASHBOARD_HEALTH_CHECKS_JSON='{"old.test.invalid":{"path":"/old"}}'\n""")
        result, _ = self.run_editor(["1", "3", "s", "y"])
        self.assertEqual(result, 0)
        self.assertEqual(config.load()[-1], {})

    def test_duplicates_interpolation_and_concurrent_changes_are_rejected(self):
        self.assertEqual(json.loads(config.dotenv_json("""'{"x":{"path":"/ask"}}' # note""")),
                         {"x": {"path": "/ask"}})
        self.assertEqual(json.loads(config.dotenv_json('"{\\"x\\":{\\"path\\":\\"/ask\\"}}"')),
                         {"x": {"path": "/ask"}})
        with self.assertRaisesRegex(ValueError, "Interpolated"):
            config.dotenv_json('{"x":{"path":"/$PATH"}}')
        with self.assertRaisesRegex(ValueError, "Unsupported double-quoted escape"):
            config.dotenv_json(r'"{\"x\":\"\u002f\"}"')
        self.settings.write_text(self.settings.read_text() + "DASHBOARD_HEALTH_CHECKS_JSON='{}'\n")
        with self.assertRaisesRegex(ValueError, "Duplicate"):
            config.load()
        self.settings.write_text("""DASHBOARD_HEALTH_CHECKS_JSON='{"robin.test.invalid":{},"robin.test.invalid":{}}'\n""")
        with self.assertRaisesRegex(ValueError, "Duplicate JSON key"):
            config.load()
        self.settings.write_text("DASHBOARD_UID=1000\n")
        original, gateway_original, text, index, enabled, overrides = config.load()
        self.gateway.write_text("APP_GATEWAY_ENABLED_HOSTNAMES=other.test.invalid\n")
        with self.assertRaisesRegex(ValueError, "changed while editing"):
            config.save(original, gateway_original, text, index, {"robin.test.invalid": {"path": "/ask"}})
        self.assertEqual(self.settings.read_bytes(), original)
        self.assertEqual(list(self.private.iterdir()), [])

    def test_symlink_configuration_is_rejected(self):
        target = self.settings.parent / "real.env"
        target.write_text("DASHBOARD_UID=1000\n")
        self.settings.unlink()
        self.settings.symlink_to(target)
        with self.assertRaisesRegex(ValueError, "non-symlink"):
            config.load()
        self.assertEqual(target.read_text(), "DASHBOARD_UID=1000\n")


if __name__ == "__main__":
    unittest.main()
