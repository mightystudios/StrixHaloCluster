"""Regression tests for dashboard cluster telemetry checks."""

from __future__ import annotations

from pathlib import Path
import subprocess
import threading
import unittest
from types import SimpleNamespace
from unittest.mock import patch

from dashboard import (
    cluster_dashboard,
    cluster_monitor,
    cluster_node_agent,
    cluster_tests,
)


class ModelLoadProgressTests(unittest.TestCase):
    def test_reads_device_counter_from_proc_diskstats(self) -> None:
        device = SimpleNamespace(st_dev=259 * 256 + 2)
        with (
            patch.object(cluster_monitor.os, "stat", return_value=device),
            patch.object(cluster_monitor.os, "major", return_value=259, create=True),
            patch.object(cluster_monitor.os, "minor", return_value=2, create=True),
            patch.object(
                cluster_monitor.Path,
                "read_text",
                return_value="100 0 50000 0 20 0 2000 0 0 0 0 0 0 0 0 0 0",
            ),
            patch.object(
                cluster_monitor.Path,
                "resolve",
                return_value=Path("/sys/block/nvme0n1"),
            ),
            patch.object(
                cluster_monitor,
                "_disk_read_progress",
                return_value={
                    "device": "259:2",
                    "sectors_read": 50000,
                    "sectors_per_second": 100.0,
                    "sample_age_seconds": 60.0,
                },
            ) as sample,
        ):
            progress = cluster_monitor._model_volume_read_progress(
                "/srv/models/model.gguf"
            )

        self.assertEqual(progress["device"], "nvme0n1")
        self.assertEqual(progress["sectors_read_per_minute"], 6000.0)
        self.assertEqual(progress["mib_per_minute"], 2.9)
        sample.assert_called_once_with("259:2", 50000)

    def test_unreadable_model_volume_has_no_rate(self) -> None:
        with patch.object(
            cluster_monitor.os,
            "stat",
            side_effect=PermissionError("model path is not readable"),
        ):
            self.assertIsNone(
                cluster_monitor._model_volume_read_progress("/srv/models/model.gguf")
            )

    def test_disk_read_rate_uses_512_byte_sectors_and_waits_for_sample_interval(self) -> None:
        cluster_monitor.DISK_PROGRESS_SAMPLE.clear()
        with patch.object(
            cluster_monitor.time,
            "monotonic",
            side_effect=[100.0, 120.0, 140.0, 170.0, 180.0],
        ):
            first = cluster_monitor._disk_read_progress("259:2", 1000)
            early = cluster_monitor._disk_read_progress("259:2", 9000)
            sampled = cluster_monitor._disk_read_progress("259:2", 12000)
            measured = cluster_monitor._disk_read_progress("259:2", 21000)
            cached = cluster_monitor._disk_read_progress("259:2", 25000)

        self.assertIsNone(first["sectors_per_second"])
        self.assertIsNone(early["sectors_per_second"])
        self.assertEqual(sampled["sectors_per_second"], 275.0)
        self.assertEqual(measured["sectors_per_second"], 300.0)
        self.assertEqual(cached["sectors_per_second"], 300.0)
        self.assertEqual(cached["rate_sample_interval_seconds"], 30.0)

    def test_loading_health_reports_disk_rate_without_completion_percent(self) -> None:
        with (
            patch.object(
                cluster_monitor,
                "http_json",
                return_value=(
                    503,
                    {"error": {"message": "Loading model"}},
                ),
            ),
            patch.object(
                cluster_monitor,
                "_model_volume_read_progress",
                return_value={
                    "device": "nvme0n1",
                    "sectors_read_per_minute": 120000.0,
                    "mib_per_minute": 58.6,
                },
            ) as progress,
        ):
            inference = cluster_monitor.collect_llama(
                {
                    "llama_url": "http://127.0.0.1:8081",
                    "model_file": "/srv/models/model.gguf",
                }
            )

        self.assertFalse(inference["ready"])
        self.assertEqual(inference["state"], "loading")
        self.assertEqual(inference["load_progress"]["device"], "nvme0n1")
        self.assertNotIn("progress_percent", inference)
        progress.assert_called_once_with("/srv/models/model.gguf")

    def test_unavailable_health_is_not_labeled_as_model_loading(self) -> None:
        with patch.object(
            cluster_monitor,
            "http_json",
            return_value=(503, {"error": {"message": "Server overloaded"}}),
        ):
            inference = cluster_monitor.collect_llama(
                {"llama_url": "http://127.0.0.1:8081", "model_file": ""}
            )

        self.assertEqual(inference["state"], "unavailable")
        self.assertNotIn("load_progress", inference)

    def test_status_shows_model_loading_and_sampled_disk_rate(self) -> None:
        rendered = cluster_dashboard.render_status(
            {
                "status": "degraded",
                "nodes": [
                    {
                        "hostname": "mighty-ai2",
                        "role": "peer",
                        "status": "degraded",
                        "memory": {},
                        "gpu_memory": {},
                        "users": {},
                        "services": {},
                        "model_load_progress": {
                            "sectors_read_per_minute": 120000.0,
                        },
                    }
                ],
                "errors": ["mighty-ai2: llama-server is loading the model"],
            }
        )

        self.assertIn("mighty-ai2; model loading, disk reads 120,000 sectors/min", rendered)
        self.assertIn("mighty-ai2: llama-server is loading the model", rendered)

    def test_detailed_telemetry_explains_disk_rate_is_not_model_progress(self) -> None:
        rendered = cluster_dashboard.render_detailed_telemetry(
            {
                "cluster": {
                    "status": "degraded",
                    "nodes": [
                        {
                            "hostname": "mighty-ai2",
                            "role": "peer",
                            "status": "degraded",
                            "inference": {
                                "ready": False,
                                "state": "loading",
                                "health": {"status_code": 503},
                                "load_progress": {
                                    "sectors_read_per_minute": 120000.0,
                                    "mib_per_minute": 58.6,
                                },
                            },
                        }
                    ],
                }
            }
        )

        self.assertIn("State: loading", rendered)
        self.assertIn("120,000 sectors/min", rendered)
        self.assertIn("58.6 MiB/min", rendered)
        self.assertIn("not model-specific progress or ETA", rendered)


