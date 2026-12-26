import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import recover_mac as recovery


class RecoveryTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.folder = Path(self.temporary.name)
        self.home = self.folder / "replacement"
        self.root = self.home / "homelab"
        self.root.mkdir(parents=True)
        (self.root / "nix").mkdir()
        (self.root / "nix/flake.nix").write_text("# complete bootstrap release")
        self.restore = recovery.Recovery(self.root, self.home)
        self.restore.account = "replacement"
        self.restore.directory.mkdir(parents=True)
        self.restore.state = {
            "user": "replacement", "home": str(self.home), "source_user": "original",
            "homelab": True, "id": "a" * 32, "steps": ["fetched"], "complete": False,
            "snapshot": "b" * 64, "snapshot_time": "2026-11-12T16:51:33+02:00",
        }
        for relative in recovery.KEYS:
            path = self.restore.data / "private/home" / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b"fixture existing private key: " + relative.encode())
        config = self.restore.data / "private/home/.ssh/config"
        config.write_text("Host fixture\n  IdentityFile /Users/original/.ssh/id_ed25519\n")
        saved = self.restore.data / "infrastructure/nix"
        saved.mkdir(parents=True)
        (saved / "app-sources.json").write_text('{"fixture": {"version": "2"}, "retired": {}}')
        (saved / "flake.lock").write_text('{"nodes": {"root": {"inputs": {}}}, "root": "root", "version": 7}')
        self.restore.state["cache_hashes"] = {
            path.relative_to(self.restore.data).as_posix(): recovery.file_hash(path)
            for path in self.restore.data.rglob("*") if path.is_file()
        }
        self.restore.save()
        (self.restore.directory / "pending").touch()

    def test_other_account_restores_identical_keys_without_overwriting_local_files(self):
        original = self.home / ".zshrc"
        original.write_text("original local shell settings\n")
        with patch.object(recovery, "command"):
            self.restore.validate_cache()
            self.restore.prepare()
        self.assertEqual(json.loads((self.root / "nix/host.json").read_text()),
                         {"username": "replacement", "homelab": True})
        for relative in recovery.KEYS:
            target = self.home / relative
            self.assertEqual(target.read_bytes(), (self.restore.data / "private/home" / relative).read_bytes())
            self.assertEqual(target.stat().st_mode & 0o777, 0o600)
        self.assertEqual((self.home / ".ssh").stat().st_mode & 0o777, 0o700)
        self.assertIn(f"IdentityFile {self.home}/.ssh/id_ed25519", (self.home / ".ssh/config").read_text())
        self.assertFalse((self.root / ".env").exists())
        self.assertEqual((self.restore.directory / "original-dotfiles/.zshrc").read_text(),
                         "original local shell settings\n")
        self.assertEqual((self.root / "nix/flake.nix").read_text(), "# complete bootstrap release")
        self.assertFalse((self.root / "nix/app-sources.json").exists())
        self.restore.prepare()

    def test_complete_archived_flake_is_restored_with_replacement_username(self):
        saved = self.restore.data / "infrastructure/nix"
        (saved / "maintenance").mkdir()
        (saved / "maintenance/verify-nix.sh").write_text("# immutable verifier")
        (saved / "flake.nix").write_text("# exact deployed flake")
        (saved / "host.json").write_text('{"username":"old","homelab":true,"preserved":1}')
        self.restore.restore_source()
        self.restore.restore_source()
        restored = self.root / "nix"
        self.assertEqual((restored / "flake.nix").read_text(), "# exact deployed flake")
        self.assertTrue((restored / "maintenance/verify-nix.sh").is_file())
        self.assertEqual(json.loads((restored / "host.json").read_text())["username"], "replacement")
        self.assertEqual(json.loads((restored / "host.json").read_text())["preserved"], 1)
        self.assertTrue((self.restore.directory / "original-nix/flake.nix").is_file())

    @unittest.skipUnless(shutil.which("initdb"), "PostgreSQL tools unavailable")
    def test_configuration_only_snapshot_creates_empty_local_services(self):
        self.restore.state["format"] = 2
        with patch.object(self.restore, "validate_services_stopped"):
            self.restore.native_data()
            self.restore.native_data()
        self.assertTrue((self.restore.native / "postgresql-19/PG_VERSION").is_file())
        self.assertEqual(list((self.restore.native / "redis").iterdir()), [])

    def test_private_conflicts_are_found_before_any_key_is_written(self):
        target = self.home / ".ssh/id_ed25519.pub"
        target.parent.mkdir()
        target.write_bytes(b"do not replace")
        with self.assertRaisesRegex(ValueError, "refusing replacement"):
            self.restore.private_files()
        self.assertEqual(target.read_bytes(), b"do not replace")
        self.assertFalse((self.home / ".ssh/id_ed25519").exists())

    def test_private_parent_symlink_is_refused_before_any_key_is_written(self):
        outside = self.folder / "outside"
        outside.mkdir()
        (self.home / ".ssh").symlink_to(outside)
        with self.assertRaisesRegex(ValueError, "Symlink"):
            self.restore.private_files()
        self.assertFalse((self.home / ".ssh/id_ed25519").exists())
        self.assertEqual(list(outside.iterdir()), [])

    def test_modified_or_missing_cache_cannot_resume(self):
        target = self.restore.data / "private/home/.ssh/id_ed25519"
        target.write_bytes(b"modified")
        with self.assertRaisesRegex(ValueError, "cache changed"):
            self.restore.validate_cache()
        target.unlink()
        with self.assertRaisesRegex(ValueError, "cache changed"):
            self.restore.validate_cache()

    def archive(self, name, link=None):
        archive = self.folder / "fixture.tar.gz"
        with tarfile.open(archive, "w:gz") as stream:
            info = tarfile.TarInfo(name)
            if link:
                info.type = tarfile.SYMTYPE
                info.linkname = link
                stream.addfile(info)
            else:
                info.size = 7
                info.mode = 0o644
                stream.addfile(info, io.BytesIO(b"fixture"))
        return archive

    def test_archive_rejects_traversal_absolute_paths_and_escaping_links(self):
        for name, link in (("../escaped", None), ("/escaped", None), ("bad-link", "../../escaped")):
            with self.subTest(name=name):
                with patch.object(recovery.shutil, "disk_usage") as disk:
                    disk.return_value.free = 100 * 1024**3
                    with self.assertRaises((ValueError, tarfile.TarError)):
                        recovery.safe_extract(self.archive(name, link), self.folder / "extracted")
        self.assertFalse((self.folder / "escaped").exists())

    def test_extraction_is_private_and_refuses_insufficient_space(self):
        archive = self.archive("nested/key")
        extracted = self.folder / "extracted"
        with patch.object(recovery.shutil, "disk_usage") as disk:
            disk.return_value.free = 0
            with self.assertRaisesRegex(ValueError, "free space"):
                recovery.safe_extract(archive, extracted)
            disk.return_value.free = 100 * 1024**3
            recovery.safe_extract(archive, extracted)
        self.assertEqual(extracted.stat().st_mode & 0o777, 0o700)
        self.assertEqual((extracted / "nested").stat().st_mode & 0o777, 0o700)
        self.assertEqual((extracted / "nested/key").stat().st_mode & 0o777, 0o600)

    def test_nonempty_foreign_postgres_is_refused_even_after_interrupted_publication(self):
        destination = self.restore.native / "postgresql-19"
        destination.mkdir()
        (destination / "PG_VERSION").write_text("19\n")
        self.restore.state["postgres_published"] = True
        with patch.object(recovery, "command") as command:
            with self.assertRaisesRegex(ValueError, "will not be overwritten"):
                self.restore.restore_postgres()
        command.assert_not_called()
        (destination / ".homelab-recovery-id").write_text(self.restore.state["id"])
        self.restore.restore_postgres()

    def test_finish_resumes_cleanup_without_unpausing_on_failure(self):
        self.restore.state["steps"].append("private")
        self.restore.state["steps"].extend(("postgres", "redis"))
        active = self.folder / "active.json"
        active.write_text('{"recovery": false, "user": "replacement", "homelab": true}')
        with patch.object(recovery, "APPLIED_CONFIG", active):
            with patch.object(recovery.shutil, "rmtree", side_effect=OSError("interrupted cleanup")):
                with self.assertRaisesRegex(OSError, "interrupted"):
                    self.restore.finish()
            self.assertTrue(self.restore.state["complete"])
            self.assertTrue((self.restore.directory / "pending").exists())
            self.restore.finish()
        self.assertFalse(self.restore.data.exists())
        self.assertFalse((self.restore.directory / "pending").exists())
        self.assertEqual((self.restore.native / "state-backup.state").read_text(), "success|1794495093\n")

    def test_old_permission_success_cannot_satisfy_fresh_launchd_probe(self):
        report = self.folder / "preflight.json"
        report.write_text('{"status": "success"}')
        unchanged = b"state = not running\nruns = 2\nlast exit code = 0\n"
        with patch.object(recovery, "PREFLIGHT", report), \
             patch.object(recovery, "command", return_value=unchanged), \
             patch.object(recovery.time, "sleep"):
            with self.assertRaisesRegex(ValueError, "Timed out"):
                self.restore.permissions()

    def test_fresh_permission_failure_never_unpauses_jobs(self):
        report = self.folder / "preflight.json"
        report.write_text('{"status": "success"}')
        os.utime(report, ns=(1, 1))
        runs = 2
        def launchctl(*args):
            nonlocal runs
            if "kickstart" in args:
                report.write_text('{"status": "failure"}')
                runs = 3
                return b""
            return f"state = not running\nruns = {runs}\nlast exit code = 1\n".encode()
        with patch.object(recovery, "PREFLIGHT", report), \
             patch.object(recovery, "command", side_effect=launchctl):
            with self.assertRaisesRegex(ValueError, "Console login session preflight failed"):
                self.restore.permissions()
        self.assertTrue((self.restore.directory / "pending").exists())

    def test_ambiguous_snapshot_is_refused_without_download_or_keychain_write(self):
        snapshots = [{"id": prefix + "b" * 56, "time": "2026-11-12T00:00:00Z"} for prefix in ("aaaaaaaa", "aaaaaaab")]
        with patch.object(self.restore, "credentials", return_value={}), \
             patch.object(recovery, "command", return_value=json.dumps(snapshots).encode()), \
             patch.object(recovery, "save_password") as save:
            self.restore.state["steps"] = []
            self.restore.state.pop("snapshot")
            with self.assertRaisesRegex(ValueError, "ambiguous"):
                self.restore.fetch("aaaaaaa")
        save.assert_not_called()

    def test_authenticated_download_is_extracted_privately_and_pinned_for_resume(self):
        archive = self.folder / "download-fixture.tar.gz"
        with tarfile.open(archive, "w:gz") as stream:
            stream.add(self.restore.data, arcname=".")
        encrypted_output = archive.read_bytes()
        snapshots = [{
            "id": "b" * 64, "time": self.restore.state["snapshot_time"],
            "paths": ["/Users/original/Library/Application Support/Homelab/mac-state.fixture/mac-state.tar.gz"],
        }]
        environment = {"AWS_ACCESS_KEY_ID": "fixture-id", "AWS_SECRET_ACCESS_KEY": "fixture-secret",
                       "RESTIC_REPOSITORY": "local:fixture", "RESTIC_PASSWORD": "fixture-password"}
        def commands(*args, **kwargs):
            return json.dumps(snapshots).encode() if args[:2] == ("restic", "snapshots") else b"fixture"
        def download(*args, **kwargs):
            kwargs["stdout"].write(encrypted_output)
            return subprocess.CompletedProcess(args, 0)
        self.restore.state["steps"] = []
        with patch.object(self.restore, "credentials", return_value=environment), \
             patch.dict(os.environ, {}, clear=True), \
             patch.object(recovery, "command", side_effect=commands), \
             patch.object(recovery.subprocess, "run", side_effect=download), \
             patch.object(recovery, "save_password") as save, \
             patch.object(recovery.shutil, "disk_usage") as disk:
            disk.return_value.free = 100 * 1024**3
            self.restore.fetch()
            self.assertEqual(save.call_count, 4)
            self.assertEqual(self.restore.state["snapshot"], "b" * 64)
            self.assertEqual(self.restore.state["source_user"], "original")
            self.assertIn("fetched", self.restore.state["steps"])
            self.restore.fetch()
            self.assertEqual(save.call_count, 4)
        self.restore.validate_cache()
        self.assertEqual((self.restore.directory / "archive.tar.gz").stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.restore.data.stat().st_mode & 0o777, 0o700)


class RealPostgresRecoveryTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("initdb") and shutil.which("pg_ctl"), "PostgreSQL tools not installed")
    def test_logical_restore_preserves_original_owner_and_adds_replacement_login(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            restored = recovery.Recovery(root, root / "home")
            restored.account = "replacement"
            restored.directory.mkdir(parents=True)
            restored.state = {"source_user": "original", "id": "a" * 32}
            restored.save()
            source = restored.data / "native/postgresql-18"
            source.mkdir(parents=True)
            (source / "cluster.sql").write_text(
                "CREATE ROLE original;\nALTER ROLE original WITH SUPERUSER LOGIN;\n"
                "CREATE DATABASE fixture OWNER original;\n\\connect fixture\n"
                "CREATE TABLE recovered (value text);\nINSERT INTO recovered VALUES ('preserved');\n"
            )
            (source / "pg_hba.conf").write_text("local all all trust\nhost all all 127.0.0.1/32 trust\n")
            (source / "pg_ident.conf").write_text("")
            (source / "postgresql.auto.conf").write_text("")
            restored.restore_postgres()
            pgctl = Path(shutil.which("pg_ctl")).resolve()
            destination = restored.native / "postgresql-19"
            with tempfile.TemporaryDirectory(prefix="homelab-verify-", dir="/private/tmp") as socket:
                recovery.command(pgctl, "-D", destination, "-l", root / "postgres.log",
                                 "-o", f"-k {socket} -p 55439 -c listen_addresses=''", "-w", "start")
                try:
                    value = recovery.command("psql", "-X", "-w", "-h", socket, "-p", "55439",
                                             "-U", "replacement", "-d", "fixture", "-Atc", "SELECT value FROM recovered")
                    self.assertEqual(value.strip(), b"preserved")
                finally:
                    recovery.command(pgctl, "-D", destination, "-m", "fast", "-w", "stop")


@unittest.skipUnless(shutil.which("nix"), "Nix not installed")
class PortableNixProfileTests(unittest.TestCase):
    def test_background_backups_are_enabled_only_for_the_active_server_profile(self):
        expression = """c: {
          backups = c.home-manager.users.replacement.launchd.agents ? state-backup;
          curator = c.launchd.user.agents.keepsake.serviceConfig.ProgramArguments or [];
          schedule = c.launchd.user.agents.keepsake.serviceConfig.StartCalendarInterval or null;
          runners = builtins.attrNames c.services.github-runners;
        }"""
        with tempfile.TemporaryDirectory() as folder:
            source = Path(folder).resolve() / "nix"
            shutil.copytree(ROOT / "nix", source, symlinks=True,
                            ignore=shutil.ignore_patterns("__pycache__", "result"))
            (source / "host.json").write_text('{"username": "replacement", "homelab": true, "keepsake": true}')
            for name in ("mac-mini", "mac-mini-recovery"):
                with self.subTest(profile=name):
                    result = subprocess.check_output(
                        ["nix", "--extra-experimental-features", "nix-command flakes", "eval", "--json",
                         f"path:{source}#darwinConfigurations.{name}.config", "--apply", expression],
                        text=True,
                    )
                    command = ["/Users/replacement/Applications/Keepsake.app/Contents/MacOS/Keepsake", "--scheduled"]
                    self.assertEqual(json.loads(result), {
                        "backups": name == "mac-mini", "runners": [],
                        "curator": command if name == "mac-mini" else [],
                        "schedule": {
                            "Day": 1, "Hour": 19, "Minute": 15, "Month": None, "Weekday": None,
                        } if name == "mac-mini" else None,
                    })

    def test_bootstrap_uses_pinned_tools_with_apple_python_first(self):
        with tempfile.TemporaryDirectory() as folder:
            script = """
                source "$1/scripts/recover-mac.sh"
                load_recovery_tools "$1" "$2"
                "$RECOVERY_PYTHON" -B -c 'import hashlib, inspect, os, sys, tarfile; assert os.path.realpath(sys.executable).startswith("/nix/store/") and hasattr(hashlib, "file_digest") and "filter" in inspect.signature(tarfile.TarFile.extractall).parameters'
                test "$(command -v restic)" = "$2/restic/bin/restic"
            """
            # Give the bootstrap only Apple's Python and a Nix client before it selects its tools.
            bindir = Path(folder) / "bin"
            bindir.mkdir()
            (bindir / "nix").symlink_to(shutil.which("nix"))
            result = subprocess.run(["/bin/bash", "-c", script, "bash", str(ROOT), folder],
                                    env=os.environ | {"PATH": f"/usr/bin:/bin:{bindir}"},
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)

    def test_other_user_workstation_and_recovery_profiles_have_no_background_services(self):
        expression = """c: {
          user = c.system.primaryUser;
          home = c.home-manager.users.replacement.home.homeDirectory;
          jobs = builtins.attrNames c.home-manager.users.replacement.launchd.agents;
          daemons = builtins.attrNames c.launchd.daemons;
          autoLogin = c.system.defaults.loginwindow.autoLoginUser;
          sleep = c.power.sleep.computer;
        }"""
        with tempfile.TemporaryDirectory(prefix="homelab-profile-") as folder:
            source = Path(folder).resolve() / "nix"
            shutil.copytree(ROOT / "nix", source, symlinks=True,
                            ignore=shutil.ignore_patterns(".build", "__pycache__", "result"))
            (source / "host.json").write_text('{"username": "replacement", "homelab": false}')
            for name in ("mac-mini", "mac-mini-recovery"):
                with self.subTest(profile=name):
                    result = subprocess.run(
                        ["nix", "--extra-experimental-features", "nix-command flakes", "eval", "--json",
                         f"path:{source}#darwinConfigurations.{name}.config", "--apply", expression],
                        capture_output=True, text=True,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    config = json.loads(result.stdout)
                    self.assertEqual(config["user"], "replacement")
                    self.assertEqual(config["home"], "/Users/replacement")
                    self.assertEqual(config["jobs"], [])
                    self.assertIsNone(config["autoLogin"])
                    self.assertIsNone(config["sleep"])
                    self.assertNotIn("homelab-update", config["daemons"])
                    self.assertNotIn("github-runner-homelab", config["daemons"])
                    self.assertIn("homelab-update-preflight", config["daemons"])
                    self.assertIn("homelab-keyboard", config["daemons"])
