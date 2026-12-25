#!/usr/bin/env python3
"""Restore host configuration and selected private files on a replacement Mac."""

import argparse
import contextlib
import ctypes
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import pwd
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import uuid


ROOT = Path(__file__).resolve().parents[1]
APPLIED_SOURCE = Path("/etc/homelab/source")
APPLIED_CONFIG = Path("/etc/homelab/update-config.json")
PREFLIGHT = Path("/var/log/homelab-update-preflight.json")
KEYS = (".ssh/id_ed25519", ".ssh/id_ed25519.pub")
SERVICES = {
    "AWS_ACCESS_KEY_ID": "homelab.r2.access-key-id",
    "AWS_SECRET_ACCESS_KEY": "homelab.r2.secret-access-key",
    "RESTIC_REPOSITORY": "homelab.restic.repository",
    "RESTIC_PASSWORD": "homelab.restic.password",
}
DOTFILES = (".zshrc", ".zshenv", ".zprofile", ".zsh/aliases.zsh", ".gitconfig", ".config/starship.toml")


def command(*args, env=None, input=None):
    result = subprocess.run(
        [str(arg) for arg in args], input=input, env=env, capture_output=True,
    )
    if result.returncode:
        # SQL, plist and credential-tool errors may contain secrets.
        raise RuntimeError(f"{Path(args[0]).name} failed (exit {result.returncode}); no secret output logged")
    return result.stdout


def atomic_json(path, value):
    descriptor, name = tempfile.mkstemp(prefix=".recovery-", dir=path.parent)
    temporary = Path(name)
    with os.fdopen(descriptor, "w") as stream:
        json.dump(value, stream, indent=2)
        stream.write("\n")
    os.replace(temporary, path)


def private_directory(path):
    if path.is_symlink() or (path.exists() and not path.is_dir()):
        raise ValueError(f"Unsafe directory: {path}")
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    if path.stat().st_uid != os.getuid():
        raise ValueError(f"Directory is not owned by the current user: {path}")
    path.chmod(0o700)


def reject_links(path, boundary):
    if not path.is_relative_to(boundary):
        raise ValueError(f"Destination escapes its root: {path}")
    for parent in (path, *path.parents):
        if parent == boundary:
            break
        if parent.is_symlink():
            raise ValueError(f"Symlink in recovery destination: {parent}")