class ClusterNetworkTests(unittest.TestCase):
    def test_local_llama_listener_is_reported_up(self) -> None:
        completed = subprocess.CompletedProcess(
            args=["ss"],
            returncode=0,
            stdout=(
                "LISTEN 0 4096 10.200.0.1:8081 0.0.0.0:*\n"
                "LISTEN 0 4096 10.200.0.1:8765 0.0.0.0:*\n"
            ),
            stderr="",
        )
        with patch.object(
            cluster_monitor.subprocess, "run", return_value=completed
        ) as run:
            network = cluster_monitor.collect_network(
                {
                    "cluster_iface": "",
                    "local_ip": "10.200.0.1",
                    "peer_ip": "10.200.0.2",
                    "llama_port": 8081,
                },
                role="server",
            )

        self.assertTrue(network["llama_listener"])
        self.assertNotIn("llama_listener_error", network)
        self.assertEqual(run.call_args.args[0], ["ss", "-ltn"])

    def test_missing_local_llama_listener_is_reported(self) -> None:
        completed = subprocess.CompletedProcess(
            args=["ss"],
            returncode=0,
            stdout="LISTEN 0 4096 127.0.0.1:3000 0.0.0.0:*\n",
            stderr="",
        )
        with patch.object(
            cluster_monitor.subprocess, "run", return_value=completed
        ):
            network = cluster_monitor.collect_network(
                {
                    "cluster_iface": "",
                    "local_ip": "10.200.0.2",
                    "peer_ip": "10.200.0.1",
                    "llama_port": 8081,
                },
                role="peer",
            )

        self.assertFalse(network["llama_listener"])
        self.assertEqual(
            network["llama_listener_error"],
            "no local listener on 10.200.0.2:8081",
        )


SIGNAL_ENVIRONMENT = "\n".join(
    (
        "MODEL_QUANT=AP-Q5_K_M",
        "MODEL_REVISION=main",
        "MMPROJ_FILE=/srv/models/mmproj-F16.gguf",
        "MTP_FILE=/srv/models/mtp/Qwen3.8-Flash-Next-MTP-Q8_0.gguf",
        "KV_CACHE_TYPE=q8_0",
        "PARALLEL_SLOTS=3",
        "CONTEXT_PER_SLOT=196608",
    )
)

SIGNAL_UNIT = "\n".join(
    (
        "[Service]",
        "ExecStart=/usr/local/bin/llama-server \\",
        "  --parallel 3 \\",
        "  --ctx-size 196608 \\",
        "  --cache-type-k q8_0 \\",
        "  --cache-type-v q8_0 \\",
        "  --mmproj /srv/models/mmproj-F16.gguf \\",
        "  --spec-type draft-mtp \\",
        "  --model-draft /srv/models/mtp/Qwen3.8-Flash-Next-MTP-Q8_0.gguf \\",
        "  --no-spec-draft-backend-sampling \\",
        "  --temp 0.6",
    )
)


