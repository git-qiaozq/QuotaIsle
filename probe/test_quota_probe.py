import json
import os
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest import mock

import quota_probe


class ConfigMigrationTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        patch = mock.patch.object(quota_probe, "HOME", directory.name)
        patch.start()
        self.addCleanup(patch.stop)
        self.old = Path(directory.name, ".config", "notchquota")
        self.new = self.old.with_name("quotaisle")
        self.old.mkdir(parents=True)

    def test_concurrent_key_reads_migrate_the_file_with_private_permissions(self):
        (self.old / "keys.env").write_text("KIMI_API_KEY=sample-token\n")
        with mock.patch.object(quota_probe.subprocess, "run", return_value=mock.Mock(returncode=1)), \
                ThreadPoolExecutor(max_workers=4) as pool:
            keys = list(pool.map(lambda _: quota_probe._kimi_find_key(), range(8)))
        self.assertEqual(keys, ["sample-token"] * 8)
        self.assertFalse(self.old.exists())
        self.assertEqual(self.new.stat().st_mode & 0o777, 0o700)
        self.assertEqual((self.new / "keys.env").stat().st_mode & 0o777, 0o600)

    def test_migrates_missing_files_and_preserves_conflicting_and_unrelated_files(self):
        self.new.mkdir()
        (self.new / "keys.env").write_text("current")
        (self.old / "keys.env").write_text("legacy")
        (self.old / "other").touch()
        config = {"workspaceId": "test-workspace", "authCookie": "sample-cookie"}
        (self.old / "opencode_go.json").write_text(json.dumps(config))

        self.assertEqual(quota_probe._config_file("keys.env").read_text(), "current")
        self.assertEqual(quota_probe._go_read_config(), config)
        self.assertTrue((self.new / "opencode_go.json").is_file())
        self.assertFalse((self.old / "opencode_go.json").exists())
        self.assertEqual((self.old / "keys.env").read_text(), "legacy")
        self.assertTrue((self.old / "other").exists())


class CodexWindowParsingTests(unittest.TestCase):
    def setUp(self):
        self.now = mock.patch.object(quota_probe, "_now", return_value=1_000_000)
        self.now.start()

    def tearDown(self):
        self.now.stop()

    def test_primary_weekly_window_is_not_mislabeled_as_five_hour(self):
        metrics = quota_probe._codex_metrics_from_rate_limit({
            "primary_window": {
                "used_percent": 1,
                "limit_window_seconds": 604800,
                "reset_at": 1_604_800,
            },
            "secondary_window": None,
        })

        self.assertEqual(metrics, [{
            "label": "周窗口",
            "used_pct": 1,
            "reset": "7d0h",
            "reset_at": 1_604_800,
        }])

    def test_legacy_two_window_response_keeps_display_order(self):
        metrics = quota_probe._codex_metrics_from_rate_limit({
            "primary_window": {
                "used_percent": 20,
                "limit_window_seconds": 18000,
                "reset_at": 1_018_000,
            },
            "secondary_window": {
                "used_percent": 30,
                "limit_window_seconds": 604800,
                "reset_at": 1_604_800,
            },
        })

        self.assertEqual([metric["label"] for metric in metrics], ["5h 窗口", "周窗口"])
        self.assertEqual([metric["used_pct"] for metric in metrics], [20, 30])

    def test_missing_duration_falls_back_to_legacy_positions(self):
        metrics = quota_probe._codex_metrics_from_rate_limit({
            "primary_window": {"used_percent": 5, "reset_at": 1_018_000},
            "secondary_window": {"used_percent": 8, "reset_at": 1_604_800},
        })

        self.assertEqual([metric["label"] for metric in metrics], ["5h 窗口", "周窗口"])


