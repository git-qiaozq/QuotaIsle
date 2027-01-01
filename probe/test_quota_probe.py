import io
import json
import os
import subprocess
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, redirect_stdout
from pathlib import Path
from unittest import mock
from urllib.error import HTTPError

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
    cli = "/opt/homebrew/bin/agy"
    cli_help = subprocess.CompletedProcess(
        [], 0, stdout="", stderr="Available subcommands:\n  usage           Show account quota usage\n",
    )

    def setUp(self):
        stack = self.stack = ExitStack()
        self.addCleanup(stack.close)
        self.clock = stack.enter_context(mock.patch.object(quota_probe, "_now", return_value=1_000_000))
        self.cache = Path(stack.enter_context(tempfile.TemporaryDirectory()), ".cache", "quota.json")
        stack.enter_context(mock.patch.object(quota_probe, "_ANTIGRAVITY_CACHE", self.cache))

    def standalone_cli(self, *responses):
        self.stack.enter_context(mock.patch.object(quota_probe, "_antigravity_servers", return_value=[]))
        self.stack.enter_context(mock.patch("shutil.which", return_value=self.cli))
        return self.stack.enter_context(mock.patch.object(quota_probe.subprocess, "run", side_effect=responses))

    @staticmethod
    def usage_response(remaining=0.7):
        report = {"status": "SUCCESS", "command": {"name": "usage", "data": {"groups": [{
            "name": "Gemini Models", "buckets": [{
                "id": "gemini-5h", "window": "5h", "remaining_fraction": remaining,
                "reset_time": "1970-01-01T00:00:00Z",
            }],
        }]}}}
        return subprocess.CompletedProcess([], 0, stdout=json.dumps(report), stderr="")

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
        run = self.standalone_cli(self.cli_help, self.usage_response())
        result = quota_probe.probe_antigravity()

        self.assertEqual(result["status"], "ok")
        self.assertEqual(result["detail"], "CLI 实时")
        self.assertEqual(
            result["url"],
            "https://antigravity.google.com/remote?settingsOpen=true&settingsScreen=Models&authuser=1",
        )
        self.assertEqual(result["metrics"], [{
            "label": "Gemini · 5h", "used_pct": 30, "reset_at": 0, "reset": "",
        }])
        self.assertEqual([c.args[0] for c in run.call_args_list],
                         [[self.cli, "--help"], [self.cli, "usage", "--json"]])
        for call in run.call_args_list:
            self.assertEqual(call.kwargs["stdin"], subprocess.DEVNULL)
            self.assertTrue(call.kwargs["start_new_session"])
            self.assertGreater(call.kwargs["timeout"], 0)

    def test_legacy_cli_never_receives_a_prompt_or_unknown_subcommand(self):
        old_help = subprocess.CompletedProcess([], 0, stdout="Available subcommands:\n  help  Show usage\n", stderr="")
        run = self.standalone_cli(old_help)
        result = quota_probe.probe_antigravity()
        self.assertEqual([c.args[0] for c in run.call_args_list], [[self.cli, "--help"]])
        self.assertEqual(result["detail"], "暂不可用")
        self.assertFalse(self.cache.exists())

    def test_failed_polls_preserve_sample_and_next_success_replaces_it(self):
        timeout = subprocess.TimeoutExpired([self.cli, "usage", "--json"], 30)
        network = subprocess.CompletedProcess([], 1, stdout="", stderr="TLS handshake timeout")
        reauth = subprocess.CompletedProcess([], 1, stdout="", stderr="refresh rejected: invalid_grant")
        run = self.standalone_cli(
            self.cli_help, self.usage_response(), self.cli_help, timeout, self.cli_help, network,
            self.cli_help, reauth, self.cli_help, self.usage_response(0.3),
        )
        first = quota_probe.probe_antigravity()
        original_file = self.cache.read_bytes()
        original_mtime = self.cache.stat().st_mtime_ns
        for _ in range(3):
            self.clock.return_value += 60
            result = quota_probe.probe_antigravity()
            self.assertEqual(result["status"], "ok")
            self.assertEqual(result["metrics"], first["metrics"])
            self.assertEqual(result["sampledAt"], first["sampledAt"])
            self.assertIn("上次结果", result["detail"])
            self.assertEqual(self.cache.read_bytes(), original_file)
            self.assertEqual(self.cache.stat().st_mtime_ns, original_mtime)

        self.clock.return_value += 60
        recovered = quota_probe.probe_antigravity()
        self.assertEqual(recovered["sampledAt"], self.clock.return_value)
        self.assertEqual(recovered["metrics"][0]["used_pct"], 70)
        self.assertEqual(json.loads(self.cache.read_text())["sampledAt"], recovered["sampledAt"])
        self.assertEqual([c.args[0] for c in run.call_args_list],
                         [[self.cli, "--help"], [self.cli, "usage", "--json"]] * 5)

    def test_signed_out_without_history_does_not_interrupt_other_providers(self):
        signed_out = subprocess.CompletedProcess([], 1, stdout="", stderr="Please sign in to view account usage")
        run = self.standalone_cli(self.cli_help, signed_out)
        others = ["codex", "claude", "hermes", "kimi", "deepseek", "opencode_go", "cursor", "grok"]
        for name in others:
            self.stack.enter_context(mock.patch.object(quota_probe, "probe_" + name, return_value={
                "id": name.replace("_", "-"), "status": "ok",
            }))
        with redirect_stdout(io.StringIO()) as output:
            quota_probe.main()
        services = {s["id"]: s for s in json.loads(output.getvalue())}
        skipped = services.pop("antigravity")
        self.assertEqual(skipped["status"], "error")
        self.assertEqual(skipped["detail"], "暂不可用")
        self.assertEqual(skipped["metrics"], [])
        self.assertNotIn("sampledAt", skipped)
        self.assertFalse(self.cache.exists())
        self.assertEqual(set(services), {name.replace("_", "-") for name in others})
        self.assertTrue(all(s["status"] == "ok" for s in services.values()))
        self.assertEqual([c.args[0] for c in run.call_args_list],
                         [[self.cli, "--help"], [self.cli, "usage", "--json"]])

    def test_desktop_sample_is_cached_without_starting_cli(self):
        status = {"userStatus": {"cascadeModelConfigData": {"clientModelConfigs": [
            {"label": "Gemini", "quotaInfo": {"remainingFraction": 0.9}},
        ]}}}
        server = {"pid": 1, "token": "test", "extension_port": 0, "version": "test"}
        with mock.patch.object(quota_probe, "_antigravity_servers", return_value=[server]), \
                mock.patch.object(quota_probe, "_antigravity_listening_ports", return_value=[1000]), \
                mock.patch.object(quota_probe, "_antigravity_post", side_effect=[
                    status, HTTPError("http://localhost", 501, "unimplemented", {}, io.BytesIO()),
                ]), \
                mock.patch.object(quota_probe, "_probe_antigravity_cli") as cli:
            fresh = quota_probe.probe_antigravity()
        cli.assert_not_called()
        self.assertEqual(fresh["detail"], "本机实时")
        with mock.patch.object(quota_probe, "_antigravity_servers", return_value=[]), \
                mock.patch("shutil.which", return_value=None) as which:
            cached = quota_probe.probe_antigravity()
        which.assert_called_once_with("agy")
        self.assertEqual(cached["metrics"], fresh["metrics"])
        self.assertEqual(cached["sampledAt"], fresh["sampledAt"])
        self.assertIn("上次结果", cached["detail"])

    def test_desktop_summary_timeout_does_not_publish_partial_sample(self):
        server = {"pid": 1, "token": "test", "extension_port": 0, "version": "test"}
        status = {"userStatus": {"cascadeModelConfigData": {"clientModelConfigs": [
            {"label": "Gemini", "quotaInfo": {"remainingFraction": 0.1}},
        ]}}}
        with mock.patch.object(quota_probe, "_antigravity_servers", return_value=[server]), \
                mock.patch.object(quota_probe, "_antigravity_listening_ports", return_value=[1000]), \
                mock.patch.object(quota_probe, "_antigravity_post", side_effect=[status, TimeoutError()]), \
                mock.patch("shutil.which", return_value=None):
            result = quota_probe.probe_antigravity()
        self.assertEqual(result["detail"], "暂不可用")
        self.assertFalse(self.cache.exists())

    def test_process_arguments_accept_both_flag_forms(self):
        args = ["language_server", "--app_data_dir", "antigravity",
                "--override_ide_version=2.38.0", "--csrf_token", "secret"]
        self.assertEqual(quota_probe._antigravity_arg(args, "app_data_dir"), "antigravity")
        self.assertEqual(quota_probe._antigravity_arg(args, "override_ide_version"), "2.38.0")
        self.assertEqual(quota_probe._antigravity_arg(args, "csrf_token"), "secret")
        self.assertEqual(quota_probe._antigravity_arg(args, "missing"), "")

    def test_plan_supports_dict_user_tier_and_web_models_quota_url(self):
        status = {"userStatus": {
            "userTier": {
                "id": "g1-pro-tier",
                "name": "Google AI Pro",
            },
        }}
        self.assertEqual(quota_probe._antigravity_plan(status), "Google AI Pro")
        self.assertEqual(
            quota_probe._ANTIGRAVITY_URL,
            "https://antigravity.google.com/remote?settingsOpen=true&settingsScreen=Models&authuser=1",
        )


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


