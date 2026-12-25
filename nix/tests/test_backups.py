import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[2]
RUNTIME = ROOT / "nix/maintenance"
KEYS = (".ssh/id_ed25519", ".ssh/id_ed25519.pub")


class ConfigurationBackupTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.home = self.root / "home"
        self.runtime = self.root / "maintenance"
        self.bin = self.root / "bin"
        self.state = self.home / "Library/Application Support/Homelab"
        self.output = self.root / "archives"
        self.source = self.root / "deployed"
        for directory in (self.runtime, self.bin, self.state, self.output, self.source):
            directory.mkdir(parents=True)
        for key in KEYS:
            path = self.home / key
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("fixture private file")
        (self.source / "flake.nix").write_text("# public configuration")
        (self.source / "flake.lock").write_text("{}")
        (self.runtime / "discord-notify.py").write_text("")
        for name in ("backup-state.sh", "backup-r2.sh"):
            body = (RUNTIME / name).read_text().replace("/etc/homelab/source", str(self.source))
            body = re.sub(r"^export PATH=.*$", f'export PATH="{self.bin}:{os.environ["PATH"]}"', body, flags=re.MULTILINE)
            target = self.runtime / name
            target.write_text(body)
            target.chmod(0o700)
        self.env = os.environ | {"HOME": str(self.home), "USER": "fixture", "RESTIC_REPOSITORY": "local:fixture", "TMPDIR": str(self.root),
                                 "CALLS": str(self.root / "calls"), "TARGET": str(self.root / "path")}
        self.mock("nix", "print sha256-fixture")
        self.mock("security", '[[ "${KEYCHAIN_LOCKED:-0}" == 0 ]] || exit 1; print fixture')
        self.mock("restic", '''
print -r -- "$*" >>"$CALLS"
case "$1" in
  backup) [[ "${FAIL_UPLOAD:-0}" == 0 ]] || exit 3
          print -r -- "${@[-1]}" >"$TARGET"
          print '{"message_type":"summary","snapshot_id":"aaaaaaaa"}' ;;
  snapshots) jq -n --arg p "$(<"$TARGET")" '[{id: ("a"*64), hostname:"mac-mini", tags:["mac-state"], paths:[$p]}]' ;;
esac''')
        for tool in ("psql", "redis-cli", "pg_dumpall"):
            self.mock(tool, "exit 97")

    def mock(self, name, body):
        file = self.bin / name
        file.write_text("#!/bin/zsh\nset -eu\n" + body + "\n")
        file.chmod(0o700)

    def invoke(self, script, *args):
        return subprocess.run(["/bin/zsh", self.runtime / script, *args], env=self.env, capture_output=True, text=True)

    @unittest.skipUnless(shutil.which("restic"), "restic is required for the encrypted round trip")
    def test_keychain_repository_supports_an_encrypted_backup_and_restore(self):
        repository = str(self.root / "restic-repository")
        self.env.pop("RESTIC_REPOSITORY")
        self.env["FIXTURE_REPOSITORY"] = repository
        self.mock("security", """
case "${@[-1]}" in
  homelab.restic.repository) print -r -- "$FIXTURE_REPOSITORY" ;;
  *) print fixture ;;
esac""")
        (self.bin / "restic").unlink()
        environment = self.env | {"RESTIC_REPOSITORY": repository, "RESTIC_PASSWORD": "fixture",
                                  "RESTIC_CACHE_DIR": str(self.root / "cache")}
        subprocess.run(["restic", "init"], env=environment, capture_output=True, check=True)
        result = self.invoke("backup-r2.sh", "--now")
        self.assertEqual(result.returncode, 0, result.stderr)
        receipt = json.loads((self.state / "state-backup.last-success.json").read_text())
        snapshot, = json.loads(subprocess.check_output(
            ["restic", "snapshots", "--json", receipt["snapshot_id"]], env=environment,
        ))
        data = subprocess.check_output(["restic", "dump", snapshot["id"], snapshot["paths"][0]], env=environment)
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
            for relative in KEYS:
                self.assertEqual(archive.extractfile("./private/home/" + relative).read(),
                                 (self.home / relative).read_bytes())
            self.assertEqual(archive.extractfile("./infrastructure/nix/flake.nix").read(),
                             (self.source / "flake.nix").read_bytes())

    def test_only_configuration_and_private_files_are_archived(self):
        for path in (self.state / "postgresql-19/PG_VERSION", self.state / "redis/dump.rdb", self.home / ".env"):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("disposable")
        p = self.invoke("backup-state.sh", self.output)
        self.assertEqual(p.returncode, 0, p.stderr)
        archive, = self.output.glob("*.tar.gz")
        self.assertEqual(archive.stat().st_mode & 0o077, 0)
        with tarfile.open(archive) as stream:
            files = {f.name.removeprefix("./"): f for f in stream if f.isfile()}
            self.assertEqual(set(files), {"manifest.json", "infrastructure/nix/flake.nix", "infrastructure/nix/flake.lock",
                                          *("private/home/" + k for k in KEYS)})
            self.assertEqual(json.load(stream.extractfile(files["manifest.json"]))["format"], 2)

    def test_missing_or_symlinked_private_file_fails_before_publication(self):
        path = self.home / KEYS[0]
        path.unlink()
        for link in (False, True):
            if link:
                path.symlink_to(self.home / KEYS[1])
            self.assertNotEqual(self.invoke("backup-state.sh", self.output).returncode, 0)
            self.assertEqual(list(self.output.iterdir()), [])

    def test_monthly_run_is_idempotent_and_retention_is_separate(self):
        p = self.invoke("backup-r2.sh", "--monthly")
        self.assertEqual(p.returncode, 0, p.stderr)
        receipt = self.state / "state-backup.last-success.json"
        success = json.loads(receipt.read_text())
        self.assertEqual(success["snapshot_id"], "a" * 64)
        self.env["KEYCHAIN_LOCKED"] = "1"
        self.assertEqual(self.invoke("backup-r2.sh", "--monthly").returncode, 0)
        del self.env["KEYCHAIN_LOCKED"]
        self.assertEqual(len((self.root / "calls").read_text().splitlines()), 2)
        self.assertEqual(self.invoke("backup-r2.sh", "--maintenance").returncode, 0)
        calls = (self.root / "calls").read_text()
        self.assertIn("check --read-data-subset=1/4", calls)
        self.assertIn("--host mac-mini --tag mac-state --tag homelab --group-by host --keep-monthly 6", calls)
        self.assertEqual((self.state / "state-backup.next-part").read_text().strip(), "2")
        self.env["FAIL_UPLOAD"] = "1"
        self.assertNotEqual(self.invoke("backup-r2.sh", "--now").returncode, 0)
        self.assertEqual(json.loads(receipt.read_text()), success)
        success["time"] = int(time.time()) - 36 * 86400
        receipt.write_text(json.dumps(success))
        self.assertNotEqual(self.invoke("backup-r2.sh", "--check-age").returncode, 0)
        self.assertNotEqual(self.invoke("backup-r2.sh", "--maintenance").returncode, 0)

    def test_recovery_marker_prevents_background_backup(self):
        marker = self.state / "recovery/pending"
        marker.parent.mkdir()
        marker.touch()
        self.assertNotEqual(self.invoke("backup-r2.sh", "--monthly").returncode, 0)
        self.assertFalse((self.root / "calls").exists())