class CursorUsageParsingTests(unittest.TestCase):
    def setUp(self):
        self.now = mock.patch.object(quota_probe, "_now", return_value=1_000_000)
        self.now.start()

    def tearDown(self):
        self.now.stop()

    def test_uses_spending_page_buckets_instead_of_legacy_dollar_ratio(self):
        metrics = quota_probe._cursor_metrics_from_usage({
            "billingCycleEnd": "1086400000",
            "planUsage": {
                "totalSpend": 1484,
                "limit": 2000,
                "autoPercentUsed": 1.2155555555555555,
                "apiPercentUsed": 20.822222222222223,
            },
            "spendLimitUsage": {
                "individualLimit": 500,
                "individualRemaining": 500,
            },
        })

        self.assertEqual(metrics, [
            {"label": "Cursor 模型", "used_pct": 1.2, "reset": "1d0h", "reset_at": 1086400},
            {"label": "其他模型", "used_pct": 20.8, "reset": "1d0h", "reset_at": 1086400},
            {"label": "按需消费", "text": "$0.00 / $5.00"},
        ])

    def test_missing_bucket_fields_does_not_recreate_inaccurate_legacy_metric(self):
        metrics = quota_probe._cursor_metrics_from_usage({
            "planUsage": {"totalSpend": 1484, "limit": 2000},
            "spendLimitUsage": {},
        })

        self.assertEqual(metrics, [])

    def test_old_cache_schema_is_refetched(self):
        fresh = {
            "id": "cursor", "name": "Cursor", "plan": "Pro",
            "status": "ok", "detail": "实时", "metrics": [],
            "url": quota_probe._CURSOR_SPENDING_URL,
        }
        with tempfile.TemporaryDirectory() as directory:
            cache_path = os.path.join(directory, "cursor.json")
            with open(cache_path, "w") as cache_file:
                json.dump({**fresh, "_cache_version": 1}, cache_file)
            os.utime(cache_path, (999_900, 999_900))
            with mock.patch.object(quota_probe, "_CURSOR_CACHE", cache_path), \
                    mock.patch.object(quota_probe, "_probe_cursor_fresh",
                                      return_value=fresh) as fetch:
                result = quota_probe.probe_cursor()

            fetch.assert_called_once_with()
            self.assertEqual(result, fresh)
            with open(cache_path) as cache_file:
                cached = json.load(cache_file)
            self.assertEqual(cached["_cache_version"],
                             quota_probe._CURSOR_CACHE_VERSION)