class DeepSeekUsageTests(unittest.TestCase):
    def test_tracks_drops_ignores_topups_and_resets_on_new_month(self):
        from datetime import datetime
        with tempfile.TemporaryDirectory() as folder:
            ledger = Path(folder, "deepseek_ledger.json")
            with mock.patch.object(quota_probe, "_DEEPSEEK_LEDGER", ledger), \
                    mock.patch.object(quota_probe, "_config_file", return_value=Path(folder, "keys.env")), \
                    mock.patch.dict(os.environ, {}, clear=False):
                os.environ.pop("DEEPSEEK_MONTH_BASELINE", None)

                # 首日启动：2026-12-10，余额 100
                r1 = quota_probe._deepseek_record_month_usage(100.0, "CNY", datetime(2026, 12, 10, 9, 0))
                self.assertEqual(r1, {
                    "month": "2026-12", "month_spent": 0.0,
                    "tracked_days": 1, "month_complete": False,
                })

                # 消费 12.5 元 -> 余额 87.5
                r2 = quota_probe._deepseek_record_month_usage(87.5, "CNY", datetime(2026, 12, 12, 10, 0))
                self.assertEqual(r2["month_spent"], 12.5)
                self.assertEqual(r2["tracked_days"], 3)
                self.assertFalse(r2["month_complete"])

                # 充值 50 元 -> 余额 137.5，不应冲减已用金额
                r3 = quota_probe._deepseek_record_month_usage(137.5, "CNY", datetime(2026, 12, 12, 12, 0))
                self.assertEqual(r3["month_spent"], 12.5)

                # 充值后再消费 7.25 元 -> 余额 130.25，累计 19.75
                r4 = quota_probe._deepseek_record_month_usage(130.25, "CNY", datetime(2026, 12, 15, 18, 0))
                self.assertEqual(r4["month_spent"], 19.75)
                self.assertEqual(r4["tracked_days"], 6)

                # 跨自然月（1 月 1 号）归零并标记为完整月
                r5 = quota_probe._deepseek_record_month_usage(128.0, "CNY", datetime(2027, 1, 1, 0, 5))
                self.assertEqual(r5, {
                    "month": "2027-01", "month_spent": 0.0,
                    "tracked_days": 1, "month_complete": True,
                })

    def test_baseline_applies_only_to_matching_month(self):
        from datetime import datetime
        with tempfile.TemporaryDirectory() as folder:
            ledger = Path(folder, "deepseek_ledger.json")
            keys_env = Path(folder, "keys.env")
            keys_env.write_text('DEEPSEEK_MONTH_BASELINE="2026-12:28.5"\n', encoding="utf-8")
            with mock.patch.object(quota_probe, "_DEEPSEEK_LEDGER", ledger), \
                    mock.patch.object(quota_probe, "_config_file", return_value=keys_env):
                os.environ.pop("DEEPSEEK_MONTH_BASELINE", None)
                r1 = quota_probe._deepseek_record_month_usage(80.0, "CNY", datetime(2026, 12, 27, 23, 0))
                self.assertEqual(r1["month_spent"], 28.5)
                self.assertTrue(r1["month_complete"])

                r2 = quota_probe._deepseek_record_month_usage(75.0, "CNY", datetime(2026, 12, 28, 10, 0))
                self.assertEqual(r2["month_spent"], 33.5)

                # 次月自动失效，不会带入旧基线
                r3 = quota_probe._deepseek_record_month_usage(75.0, "CNY", datetime(2027, 1, 1, 8, 0))
                self.assertEqual(r3["month_spent"], 0.0)

    def test_probe_deepseek_includes_monthly_usage_fields(self):
        import io
        from urllib import request
        body = {
            "is_available": True,
            "balance_infos": [{
                "currency": "CNY",
                "total_balance": "156.80",
                "granted_balance": "6.80",
                "topped_up_balance": "150.00",
            }],
        }
        with tempfile.TemporaryDirectory() as folder:
            ledger = Path(folder, "deepseek_ledger.json")
            with mock.patch.object(quota_probe, "_DEEPSEEK_LEDGER", ledger), \
                    mock.patch.object(quota_probe, "_config_file", return_value=Path(folder, "keys.env")), \
                    mock.patch.object(quota_probe, "_deepseek_find_key", return_value="sk-test"), \
                    mock.patch.object(request, "urlopen", return_value=io.BytesIO(json.dumps(body).encode())):
                result = quota_probe.probe_deepseek()
        self.assertEqual(result["status"], "ok")
        self.assertEqual(result["balance"]["total"], "156.80")
        self.assertEqual(result["balance"]["month_spent"], 0.0)
        self.assertEqual(result["balance"]["tracked_days"], 1)


