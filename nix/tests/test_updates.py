import contextlib
import datetime
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import sys
import plistlib

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import update_host as host


class UpdateTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.state = self.root / "state"
        self.state.mkdir()
        self.base = self.root / "base"
        self.base.mkdir()
        self.config = {"source": str(self.base), "home": str(self.root), "user": "fixture", "nix": "/nix/bin/nix"}
        self.queue = self.state / "queued.json"
        self.run = self.state / "runs/20261225T020000Z-00000001"
        self.patch("STATE", self.state)
        self.patch("APPLIED_SOURCE", self.base)

    def patch(self, key, value):
        context = patch.object(host, key, value)
        self.addCleanup(context.stop)
        return context.start()

    def queue_run(self):
        self.run.mkdir(parents=True)
        (self.run / "system").symlink_to(self.base)
        host.write_json(self.run / "candidate.json", {"base_source": self.config["source"], "source": str(self.root / "desired")})
        host.write_json(self.queue, {"directory": str(self.run)})

    def invoke_worker(self):
        path = self.root / "config.json"
        host.write_json(path, self.config)
        with patch.object(host.os, "geteuid", return_value=0), patch.object(host, "locked", contextlib.nullcontext), \
             patch.object(sys, "argv", ["update", "--config", str(path), "--activate-queued"]):
            host.main()

    def test_deferred_candidate_survives_and_success_clears_the_queue(self):
        self.queue_run()
        with patch.object(host, "nightly_window", return_value=False), patch.object(host, "report"), \
             patch.object(host, "as_user") as as_user:
            self.invoke_worker()
            as_user.assert_not_called()
        self.assertTrue(self.queue.exists())
        with patch.object(host, "apply_candidate", return_value=True) as apply:
            self.invoke_worker()
            apply.assert_called_once_with(self.config, self.run)
        self.assertFalse(self.queue.exists())

    def test_scheduler_reuses_queue_and_rejects_candidate_from_old_deployment(self):
        self.config["source"] = "/nix/store/fixture-base"
        self.queue_run()
        with patch.object(host, "nightly_window", return_value=True), patch.object(host, "locked", contextlib.nullcontext), \
             patch.object(host, "stage") as stage, patch.object(host, "submit_worker") as submit, patch.object(host, "report"):
            host.scheduled(self.config)
            submit.assert_called_once()
            stage.assert_not_called()
            self.assertEqual(host.queued_directory(), self.run)
            (self.state / "worker.json").unlink()
            stage.return_value = None
            self.config["source"] = "/nix/store/new-deployment"
            host.scheduled(self.config)
            stage.assert_called_once()
            self.assertFalse(self.queue.exists())

    def test_failed_or_noop_runs_do_not_evict_queued_candidate(self):
        self.queue_run()
        later = self.run.parent / "20261226T020000Z-00000002"
        later.mkdir()
        host.clean_runs()
        self.assertTrue(self.run.exists())
        self.assertFalse(later.exists())
        host.write_json(self.queue, {"directory": str(self.root)})
        with self.assertRaises(ValueError):
            host.queued_directory()

    def test_room_and_changed_inputs_are_required_for_a_build(self):
        host.write_json(self.base / "flake.lock", {"nodes": {}})
        (self.root / ".env").write_text("outside the flake")
        target = self.root / "candidate"
        with patch.object(host.shutil, "disk_usage") as disk, patch.object(host, "run"), patch.object(host, "build") as build:
            disk.return_value.free = 1
            with self.assertRaisesRegex(ValueError, "20 GiB"):
                host.stage(self.config, target)
            disk.return_value.free = 40 * 1024**3
            self.assertIsNone(host.stage(self.config, target))
            self.assertFalse((target / "nix/.env").exists())
            build.assert_not_called()

    def test_monthly_backup_is_checked_without_creating_a_new_snapshot(self):
        self.queue_run()
        with patch.object(host, "nightly_window", side_effect=[True, False]), patch.object(host, "check_inputs"), \
             patch.object(host, "preflight"), patch.object(host, "report"), patch.object(host, "as_user") as backup:
            self.assertFalse(host.apply_candidate(self.config, self.run))
            backup.assert_called_once_with(self.config, "/bin/zsh", str(self.base / "maintenance/backup-r2.sh"),
                                           "--check-age", timeout=60)

    def test_partial_activation_does_not_clear_the_queue_when_etc_has_switched(self):
        self.queue_run()
        desired = self.root / "desired"
        desired.mkdir()
        self.patch("APPLIED_SOURCE", desired)
        self.patch("CURRENT_SYSTEM", self.root)
        with patch.object(host, "nightly_window", return_value=False), patch.object(host, "report"), \
             patch.object(host, "as_user") as service:
            self.assertFalse(host.apply_candidate(self.config, self.run))
            service.assert_not_called()

    def test_recovery_pending_marker_blocks_staging(self):
        file = self.root / "Library/Application Support/Homelab/recovery/pending"
        file.parent.mkdir(parents=True)
        file.touch()
        with patch.object(host, "stage") as stage, patch.object(host, "report"):
            host.scheduled(self.config)
            stage.assert_not_called()

    def test_worker_is_one_shot_in_system_domain(self):
        with patch.object(host, "run") as run:
            host.submit_worker("org.example.homelab.apply.fixture")
        plist = self.state / "worker.plist"
        self.assertFalse(plistlib.loads(plist.read_bytes())["KeepAlive"])
        run.assert_called_once_with("/bin/launchctl", "bootstrap", "system", str(plist))

    def test_window_uses_the_local_clock(self):
        for offset in (-5, 0, 9):
            timezone = datetime.timezone(datetime.timedelta(hours=offset))
            start = datetime.datetime(2026, 1, 5, 2, tzinfo=timezone)
            self.assertFalse(host.nightly_window(start - datetime.timedelta(minutes=1)))
            self.assertTrue(host.nightly_window(start))
            self.assertTrue(host.nightly_window(start + datetime.timedelta(minutes=59)))
            self.assertFalse(host.nightly_window(start + datetime.timedelta(hours=1)))

    def test_refuses_older_inputs(self):
        host.write_json(self.base / "flake.lock", {"nodes": {"pkgs": {"locked": {"lastModified": 12}}}})
        host.write_json(self.root / "flake.lock", {"nodes": {"pkgs": {"locked": {"lastModified": 11}}}})
        with self.assertRaisesRegex(ValueError, "sync-state"):
            host.check_inputs(self.root)