class AntigravityUsageTests(unittest.TestCase):
    def setUp(self):
        self.now = mock.patch.object(quota_probe, "_now", return_value=1_000_000)
        self.now.start()

    def tearDown(self):
        self.now.stop()

    def test_shared_pools_prefer_model_status_for_five_hour_quota(self):
        summary = {"response": {"groups": [
            {"displayName": "Gemini Models", "buckets": [
                {"bucketId": "gemini-weekly", "remainingFraction": 0.8,
                 "resetTime": 1_604_800},
                {"bucketId": "gemini-5h", "remainingFraction": 1,
                 "resetTime": 1_018_000},
            ]},
            {"displayName": "Claude and GPT models", "buckets": [
                {"bucketId": "3p-weekly", "remainingFraction": 0.9,
                 "resetTime": 1_604_800},
                {"bucketId": "3p-5h", "remainingFraction": 0.5,
                 "resetTime": 1_018_000},
            ]},
        ]}}
        status = {"userStatus": {"cascadeModelConfigData": {"clientModelConfigs": [
            {"label": "Gemini 4 Neon (High)",
             "quotaInfo": {"remainingFraction": 0.7, "resetTime": 1_018_000}},
            {"label": "Gemini 4 Neon (Low)",
             "quotaInfo": {"remainingFraction": 0.7, "resetTime": 1_018_000}},
            {"label": "Claude Sonnet 5.5 (High)",
             "quotaInfo": {"remainingFraction": 0.6, "resetTime": 1_018_000}},
            {"label": "Claude Opus 5.5 (High)",
             "quotaInfo": {"remainingFraction": 0.4, "resetTime": 1_018_000}},
        ]}}}

        metrics = quota_probe._antigravity_metrics(summary, status)

        self.assertEqual([metric["label"] for metric in metrics], [
            "Gemini · 5h", "Gemini · 周", "Claude/GPT · 5h", "Claude/GPT · 周",
        ])
        self.assertEqual([metric["used_pct"] for metric in metrics], [30, 20, 60, 10])
        self.assertEqual(metrics[0]["reset"], "5h0m")
        self.assertEqual(metrics[1]["reset"], "7d0h")

    def test_legacy_model_response_is_deduplicated_and_invalid_quota_is_ignored(self):
        status = {"userStatus": {"cascadeModelConfigData": {"clientModelConfigs": [
            {"label": "Gemini 3 Pro (High)", "quotaInfo": {"remainingFraction": 0.8}},
            {"label": "Gemini 3 Pro (Low)", "quotaInfo": {"remainingFraction": 0.6}},
            {"label": "Claude Sonnet", "quotaInfo": {}},
            {"label": "GPT-OSS", "quotaInfo": {"remainingFraction": 1.2}},
        ]}}}

        metrics = quota_probe._antigravity_metrics({}, status)

        self.assertEqual(metrics, [{
            "label": "Gemini · 5h", "used_pct": 40,
            "reset_at": 0, "reset": "",
        }])

    def test_summary_supports_nested_remaining_fraction(self):
        summary = {"groups": [{"name": "Gemini Models", "buckets": [{
            "id": "gemini-weekly", "window": "weekly",
            "remaining": {"case": "remainingFraction", "value": 0.25},
        }]}]}

        metrics = quota_probe._antigravity_metrics(summary, {})

        self.assertEqual(len(metrics), 1)
        self.assertEqual(metrics[0]["label"], "Gemini · 周")
        self.assertEqual(metrics[0]["used_pct"], 75)

    def test_cli_response_supports_snake_case_and_ignores_epoch_reset(self):
        report = {"status": "SUCCESS", "command": {"name": "usage", "data": {"groups": [{
            "name": "Gemini Models", "buckets": [{
                "id": "gemini-5h", "window": "5h", "remaining_fraction": 0.7,
                "reset_time": "1970-01-01T00:00:00Z",
            }],
        }]}}}
        completed = mock.Mock(returncode=0, stdout=json.dumps(report))
        with mock.patch.object(quota_probe, "_antigravity_cli_path", return_value="/opt/homebrew/bin/agy"), \
                mock.patch.object(quota_probe.subprocess, "run", return_value=completed) as run:
            result = quota_probe._probe_antigravity_cli()

        self.assertEqual(result["status"], "ok")
        self.assertEqual(result["detail"], "CLI 实时")
        self.assertEqual(result["metrics"], [{
            "label": "Gemini · 5h", "used_pct": 30, "reset_at": 0, "reset": "",
        }])
        run.assert_called_once_with(
            ["/opt/homebrew/bin/agy", "-p", "/usage", "--output-format", "json"],
            capture_output=True, text=True, timeout=30,
        )

    def test_desktop_failure_falls_back_to_cli(self):
        local = {"status": "error", "detail": "未检测到运行中的 Antigravity"}
        cli = {"status": "ok", "detail": "CLI 实时"}
        with mock.patch.object(quota_probe, "_probe_antigravity_local", return_value=local), \
                mock.patch.object(quota_probe, "_probe_antigravity_cli", return_value=cli) as fallback:
            result = quota_probe.probe_antigravity()

        self.assertIs(result, cli)
        fallback.assert_called_once_with()

    def test_process_arguments_accept_both_flag_forms(self):
        args = ["language_server", "--app_data_dir", "antigravity",
                "--override_ide_version=2.38.0", "--csrf_token", "secret"]
        self.assertEqual(quota_probe._antigravity_arg(args, "app_data_dir"), "antigravity")
        self.assertEqual(quota_probe._antigravity_arg(args, "override_ide_version"), "2.38.0")
        self.assertEqual(quota_probe._antigravity_arg(args, "csrf_token"), "secret")
        self.assertEqual(quota_probe._antigravity_arg(args, "missing"), "")


class ClaudeUsageTests(unittest.TestCase):
    def test_read_only_usage_and_absolute_reset(self):
        import io
        from urllib import request
        body = {"five_hour": {"utilization": 82, "resets_at": "2026-11-28T01:00:00Z"},
                "seven_day": {"utilization": 0, "resets_at": None}}
        with tempfile.TemporaryDirectory() as folder, \
                mock.patch.object(quota_probe, "_CLAUDE_CACHE", os.path.join(folder, "cache")), \
                mock.patch.object(quota_probe, "_claude_get_token", return_value={"token": "test"}), \
                mock.patch.object(request, "urlopen", return_value=io.BytesIO(json.dumps(body).encode())) as read:
            result = quota_probe.probe_claude()
            cached = quota_probe.probe_claude()
        req = read.call_args.args[0]
        self.assertEqual(req.get_method(), "GET")
        self.assertTrue(req.full_url.endswith("/api/oauth/usage"))
        self.assertEqual(read.call_count, 1)
        self.assertEqual(result["metrics"][0]["used_pct"], 82)
        self.assertGreater(result["metrics"][0]["reset_at"], 0)
        self.assertEqual(result["metrics"][1]["used_pct"], 0)
        self.assertEqual(cached["sampledAt"], result["sampledAt"])


if __name__ == "__main__":
    unittest.main()