class KimiUsageTests(unittest.TestCase):
    def test_prefers_new_usages_schema_with_monthly_total(self):
        data = {
            "usage": {"limit": "100", "remaining": "100", "resetTime": "2026-12-30T06:26:46Z"},
            "limits": [{"detail": {"limit": "100", "remaining": "100", "resetTime": "2026-12-27T20:26:46Z"}}],
            "usages": {
                "limit_5h": {"used_ratio": 0, "reset_time": "2026-12-27T20:26:46Z"},
                "limit_month_total": {"used_ratio": 0.1453, "reset_time": "2027-01-03T00:00:00Z"},
                "limit_month_code": {"used_ratio": 0.1453, "reset_time": "2027-01-03T00:00:00Z"},
            },
        }
        metrics = quota_probe._kimi_metrics(data)
        self.assertEqual([m["label"] for m in metrics], ["5h 窗口", "月窗口"])
        self.assertEqual(metrics[0]["used_pct"], 0.0)
        self.assertEqual(metrics[1]["used_pct"], 14.53)
        self.assertEqual(metrics[1]["reset_at"], quota_probe._kimi_parse_reset("2027-01-03T00:00:00Z"))

    def test_falls_back_to_legacy_limits_and_remaining(self):
        data = {
            "limits": [{"detail": {"limit": "100", "remaining": "75", "resetTime": "2026-12-27T20:00:00Z"}}],
            "usage": {"limit": "100", "used": "40", "resetTime": "2026-12-30T00:00:00Z"},
        }
        metrics = quota_probe._kimi_metrics(data)
        self.assertEqual([m["label"] for m in metrics], ["5h 窗口", "周窗口"])
        self.assertEqual(metrics[0]["used_pct"], 25.0)
        self.assertEqual(metrics[1]["used_pct"], 40.0)


class GrokUsageTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.cache = Path(directory.name, "grok.json")
        self.home = Path(directory.name, "grokhome")
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.stack.enter_context(mock.patch.object(quota_probe, "_GROK_CACHE", self.cache))
        self.clock = self.stack.enter_context(
            mock.patch.object(quota_probe, "_now", return_value=1_798_790_400.0))
        self.stack.enter_context(mock.patch.dict(os.environ, {"GROK_HOME": str(self.home)}, clear=False))

    def expire_cache(self):
        self.clock.return_value += quota_probe._GROK_TTL + 1

    def billing(self, percent=1.0, period="USAGE_PERIOD_TYPE_WEEKLY", products=None):
        if products is None:
            products = [{"product": "GrokBuild", "usagePercent": percent}]
        return {"config": {
            "currentPeriod": {
                "type": period,
                "start": "2027-01-01T09:01:38.981+00:00",
                "end": "2027-01-08T09:01:38.981+00:00",
            },
            "creditUsagePercent": percent,
            "productUsage": products,
            "additionalUsageLimit": {"state": "STATE_NONE", "spent": {"val": 0}},
        }}

    def stub_api(self, billing, user=None, fail_after=None):
        calls = {"n": 0}

        def get(path, token):
            calls["n"] += 1
            if fail_after is not None and calls["n"] > fail_after:
                raise quota_probe._GrokNetError("网络波动")
            if path.startswith("/billing"):
                if isinstance(billing, Exception):
                    raise billing
                return billing
            if isinstance(user, Exception):
                raise user
            return user or {"subscriptionTier": "GrokPro"}

        self.stack.enter_context(mock.patch.object(quota_probe, "_grok_load_token", return_value="token"))
        self.stack.enter_context(mock.patch.object(quota_probe, "_grok_get", side_effect=get))
        return calls

    def test_weekly_window_uses_plan_name_and_skips_single_product(self):
        self.stub_api(self.billing())
        result = quota_probe.probe_grok()
        self.assertEqual(result["status"], "ok")
        self.assertEqual(result["plan"], "Pro")
        self.assertEqual(result["detail"], "实时")
        self.assertEqual(result["url"], "https://grok.com/dashboard")
        self.assertEqual(len(result["metrics"]), 1)
        metric = result["metrics"][0]
        self.assertEqual(metric["label"], "周窗口")
        self.assertEqual(metric["used_pct"], 1.0)
        self.assertEqual(metric["reset_at"], quota_probe._grok_parse_time("2027-01-08T09:01:38.981+00:00"))
        self.assertTrue(metric["reset"])
        self.assertNotIn("_fallback", result)
        self.assertEqual(self.cache.stat().st_mode & 0o777, 0o600)

    def test_multiple_products_and_monthly_window(self):
        billing = self.billing(40, "USAGE_PERIOD_TYPE_MONTHLY", [
            {"product": "GrokBuild", "usagePercent": 30},
            {"product": "GrokChat", "usagePercent": 10},
            {"product": "", "usagePercent": 99},
        ])
        self.stub_api(billing, {"subscriptionTier": "SuperGrok"})
        result = quota_probe.probe_grok()
        self.assertEqual(result["plan"], "Super")
        self.assertEqual([item["label"] for item in result["metrics"]], ["月窗口", "Build", "Chat"])
        self.assertEqual(result["metrics"][1]["used_pct"], 30)

    def test_subscription_lookup_failure_keeps_usage(self):
        self.stub_api(self.billing(12), quota_probe._GrokNetError("网络波动"))
        result = quota_probe.probe_grok()
        self.assertEqual(result["status"], "ok")
        self.assertEqual(result["plan"], "Grok")
        self.assertEqual(result["metrics"][0]["used_pct"], 12)

    def test_missing_login_and_invalid_percent(self):
        self.stack.enter_context(mock.patch.object(
            quota_probe, "_grok_load_token",
            side_effect=quota_probe._GrokAuthError("未登录 Grok")))
        result = quota_probe.probe_grok()
        self.assertEqual(result["status"], "error")
        self.assertEqual(result["detail"], "未登录 Grok")
        self.assertEqual(result["metrics"], [])
        self.assertFalse(self.cache.exists())
        self.assertEqual(quota_probe._grok_metrics_from_config({
            "creditUsagePercent": True,
            "currentPeriod": {"type": "USAGE_PERIOD_TYPE_WEEKLY"},
        }), [])

    def test_expired_login_is_not_replaced_by_cached_usage(self):
        self.stub_api(self.billing(20))
        first = quota_probe.probe_grok()
        self.assertEqual(first["metrics"][0]["used_pct"], 20)
        self.expire_cache()
        self.stack.enter_context(mock.patch.object(
            quota_probe, "_grok_get",
            side_effect=quota_probe._GrokAuthError("登录已过期(请打开一次 Grok)")))
        result = quota_probe.probe_grok()
        self.assertEqual(result["status"], "error")
        self.assertEqual(result["detail"], "登录已过期(请打开一次 Grok)")
        self.assertEqual(result["metrics"], [])

    def test_network_failure_keeps_last_sample(self):
        calls = self.stub_api(self.billing(25), {"subscriptionTier": "SuperGrok"}, fail_after=2)
        first = quota_probe.probe_grok()
        self.expire_cache()
        second = quota_probe.probe_grok()
        self.assertEqual(first["plan"], "Super")
        self.assertEqual(second["status"], "ok")
        self.assertEqual(second["metrics"], first["metrics"])
        self.assertEqual(second["sampledAt"], first["sampledAt"])
        self.assertIn("上次结果", second["detail"])
        self.assertGreater(calls["n"], 2)

    def test_load_token_prefers_latest_expiry_and_missing_file(self):
        self.home.mkdir()
        (self.home / "auth.json").write_text(json.dumps({
            "older": {"key": "old-token", "expires_at": "2026-01-01T00:00:00Z"},
            "newer": {"key": " new-token ", "expires_at": "2027-06-01T00:00:00Z"},
        }), encoding="utf-8")
        self.assertEqual(quota_probe._grok_load_token(), "new-token")
        (self.home / "auth.json").unlink()
        with self.assertRaises(quota_probe._GrokAuthError):
            quota_probe._grok_load_token()

    def test_http_401_is_expired_login(self):
        error = HTTPError(
            "https://cli-chat-proxy.grok.com/v1/billing?format=credits",
            401, "unauthorized", {}, io.BytesIO(b""))
        self.addCleanup(error.close)
        with mock.patch("urllib.request.urlopen", side_effect=error):
            with self.assertRaises(quota_probe._GrokAuthError) as caught:
                quota_probe._grok_get("/billing?format=credits", "token")
        self.assertIn("过期", str(caught.exception))


if __name__ == "__main__":
    unittest.main()