class PeerConfigurationTests(unittest.TestCase):
    def test_peer_configuration_checks_its_local_llama_server(self) -> None:
        environment = "NODE_ROLE=peer\n" + SIGNAL_ENVIRONMENT
        with (
            patch.object(cluster_tests.Path, "read_text", return_value=environment),
            patch.object(cluster_tests, "_unit_text", return_value=SIGNAL_UNIT),
            patch.object(
                cluster_tests,
                "service_state",
                return_value={"active": True, "state": "active"},
            ),
            patch.object(
                cluster_tests,
                "http_json",
                side_effect=[
                    (200, {"status": "ok"}),
                    (200, {"total_slots": 3, "modalities": {"vision": True}}),
                    (200, [{"n_ctx": 196608} for _ in range(3)]),
                ],
            ),
        ):
            result = cluster_tests.configuration_test(
                {
                    "role": "peer",
                    "local_ip": "10.200.0.2",
                    "peer_ip": "10.200.0.1",
                    "llama_url": "http://127.0.0.1:8081",
                    "expected_parallel_slots": 3,
                    "expected_context_per_slot": 196608,
                }
            )

        self.assertTrue(result.ok, result.render())
        self.assertIn(
            "[PASS] systemd enables draft-MTP with "
            "/srv/models/mtp/Qwen3.8-Flash-Next-MTP-Q8_0.gguf",
            result.lines,
        )
        self.assertIn(
            "[PASS] local llama-server health endpoint reports ready",
            result.lines,
        )


class DashboardCapacityTests(unittest.TestCase):
    def test_capacity_activity_is_limited_to_requested_slot_ids(self) -> None:
        slots = [
            {"id": 0, "is_processing": True, "n_ctx": 262144},
            {"id": 1, "is_processing": True, "n_ctx": 262144},
            {"id": 2, "is_processing": True, "n_ctx": 262144},
        ]

        selected = cluster_tests._capacity_test_slots(slots, target_parallel=1)

        self.assertEqual([slot["id"] for slot in selected], [0])

    def test_capacity_request_ignores_end_of_sequence(self) -> None:
        started = threading.Event()
        release = threading.Event()
        captured: list[dict[str, object]] = []
        response = {
            "tokens_evaluated": 3,
            "truncated": False,
            "timings": {
                "prompt_n": 3,
                "predicted_n": 2,
                "prompt_ms": 3.0,
                "predicted_ms": 2.0,
            },
        }

        def fake_http_json(url: str, timeout: float) -> tuple[int, object]:
            if url.endswith("/health"):
                return 200, {"status": "ok"}
            started.wait(timeout=1)
            release.set()
            return 200, [{"id": 0, "is_processing": True, "n_ctx": 101}]

        def fake_post_json(
            url: str, body: dict[str, object], timeout: float
        ) -> tuple[int, object]:
            captured.append(body)
            started.set()
            release.wait(timeout=1)
            return 200, response

        with (
            patch.object(cluster_tests, "http_json", side_effect=fake_http_json),
            patch.object(
                cluster_tests, "_post_json", side_effect=fake_post_json
            ),
        ):
            result = cluster_tests.capacity_test(
                {
                    "llama_url": "http://127.0.0.1:8081",
                    "metrics_db": "",
                },
                context_tokens=101,
                input_tokens=3,
                output_tokens=2,
                parallel=1,
                record_metrics=False,
            )

        self.assertTrue(result.ok, result.render())
        self.assertEqual(len(captured), 1)
        self.assertTrue(captured[0]["ignore_eos"])
        self.assertEqual(captured[0]["n_predict"], 2)

    def test_capacity_retries_transient_generation_error(self) -> None:
        generation_error = 500, {
            "error": {
                "code": 500,
                "message": (
                    "The model produced output that does not match the "
                    "expected Content-only format"
                ),
                "type": "server_error",
            }
        }
        success = 200, {
            "tokens_evaluated": 3,
            "truncated": False,
            "timings": {
                "prompt_n": 3,
                "predicted_n": 2,
                "prompt_ms": 3.0,
                "predicted_ms": 2.0,
            },
        }
        attempts: list[dict[str, object]] = []

        def fake_http_json(url: str, timeout: float) -> tuple[int, object]:
            if url.endswith("/health"):
                return 200, {"status": "ok"}
            return 200, [{"id": 0, "is_processing": True, "n_ctx": 101}]

        def fake_post_json(
            url: str, body: dict[str, object], timeout: float
        ) -> tuple[int, object]:
            attempts.append(body)
            return generation_error if len(attempts) == 1 else success

        with (
            patch.object(cluster_tests, "http_json", side_effect=fake_http_json),
            patch.object(
                cluster_tests, "_post_json", side_effect=fake_post_json
            ),
        ):
            result = cluster_tests.capacity_test(
                {
                    "llama_url": "http://127.0.0.1:8081",
                    "metrics_db": "",
                },
                context_tokens=101,
                input_tokens=3,
                output_tokens=2,
                parallel=1,
                record_metrics=False,
            )

        self.assertTrue(result.ok, result.render())
        self.assertEqual(len(attempts), 2)
        self.assertTrue(
            any("retried 1 time(s)" in line for line in result.lines),
            result.render(),
        )

    def test_capacity_fails_after_exhausting_generation_error_retries(
        self,
    ) -> None:
        generation_error = 500, {
            "error": {
                "code": 500,
                "message": (
                    "The model produced output that does not match the "
                    "expected Content-only format"
                ),
                "type": "server_error",
            }
        }
        attempts: list[dict[str, object]] = []

        def fake_http_json(url: str, timeout: float) -> tuple[int, object]:
            if url.endswith("/health"):
                return 200, {"status": "ok"}
            return 200, [{"id": 0, "is_processing": True, "n_ctx": 101}]

        def fake_post_json(
            url: str, body: dict[str, object], timeout: float
        ) -> tuple[int, object]:
            attempts.append(body)
            return generation_error

        with (
            patch.object(cluster_tests, "http_json", side_effect=fake_http_json),
            patch.object(
                cluster_tests, "_post_json", side_effect=fake_post_json
            ),
        ):
            result = cluster_tests.capacity_test(
                {
                    "llama_url": "http://127.0.0.1:8081",
                    "metrics_db": "",
                },
                context_tokens=101,
                input_tokens=3,
                output_tokens=2,
                parallel=1,
                record_metrics=False,
            )

        self.assertFalse(result.ok, result.render())
        self.assertEqual(
            len(attempts), cluster_tests.CAPACITY_GENERATION_ERROR_RETRIES + 1
        )
        self.assertTrue(
            any(
                f"retried {cluster_tests.CAPACITY_GENERATION_ERROR_RETRIES} "
                "time(s)" in line
                for line in result.lines
            ),
            result.render(),
        )

    def test_capacity_wrapper_accepts_runner_progress(self) -> None:
        app = cluster_dashboard.DashboardApp({})

        def outer_progress(*args: object, **kwargs: object) -> None:
            return None

        def runner_progress(*args: object, **kwargs: object) -> None:
            return None

        with patch.object(app, "_run", return_value=()) as run:
            app.run_capacity(
                context_tokens=196608,
                output_tokens=1,
                parallel=3,
                progress=outer_progress,
            )
            execute = run.call_args.args[1]

        cancel_event = threading.Event()
        expected = cluster_dashboard.TestResult("capacity", True)
        with patch.object(
            cluster_dashboard, "capacity_all_nodes_series", return_value=expected
        ) as capacity:
            result = execute(
                {"llama_url": "http://127.0.0.1:8081"},
                cancel_event=cancel_event,
                progress=runner_progress,
            )

        self.assertIs(result, expected)
        capacity.assert_called_once_with(
            {"llama_url": "http://127.0.0.1:8081"},
            context_tokens=196608,
            input_tokens=None,
            output_tokens=1,
            parallel=3,
            warmup=True,
            repetitions=3,
            cancel_event=cancel_event,
            progress=runner_progress,
        )