def file_hash(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def save_password(service, value, account):
    """Keep passwords out of command arguments, files and shell history."""
    security = ctypes.CDLL("/System/Library/Frameworks/Security.framework/Security")
    core = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    pointer, number, text = ctypes.c_void_p, ctypes.c_uint32, ctypes.c_char_p
    add = security.SecKeychainAddGenericPassword
    add.argtypes = [pointer, number, text, number, text, number, pointer, pointer]
    add.restype = ctypes.c_int32
    find = security.SecKeychainFindGenericPassword
    find.argtypes = [pointer, number, text, number, text, pointer, pointer, pointer]
    find.restype = ctypes.c_int32
    modify = security.SecKeychainItemModifyAttributesAndData
    modify.argtypes = [pointer, pointer, number, pointer]
    modify.restype = ctypes.c_int32
    core.CFRelease.argtypes = [pointer]
    service, account, value = service.encode(), account.encode(), value.encode()
    data = ctypes.create_string_buffer(value)
    status = add(None, len(service), service, len(account), account, len(value), data, None)
    if status == -25299:  # errSecDuplicateItem
        item = pointer()
        status = find(None, len(service), service, len(account), account, None, None, ctypes.byref(item))
        if status == 0:
            try:
                status = modify(item, None, len(value), data)
            finally:
                core.CFRelease(item)
    if status:
        raise RuntimeError(f"Keychain refused credential storage (OSStatus {status}); approve its native prompt")


def safe_extract(archive, destination):
    private_directory(destination)
    with tarfile.open(archive, "r:gz") as source:
        members = source.getmembers()
        required_space = sum(member.size for member in members if member.isfile())
        if shutil.disk_usage(destination).free < required_space + 20 * 1024**3:
            raise ValueError("Not enough free space for extracted data plus 20 GiB for Nix")
        for member in members:
            parts = PurePosixPath(member.name).parts
            if member.name.startswith("/") or ".." in parts or not (member.isfile() or member.isdir() or member.issym() or member.islnk()):
                raise ValueError("Unsafe member in the recovery archive")
        source.extractall(destination, members=members, filter="data")
    for path in destination.rglob("*"):
        if not path.is_symlink():
            path.chmod(0o700 if path.is_dir() else 0o600 | (path.stat().st_mode & 0o100))


def install_file(source, destination, content=None):
    if not source.is_file() or source.is_symlink():
        raise ValueError(f"Missing regular recovery file: {source.name}")
    data = source.read_bytes() if content is None else content
    if destination.is_symlink() or (destination.exists() and not destination.is_file()):
        raise ValueError(f"Unsafe destination: {destination}")
    if destination.exists():
        if destination.read_bytes() != data:
            raise ValueError(f"Refusing to overwrite a different existing file: {destination}")
    else:
        private_directory(destination.parent)
        with destination.open("xb") as stream:
            destination.chmod(0o600)
            stream.write(data)
    destination.chmod(0o600)


class Recovery:
    def __init__(self, root=ROOT, home=None):
        self.root = root
        self.home = home or Path.home()
        self.native = self.home / "Library/Application Support/Homelab"
        self.directory = self.native / "recovery"
        self.state_path = self.directory / "state.json"
        self.data = self.directory / "extracted"
        self.account = pwd.getpwuid(os.getuid()).pw_name
        self.state = {}

    def load(self):
        if not self.state_path.exists() and APPLIED_SOURCE.exists():
            raise ValueError("This Mac is already configured; recovery is only for a new Mac")
        reject_links(self.directory, self.home)
        private_directory(self.native)
        private_directory(self.directory)
        if self.state_path.exists():
            if self.state_path.is_symlink() or self.state_path.stat().st_uid != os.getuid():
                raise ValueError("Unsafe recovery journal")
            self.state = json.loads(self.state_path.read_text())
            if self.state["home"] != str(self.home) or self.state["user"] != self.account:
                raise ValueError("Recovery journal belongs to another account")

    def save(self):
        atomic_json(self.state_path, self.state)

    @contextlib.contextmanager
    def lock(self):
        self.load()
        path = self.directory / "operation.lock"
        if path.is_symlink():
            raise ValueError("Unsafe recovery lock")
        with path.open("w") as stream:
            os.fchmod(stream.fileno(), 0o600)
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.load()
            yield

    def begin(self):
        if self.state:
            self.state["homelab"] = True
            if not self.state["complete"]:
                (self.directory / "pending").touch(mode=0o600, exist_ok=True)
            self.save()
            return
        if not re.fullmatch(r"[a-z_][a-z0-9._-]*", self.account) or self.home != Path("/Users") / self.account:
            raise ValueError("Use a standard /Users/<current-account> home directory")
        self.state = {
            "user": self.account, "home": str(self.home), "homelab": True,
            "id": uuid.uuid4().hex, "steps": [], "complete": False,
        }
        self.save()
        (self.directory / "pending").touch(mode=0o600, exist_ok=True)

    def step(self, name, operation):
        if name not in self.state["steps"]:
            operation()
            self.state["steps"].append(name)
            self.save()

    def credentials(self):
        environment = os.environ.copy()
        for variable, service in SERVICES.items():
            if not environment.get(variable):
                environment[variable] = command(
                    "/usr/bin/security", "find-generic-password", "-w",
                    "-a", self.account, "-s", service,
                ).decode().rstrip("\n")
        environment["AWS_DEFAULT_REGION"] = "auto"
        return environment

    def fetch(self, requested=None):
        if "fetched" in self.state["steps"]:
            self.validate_cache()
            return
        environment = self.credentials()
        snapshots = json.loads(command("restic", "snapshots", "--json", "--host", "mac-mini", "--tag", "mac-state", env=environment))
        selected = self.state.get("snapshot") or requested
        if not snapshots or (selected and not any(item["id"].startswith(selected) for item in snapshots)):
            snapshots = [
                item for item in json.loads(
                    command("restic", "snapshots", "--json", "--host", "mac-mini", "--tag", "homelab", env=environment)
                )
                if "private" not in item.get("tags", [])
            ]
        snapshots = [item for item in snapshots if not selected or item["id"].startswith(selected)]
        if not snapshots:
            raise ValueError("No matching backup; do not initialize an empty repository")
        if selected and len(snapshots) != 1:
            raise ValueError("Snapshot prefix is ambiguous; use its full ID")
        snapshot = max(snapshots, key=lambda item: item["time"])
        if len(snapshot["paths"]) != 1 or not re.fullmatch(r"[0-9a-f]{64}", snapshot["id"]):
            raise ValueError("Unexpected snapshot layout")
        source_match = re.search(r"/Users/([^/]+)/", snapshot["paths"][0])
        if not source_match or not re.fullmatch(r"[a-z_][a-z0-9._-]*", source_match[1]):
            raise ValueError("Cannot determine the original account from this snapshot")
        self.state.update(snapshot=snapshot["id"], snapshot_time=snapshot["time"], source_user=source_match[1])
        self.save()
        archive = self.directory / "archive.tar.gz"
        if archive.is_symlink():
            raise ValueError("Unsafe recovery archive path")
        with archive.open("wb") as stream:
            archive.chmod(0o600)
            result = subprocess.run(
                ["restic", "dump", snapshot["id"], snapshot["paths"][0]], env=environment,
                stdout=stream, stderr=subprocess.PIPE,
            )
        if result.returncode:
            raise RuntimeError("Encrypted backup download failed; credentials/cache remain available for retry")
        if self.data.exists():
            if self.data.is_symlink():
                raise ValueError("Unsafe recovery extraction path")
            shutil.rmtree(self.data)
        safe_extract(archive, self.data)
        manifest = self.data / "manifest.json"
        if manifest.exists():
            if manifest.is_symlink():
                raise ValueError("Invalid configuration backup manifest")
            info = json.loads(manifest.read_text())
            if info.get("format") != 2 or info.get("scope") != "host-configuration":
                raise ValueError("Unsupported backup format")
            source = self.data / "infrastructure/nix"
            digest = command("nix", "--extra-experimental-features", "nix-command", "hash", "path", source).decode().strip()
            if digest != info.get("source_nar_hash"):
                raise ValueError("Archived Nix configuration hash mismatch")
            self.state["format"] = 2
        for relative in KEYS:
            file = self.data / "private/home" / relative
            if not file.is_file() or file.is_symlink() or not file.stat().st_size:
                raise ValueError(f"Snapshot lacks current private files: {relative}")
        self.state["cache_hashes"] = {}
        for path in self.data.rglob("*"):
            if not path.resolve().is_relative_to(self.data.resolve()):
                raise ValueError("Recovery cache contains an escaping link")
            if path.is_file() and not path.is_symlink():
                self.state["cache_hashes"][path.relative_to(self.data).as_posix()] = file_hash(path)
        for variable, service in SERVICES.items():
            if variable in environment:
                save_password(service, environment[variable], self.account)
        # Exercise the same signed Apple CLI the unattended backup uses.
        for variable, service in SERVICES.items():
            if variable in environment:
                command("/usr/bin/security", "find-generic-password", "-w",
                        "-a", self.account, "-s", service)
        self.state["steps"].append("fetched")
        self.save()
        print(f"Selected snapshot {snapshot['id'][:8]} ({snapshot['time']}, original user {source_match[1]}).")

    def validate_cache(self):
        if not self.data.is_dir() or self.data.is_symlink() or not self.state.get("cache_hashes"):
            raise ValueError("Recovery cache is absent or unverified; background jobs remain paused")
        for relative, expected in self.state["cache_hashes"].items():
            path = self.data / relative
            reject_links(path, self.data)
            if not path.is_file() or file_hash(path) != expected:
                raise ValueError("Recovery cache changed; stop and inspect before continuing")

    def private_files(self):
        source = self.data / "private/home"
        entries = [(source / value, self.home / value, None) for value in KEYS]
        for relative in (".ssh/config", ".ssh/known_hosts"):
            file = source / relative
            if file.exists():
                data = None
                if relative == ".ssh/config":
                    data = file.read_bytes().replace(
                        f"/Users/{self.state['source_user']}/".encode(), f"{self.home}/".encode(),
                    )
                entries.append((file, self.home / relative, data))
        # Validate all existing destinations before installing any private file.
        for file, target, content in entries:
            reject_links(target, self.home)
            if not file.is_file() or file.is_symlink():
                raise ValueError(f"Missing regular private file: {file.name}")
            if target.exists() and (not target.is_file() or target.read_bytes() != (file.read_bytes() if content is None else content)):
                raise ValueError(f"Different existing private file; refusing replacement: {target}")
        for file, target, content in entries:
            install_file(file, target, content)

    def prepare(self):
        if "private" not in self.state["steps"]:
            self.step("private", self.private_files)
        self.step("source", self.restore_source)
        originals = self.directory / "original-dotfiles"
        for relative in DOTFILES:
            file = self.home / relative
            if file.is_symlink() and str(file.resolve()).startswith("/nix/store/"):
                continue
            if file.exists() or file.is_symlink():
                target = originals / relative
                if target.exists() or target.is_symlink():
                    raise ValueError(f"An original dotfile is already saved: {relative}")
                private_directory(target.parent)
                file.rename(target)

    def restore_source(self):
        saved = self.data / "infrastructure/nix"
        destination = self.root / "nix"
        original = self.directory / "original-nix"
        profile = {"username": self.account, "homelab": True}
        if not (saved / "maintenance/verify-nix.sh").is_file():
            # Legacy backups depended on mutable vendor downloads and external checkout scripts.
            # Import their data with the complete, locked recovery release.
            if not (destination / "flake.nix").is_file():
                raise ValueError("A complete recovery checkout is required for a legacy backup")
            atomic_json(destination / "host.json", profile)
            return
        if not (saved / "flake.nix").is_file() or not (saved / "flake.lock").is_file():
            raise ValueError("The archived Nix source is incomplete")
        with tempfile.TemporaryDirectory(dir=self.root, prefix=".recovery-source-") as tmp:
            candidate = Path(tmp) / "nix"
            shutil.copytree(saved, candidate, symlinks=True)
            host_file = candidate / "host.json"
            settings = json.loads(host_file.read_text())
            if any(settings.get(k) != v for k, v in profile.items()):
                atomic_json(host_file, settings | profile)
            if original.exists() and destination.exists():
                expected = command("nix", "--extra-experimental-features", "nix-command", "hash", "path", candidate)
                actual = command("nix", "--extra-experimental-features", "nix-command", "hash", "path", destination)
                if expected != actual:
                    raise ValueError("Recovery checkout changed after source publication")
                return
            if destination.exists():
                destination.rename(original)
            candidate.rename(destination)

    def validate_services_stopped(self):
        for process in ("postgres", "redis-server"):
            result = subprocess.run(
                ["/usr/bin/pgrep", "-u", str(os.getuid()), "-x", process], capture_output=True,
            )
            if result.returncode != 1:
                raise ValueError(f"{process} may be running; refusing cold restore")

    def restore_postgres(self):
        source = self.data / "native/postgresql-19"
        if not source.is_dir():
            source = self.data / "native/postgresql-18"
        destination = self.native / "postgresql-19"
        staging = self.directory / "postgresql-19"
        reject_links(destination, self.home)
        if destination.exists() and any(destination.iterdir()):
            marker = destination / ".homelab-recovery-id"
            if self.state.get("postgres_published") and marker.is_file() and marker.read_text() == self.state["id"]:
                return
            raise ValueError("Existing PostgreSQL data will not be overwritten")
        if staging.exists():
            if staging.is_symlink():
                raise ValueError("Unsafe PostgreSQL staging directory")
            pid = staging / "postmaster.pid"
            if pid.exists():
                live_pid = int(pid.read_text().splitlines()[0])
                running = subprocess.run(["/bin/ps", "-p", str(live_pid), "-o", "comm="], capture_output=True)
                if running.returncode == 0:
                    raise ValueError(f"Interrupted temporary PostgreSQL may still be running (PID {live_pid}); stop that exact staging cluster first")
            shutil.rmtree(staging)
        disposable = self.state.get("format") == 2
        original = self.account if disposable else self.state["source_user"]
        if not re.fullmatch(r"[a-z_][a-z0-9._-]*", original):
            raise ValueError("Unsupported original database owner")
        initdb = Path(shutil.which("initdb")).resolve()
        pgctl = Path(shutil.which("pg_ctl")).resolve()
        if disposable:
            command(initdb, "-D", staging, "-U", original, "--auth-local=peer", "--auth-host=scram-sha-256",
                    "--locale=en_US.UTF-8")
        else:
            command(initdb, "-D", staging, "-U", original, "--auth=trust", "--locale=en_US.UTF-8")
            dump = (source / "cluster.sql").read_bytes()
            for statement in (f"CREATE ROLE {original};", f'CREATE ROLE "{original}";'):
                dump = re.sub(rb"(?m)^" + re.escape(statement.encode()) + rb"\r?\n", b"", dump, count=1)
            with tempfile.TemporaryDirectory(prefix="homelab-pg-", dir="/private/tmp") as socket:
                command(pgctl, "-D", staging, "-l", self.directory / "postgres.log",
                        "-o", f"-k {socket} -p 55439 -c listen_addresses=''", "-w", "start")
                try:
                    command("psql", "-X", "-w", "-h", socket, "-p", "55439", "-U", original,
                            "-d", "postgres", "-v", "ON_ERROR_STOP=1", input=dump)
                    if self.account != original:
                        command("psql", "-X", "-w", "-h", socket, "-p", "55439", "-U", original,
                                "-d", "postgres", "-v", "ON_ERROR_STOP=1", "-c",
                                f"""DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '{self.account}')
                                THEN CREATE ROLE "{self.account}" WITH LOGIN SUPERUSER; END IF; END $$;""")
                finally:
                    command(pgctl, "-D", staging, "-m", "fast", "-w", "stop")
            for name in ("pg_hba.conf", "pg_ident.conf", "postgresql.auto.conf"):
                shutil.copyfile(source / name, staging / name)
        (staging / ".homelab-recovery-id").write_text(self.state["id"])
        self.state["postgres_published"] = True
        self.save()
        if destination.exists():
            destination.rmdir()
        staging.rename(destination)

    def native_data(self):
        self.validate_services_stopped()
        self.step("postgres", self.restore_postgres)
        def redis():
            if self.state.get("format") == 2:
                destination = self.native / "redis"
                reject_links(destination, self.home)
                if destination.exists() and any(destination.iterdir()):
                    raise ValueError("Existing Redis data will not be overwritten")
                private_directory(destination)
                return
            file = self.data / "native/redis/dump.rdb"
            command("redis-check-rdb", file)
            install_file(file, self.native / "redis/dump.rdb")
        self.step("redis", redis)
    def finish(self):
        expected = {"fetched", "private", "postgres", "redis"}
        if self.state.get("format") == 2:
            expected.add("source")
        if not expected.issubset(self.state["steps"]):
            raise ValueError("Data recovery is incomplete; background jobs remain paused")
        active = json.loads(APPLIED_CONFIG.read_text())
        if active.get("recovery", True) or active["user"] != self.account or active["homelab"] != self.state["homelab"]:
            raise ValueError("The final profile has not been activated")
        timestamp = int(datetime.datetime.fromisoformat(self.state["snapshot_time"].replace("Z", "+00:00")).timestamp())
        (self.native / "state-backup.state").write_text(f"success|{timestamp}\n")
        if self.state.get("format") == 2:
            atomic_json(self.native / "state-backup.last-success.json", {
                "format": 2, "snapshot_id": self.state["snapshot"], "time": timestamp,
            })
        self.state["complete"] = True
        self.save()
        for path in (self.data, self.directory / "archive.tar.gz"):
            if path.is_symlink():
                raise ValueError("Unsafe recovery cache; refusing cleanup")
            if path.is_dir():
                shutil.rmtree(path)
            elif path.exists():
                path.unlink()
        (self.directory / "pending").unlink(missing_ok=True)

    def permissions(self):
        report = PREFLIGHT
        previous = report.stat().st_mtime_ns if report.exists() else 0
        job = "system/org.example.homelab.update-preflight"
        before = command("/bin/launchctl", "print", job).decode()
        runs = re.search(r"(?m)^\s*runs = (\d+)$", before)
        previous_runs = int(runs[1]) if runs else 0
        command("/usr/bin/sudo", "/bin/launchctl", "kickstart", "-p", job)
        for _ in range(90):
            current = command("/bin/launchctl", "print", job).decode()
            runs = re.search(r"(?m)^\s*runs = (\d+)$", current)
            fresh = report.exists() and report.stat().st_mtime_ns > previous
            if fresh and runs and int(runs[1]) > previous_runs and re.search(r"(?m)^\s*state = not running$", current):
                if json.loads(report.read_text())["status"] != "success":
                    raise ValueError("Console login session preflight failed. Inspect the updater log and resume.")
                if not re.search(r"(?m)^\s*last exit code = 0$", current):
                    raise ValueError("Permission job did not exit successfully; inspect its launchd log")
                return
            time.sleep(1)
        raise ValueError("Timed out waiting for a fresh actual launchd permission result")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("begin", "fetch", "prepare", "native", "finish", "status", "permissions"))
    parser.add_argument("--snapshot")
    args = parser.parse_args()
    if os.geteuid() == 0 or sys.platform != "darwin":
        raise ValueError("Run as the target macOS user, never with sudo")
    os.umask(0o077)
    recovery = Recovery()
    with recovery.lock():
        if args.action in ("prepare", "native", "finish") and not recovery.state.get("complete"):
            recovery.validate_cache()
        if args.action == "begin":
            recovery.begin()
        elif not recovery.state:
            raise ValueError("Begin recovery first")
        elif args.action == "status":
            print("complete" if recovery.state["complete"] else "pending")
        elif args.action == "finish":
            recovery.finish()
        elif recovery.state["complete"]:
            print("Recovery is already complete; no restore or activation repeated.")
        elif args.action == "fetch":
            recovery.fetch(args.snapshot)
        elif args.action == "prepare":
            recovery.prepare()
        elif args.action == "native":
            recovery.native_data()
        elif args.action == "permissions":
            recovery.permissions()


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, RuntimeError, tarfile.TarError) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        sys.exit(1)