class DashboardRestartTests(unittest.TestCase):
    def test_restart_starts_restricted_helper(self) -> None:
        app = cluster_dashboard.DashboardApp({"role": "server"})
        completed = subprocess.CompletedProcess(
            args=["systemctl"],
            returncode=0,
            stdout="",
            stderr="",
        )
        with (
            patch.object(
                cluster_dashboard.subprocess, "run", return_value=completed
            ) as run,
            patch.object(
                app,
                "refresh",
                return_value=("status", "history", "errors", "details"),
            ),
        ):
            response = app.restart_server("controller")

        self.assertTrue(response[0].startswith("[PASS]"))
        run.assert_called_once_with(
            ["systemctl", "start", "qwen3d8-server-restart.service"],
            check=False,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def test_restart_refuses_while_test_is_running(self) -> None:
        app = cluster_dashboard.DashboardApp({"role": "server"})
        app._active_test = "capacity test"
        with patch.object(
            app,
            "refresh",
            return_value=("status", "history", "errors", "details"),
        ):
            response = app.restart_server()

        self.assertTrue(response[0].startswith("[FAIL]"))
        self.assertIn("capacity test is running", response[0])


class DashboardComfyuiRestartTests(unittest.TestCase):
    def setUp(self) -> None:
        self.refresh_result = ("summary", "history", "errors", "details")

    def test_controller_restart_uses_restricted_helper(self) -> None:
        app = cluster_dashboard.DashboardApp({"role": "server"})
        completed = subprocess.CompletedProcess(
            args=["systemctl"],
            returncode=0,
            stdout="",
            stderr="",
        )

        with (
            patch.object(
                cluster_dashboard.subprocess, "run", return_value=completed
            ) as run,
            patch.object(app, "refresh", return_value=self.refresh_result),
        ):
            output, *_ = app.restart_comfyui("controller")

        self.assertIn("[PASS]", output)
        self.assertIn("controller: restart requested", output)
        run.assert_called_once_with(
            [
                "systemctl",
                "start",
                cluster_dashboard.COMFYUI_RESTART_UNIT,
            ],
            check=False,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def test_peer_restart_uses_private_agent_and_token(self) -> None:
        app = cluster_dashboard.DashboardApp(
            {
                "role": "server",
                "peer_agent_url": "http://10.200.0.2:8765/",
                "peer_agent_token_file": "/run/peer-token",
            }
        )

        with (
            patch.object(
                cluster_dashboard, "read_token", return_value="test-token"
            ),
            patch.object(
                cluster_dashboard,
                "http_post_json",
                return_value=(202, {"status": "accepted"}),
            ) as post,
            patch.object(app, "refresh", return_value=self.refresh_result),
        ):
            output, *_ = app.restart_comfyui("peer")

        self.assertIn("[PASS]", output)
        self.assertIn("peer: restart requested", output)
        post.assert_called_once_with(
            "http://10.200.0.2:8765/actions/restart-comfyui",
            {},
            timeout=30,
            headers={"X-Cluster-Agent-Token": "test-token"},
        )

    def test_both_restart_attempts_controller_after_peer_failure(self) -> None:
        app = cluster_dashboard.DashboardApp(
            {
                "role": "server",
                "peer_agent_url": "http://10.200.0.2:8765",
            }
        )
        completed = subprocess.CompletedProcess(
            args=["systemctl"],
            returncode=0,
            stdout="",
            stderr="",
        )

        with (
            patch.object(
                cluster_dashboard,
                "http_post_json",
                return_value=(500, {"error": "worker helper failed"}),
            ),
            patch.object(
                cluster_dashboard.subprocess, "run", return_value=completed
            ) as run,
            patch.object(app, "refresh", return_value=self.refresh_result),
        ):
            output, *_ = app.restart_comfyui("both")

        self.assertIn("[FAIL]", output)
        self.assertIn("worker helper failed", output)
        self.assertIn("controller: restart requested", output)
        run.assert_called_once()

    def test_restart_is_refused_while_test_is_running(self) -> None:
        app = cluster_dashboard.DashboardApp({"role": "server"})
        app._active_test = "capacity test"

        with (
            patch.object(cluster_dashboard.subprocess, "run") as run,
            patch.object(cluster_dashboard, "http_post_json") as post,
            patch.object(app, "refresh", return_value=self.refresh_result),
        ):
            output, *_ = app.restart_comfyui("both")

        self.assertIn("[FAIL]", output)
        self.assertIn("capacity test", output)
        run.assert_not_called()
        post.assert_not_called()


class NodeAgentComfyuiRestartTests(unittest.TestCase):
    def test_action_endpoint_enforces_token_and_starts_helper(self) -> None:
        server = cluster_node_agent.ThreadingHTTPServer(
            ("127.0.0.1", 0),
            cluster_node_agent.AgentHandler,
        )
        server.agent_config = {
            "role": "peer",
            "peer_ip": "127.0.0.1",
        }
        server.agent_role = "peer"
        server.agent_token = "test-token"
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        port = int(server.server_address[1])
        completed = subprocess.CompletedProcess(
            args=["systemctl"],
            returncode=0,
            stdout="",
            stderr="",
        )

        try:
            with patch.object(
                cluster_node_agent.subprocess, "run", return_value=completed
            ) as run:
                forbidden_status, _ = cluster_monitor.http_post_json(
                    f"http://127.0.0.1:{port}/actions/restart-comfyui",
                    {},
                )
                accepted_status, body = cluster_monitor.http_post_json(
                    f"http://127.0.0.1:{port}/actions/restart-comfyui",
                    {},
                    headers={"X-Cluster-Agent-Token": "test-token"},
                )
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=2)

        self.assertEqual(forbidden_status, 403)
        self.assertEqual(accepted_status, 202)
        self.assertEqual(body["status"], "accepted")
        run.assert_called_once()

    def test_action_allows_only_configured_controller_on_peer(self) -> None:
        config = {"role": "peer", "peer_ip": "10.200.0.1"}

        self.assertTrue(
            cluster_node_agent.controller_action_allowed(
                config, "10.200.0.1"
            )
        )
        self.assertFalse(
            cluster_node_agent.controller_action_allowed(
                config, "10.200.0.99"
            )
        )
        self.assertFalse(
            cluster_node_agent.controller_action_allowed(
                {"role": "server", "peer_ip": "10.200.0.2"},
                "10.200.0.2",
            )
        )

    def test_peer_action_starts_only_restricted_helper(self) -> None:
        completed = subprocess.CompletedProcess(
            args=["systemctl"],
            returncode=0,
            stdout="",
            stderr="",
        )

        with patch.object(
            cluster_node_agent.subprocess, "run", return_value=completed
        ) as run:
            status, body = cluster_node_agent.request_comfyui_restart(
                {"role": "peer"}
            )

        self.assertEqual(status, 202)
        self.assertEqual(body["status"], "accepted")
        run.assert_called_once_with(
            [
                "systemctl",
                "start",
                cluster_node_agent.COMFYUI_RESTART_UNIT,
            ],
            check=False,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def test_controller_agent_cannot_start_comfyui_helper(self) -> None:
        with patch.object(cluster_node_agent.subprocess, "run") as run:
            status, body = cluster_node_agent.request_comfyui_restart(
                {"role": "server"}
            )

        self.assertEqual(status, 400)
        self.assertEqual(body["status"], "invalid_role")
        run.assert_not_called()


class InstalledConfigurationTests(unittest.TestCase):
    def test_renders_latest_capacity_parameters(self) -> None:
        rendered = cluster_dashboard.render_token_history(
            {
                "windows": [],
                "latest": {
                    "test_name": "Capacity test",
                    "recorded_at_iso": "2026-09-15T07:00:00+00:00",
                    "details": {
                        "parameters": {
                            "context_tokens": 262144,
                            "input_tokens": 260000,
                            "output_tokens": 2048,
                            "parallel_slots": 3,
                            "safety_margin_tokens": 96,
                            "timeout_seconds": 14400,
                        }
                    },
                },
            }
        )

        self.assertIn("## Capacity test results", rendered)
        self.assertIn(
            "**Parameters:** context 262,144 tokens/slot  |  "
            "input 260,000 tokens  |  output 2,048 tokens  |  "
            "parallel 3 slots  |  safety margin 96 tokens  |  "
            "timeout 240 min",
            rendered,
        )

    def test_renders_installed_model_settings(self) -> None:
        rendered = cluster_dashboard.render_installed_configuration(
            {
                "model_alias": "qwen3.8-flash-next-q5",
                "model_quant": "AP-Q5_K_M",
                "mtp_file": "/srv/models/mtp/Qwen3.8-Flash-Next-MTP-Q8_0.gguf",
                "kv_cache_type": "q8_0",
                "installed_context_per_slot": 196608,
                "installed_parallel_slots": 3,
            }
        )

        self.assertIn("## Installed model configuration", rendered)
        self.assertIn(
            "| qwen3.8-flash-next-q5 | AP-Q5_K_M | "
            "196,608 tokens per slot (192 Ki) | Native | q8_0 | "
            "MTP (Q8_0 draft) | 3 |",
            rendered,
        )

    def test_renders_yarn_configuration(self) -> None:
        rendered = cluster_dashboard.render_installed_configuration(
            {
                "model_alias": "qwen3.8-flash-next-q5",
                "model_quant": "AP-Q5_K_M",
                "installed_context_per_slot": 524288,
                "installed_parallel_slots": 3,
                "native_context_per_slot": 262144,
                "context_scaling": "yarn",
                "yarn_rope_scale": 2,
            }
        )

        self.assertIn(
            "524,288 tokens per slot (512 Ki) | "
            "YaRN 2x from 262,144 tokens",
            rendered,
        )


class CapacityTimeoutTests(unittest.TestCase):
    def test_default_timeout_scales_with_workload(self) -> None:
        timeout = cluster_tests._capacity_timeout(
            {},
            input_tokens=524288,
            output_tokens=0,
            parallel_slots=3,
        )

        # Baseline is one 524,288-token slot per node; a 3x workload gets
        # 3600 * safety 2 * 3 = 21600 seconds.
        self.assertEqual(timeout, 21600)

    def test_explicit_timeout_overrides_automatic_timeout(self) -> None:
        timeout = cluster_tests._capacity_timeout(
            {"capacity_timeout": 7200},
            input_tokens=524288,
            output_tokens=0,
            parallel_slots=3,
        )

        self.assertEqual(timeout, 7200)

    def test_capacity_series_reports_median_and_excludes_warmup(self) -> None:
        summaries = iter(
            [
                {
                    "prompt_tokens_per_second": 10.0,
                    "generation_tokens_per_second": 20.0,
                    "aggregate_tokens_per_second": 15.0,
                    "wall_seconds": 4.0,
                },
                {
                    "prompt_tokens_per_second": 30.0,
                    "generation_tokens_per_second": 40.0,
                    "aggregate_tokens_per_second": 35.0,
                    "wall_seconds": 2.0,
                },
                {
                    "prompt_tokens_per_second": 20.0,
                    "generation_tokens_per_second": 30.0,
                    "aggregate_tokens_per_second": 25.0,
                    "wall_seconds": 3.0,
                },
                {
                    "prompt_tokens_per_second": 40.0,
                    "generation_tokens_per_second": 50.0,
                    "aggregate_tokens_per_second": 45.0,
                    "wall_seconds": 1.0,
                },
            ]
        )

        def fake_capacity_test(*args: object, **kwargs: object) -> cluster_tests.TestResult:
            summary = next(summaries)
            return cluster_tests.TestResult(
                "capacity",
                True,
                details={
                    "parameters": {
                        "context_tokens": 73824,
                        "input_tokens": 65536,
                        "output_tokens": 8192,
                        "parallel_slots": 1,
                    },
                    "token_rate_summary": summary,
                    "token_metrics": [],
                },
            )

        with patch.object(cluster_tests, "capacity_test", side_effect=fake_capacity_test):
            result = cluster_tests.capacity_test_series(
                {"metrics_db": ""},
                warmup=True,
                repetitions=3,
            )

        self.assertTrue(result.ok, result.render())
        self.assertEqual(
            result.details["median"]["prompt_tokens_per_second"], 30.0
        )
        self.assertEqual(
            result.details["median"]["generation_tokens_per_second"], 40.0
        )
        self.assertEqual(len(result.details["samples"]), 3)


class DashboardConfigurationTests(unittest.TestCase):
    def test_defaults_to_one_installed_parallel_slot(self) -> None:
        with patch.object(
            cluster_monitor,
            "parse_env_file",
            side_effect=[{}, {}],
        ):
            config = cluster_monitor.load_config()

        self.assertEqual(config["parallel_slots"], 1)
        self.assertEqual(config["expected_parallel_slots"], 1)
        self.assertEqual(config["context_per_slot"], 524288)
        self.assertEqual(config["expected_context_per_slot"], 524288)
        self.assertEqual(config["context_scaling"], "yarn")
        self.assertEqual(config["yarn_rope_scale"], 2.0)
        self.assertEqual(config["expected_model_quant"], "AP-Q5_K_M")
        self.assertEqual(config["expected_model_revision"], "main")
        self.assertEqual(config["expected_kv_cache_type"], "q8_0")
        self.assertNotIn("/srv/llama-rpc-cache", config["paths"])

    def test_preserves_smaller_timing_defaults_over_installed_capacity(self) -> None:
        cluster_environment = {
            "NODE_ROLE": "server",
            "PARALLEL_SLOTS": "3",
            "CONTEXT_PER_SLOT": "524288",
        }
        dashboard_config = (
            '{"capacity_test_input_tokens":65536,'
            '"capacity_test_context_tokens":73824,'
            '"capacity_test_output_tokens":8192,'
            '"capacity_test_parallel_slots":1,'
            '"capacity_test_warmup":true,'
            '"capacity_test_repetitions":3}'
        )
        with (
            patch.object(
                cluster_monitor,
                "parse_env_file",
                side_effect=[cluster_environment, {}],
            ),
            patch.object(
                cluster_monitor.Path,
                "read_text",
                return_value=dashboard_config,
            ),
        ):
            config = cluster_monitor.load_config("/etc/qwen3d8/dashboard.json")

        self.assertEqual(config["capacity_test_input_tokens"], 65536)
        self.assertEqual(config["capacity_test_context_tokens"], 73824)
        self.assertEqual(config["capacity_test_output_tokens"], 8192)
        self.assertEqual(config["capacity_test_parallel_slots"], 1)
        self.assertTrue(config["capacity_test_warmup"])
        self.assertEqual(config["capacity_test_repetitions"], 3)

    def test_loads_yarn_settings_from_cluster_environment(self) -> None:
        cluster_environment = {
            "NODE_ROLE": "server",
            "PARALLEL_SLOTS": "3",
            "CONTEXT_PER_SLOT": "524288",
            "NATIVE_CONTEXT_PER_SLOT": "262144",
            "CONTEXT_SCALING": "yarn",
            "YARN_ROPE_SCALE": "2",
        }
        with patch.object(
            cluster_monitor,
            "parse_env_file",
            side_effect=[cluster_environment, {}],
        ):
            config = cluster_monitor.load_config()

        self.assertEqual(config["expected_context_per_slot"], 524288)
        self.assertEqual(config["capacity_test_context_tokens"], 524288)
        self.assertEqual(config["native_context_per_slot"], 262144)
        self.assertEqual(config["context_scaling"], "yarn")
        self.assertEqual(config["yarn_rope_scale"], 2.0)


class YarnConfigurationTests(unittest.TestCase):
    def _server_configuration(
        self,
        vision: bool | None = True,
        projector: str | None = "/srv/models/mmproj-F16.gguf",
        projector_disabled: str | None = None,
    ) -> cluster_tests.TestResult:
        environment = "\n".join(
            (
                "NODE_ROLE=server",
                "MODEL_QUANT=AP-Q5_K_M",
                "MODEL_REVISION=main",
                "MMPROJ_FILE=/srv/models/mmproj-F16.gguf",
                "MTP_FILE=/srv/models/mtp/Qwen3.8-Flash-Next-MTP-Q8_0.gguf",
                "KV_CACHE_TYPE=q8_0",
                "PARALLEL_SLOTS=3",
                "CONTEXT_PER_SLOT=524288",
                "NATIVE_CONTEXT_PER_SLOT=262144",
                "CONTEXT_SCALING=yarn",
                "YARN_ROPE_SCALE=2",
                "YARN_MODEL_CONTEXT_OVERRIDE=qwen4exp.context_length=int:524288",
            )
        )
        unit = "\n".join(
            (
                "[Service]",
                "ExecStart=/usr/local/bin/llama-server \\",
                "  --parallel 3 \\",
                "  --ctx-size 524288 \\",
                "  --cache-type-k q8_0 \\",
                "  --cache-type-v q8_0 \\",
                f"  --mmproj {projector} \\" if projector else "",
                f"  {projector_disabled} \\" if projector_disabled else "",
                "  --spec-type draft-mtp \\",
                "  --model-draft /srv/models/mtp/Qwen3.8-Flash-Next-MTP-Q8_0.gguf \\",
                "  --no-spec-draft-backend-sampling \\",
                "  --override-kv qwen4exp.context_length=int:524288 \\",
                "  --rope-scaling yarn \\",
                "  --rope-scale 2 \\",
                "  --yarn-orig-ctx 262144",
            )
        )
        slots = [{"n_ctx": 524288} for _ in range(3)]
        props: dict[str, object] = {"total_slots": 3}
        if vision is not None:
            props["modalities"] = {"vision": vision}
        with (
            patch.object(cluster_tests.Path, "read_text", return_value=environment),
            patch.object(cluster_tests, "_unit_text", return_value=unit),
            patch.object(
                cluster_tests,
                "service_state",
                return_value={"active": True, "state": "active"},
            ),
            patch.object(
                cluster_tests,
                "http_json",
                side_effect=[
                    (200, {"status": "ok"}),
                    (200, props),
                    (200, slots),
                ],
            ),
        ):
            return cluster_tests.configuration_test(
                {
                    "role": "server",
                    "llama_url": "http://127.0.0.1:8081",
                    "expected_parallel_slots": 3,
                    "expected_context_per_slot": 524288,
                    "native_context_per_slot": 262144,
                }
            )

    def test_server_configuration_validates_yarn_settings(self) -> None:
        result = self._server_configuration()
        self.assertTrue(result.ok, result.render())
        self.assertIn("[PASS] runtime reports vision support", result.lines)
        self.assertIn(
            "[PASS] cluster.env enables YaRN 2x from 262144 tokens",
            result.lines,
        )
        self.assertIn(
            "[PASS] systemd enables YaRN 2x and overrides the model context limit",
            result.lines,
        )

    def test_server_configuration_rejects_unavailable_vision(self) -> None:
        for vision in (False, None):
            with self.subTest(vision=vision):
                result = self._server_configuration(vision=vision)
                self.assertFalse(result.ok)
                self.assertIn(
                    "[FAIL] runtime does not report vision support", result.lines
                )

    def test_server_configuration_rejects_invalid_projector(self) -> None:
        for projector, disabled in (
            (None, None),
            ("/srv/models/other-projector.gguf", None),
            ("/srv/models/mmproj-F16.gguf", "--no-mmproj"),
            ("/srv/models/mmproj-F16.gguf", "--no-mmproj-auto"),
        ):
            with self.subTest(projector=projector, disabled=disabled):
                result = self._server_configuration(
                    projector=projector, projector_disabled=disabled
                )
                self.assertFalse(result.ok)
                self.assertIn(
                    "[FAIL] systemd vision projector is missing, mismatched, or disabled",
                    result.lines,
                )
