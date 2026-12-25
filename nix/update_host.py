#!/usr/bin/env python3
"""Stage Nix inputs and resume verified candidates in the local maintenance window."""

import argparse
import contextlib
import datetime
import fcntl
import json
import os
import plistlib
import pwd
import re
import shutil
import subprocess
import sys
import time
import uuid
from pathlib import Path

import tempfile


STATE = Path("/private/var/db/homelab-updates")
STATUS = Path("/var/log/homelab-update-state.json")
LOG = "/var/log/homelab-update.log"
PREFLIGHT = Path("/var/log/homelab-update-preflight.json")
APPLIED_SOURCE = Path("/etc/homelab/source")
CURRENT_SYSTEM = Path("/run/current-system")
RUN_NAME = re.compile(r"\d{8}T\d{6}Z-[a-f0-9]{8}\Z")


def run(*args, capture=False, timeout=None):
    print("+ " + " ".join(str(arg) for arg in args), flush=True)
    if capture:
        return subprocess.check_output(args, text=True, timeout=timeout).strip()
    subprocess.run(args, check=True, timeout=timeout)


def nightly_window(now=None):
    local = now or datetime.datetime.now().astimezone()
    return local.hour == 2


def report(status, message):
    print(f"{status.upper()}: {message}", flush=True)
    if os.geteuid() == 0:
        write_json(STATUS, {"status": status, "message": message, "time": int(time.time())})
        STATUS.chmod(0o644)
        if status == "failure" or (
            status == "success"
            and "All Nix inputs are current" not in message
        ):
            try:
                config = json.loads(Path("/etc/homelab/update-config.json").read_text())
                account = config["user"]
                source = Path(config["source"]) / "maintenance/discord-notify.py"
                severity = "success" if status == "success" else "urgent"
                subprocess.run(
                    [
                        "/usr/bin/sudo",
                        "-u",
                        account,
                        "--",
                        "/run/current-system/sw/bin/python3",
                        "-B",
                        str(source),
                        "--title",
                        "Mac mini update",
                        "--severity",
                        severity,
                        "--message",
                        message,
                    ],
                    timeout=15,
                    check=False,
                )
            except (OSError, KeyError, json.JSONDecodeError, subprocess.SubprocessError):
                pass


def write_json(path, value):
    with tempfile.NamedTemporaryFile("w", dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        json.dump(value, stream, sort_keys=True, indent=2)
        stream.write("\n")
    temporary.replace(path)


def check_inputs(source):
    current = APPLIED_SOURCE / "flake.lock"
    if not current.exists():
        return
    before = json.loads(current.read_text())["nodes"]
    after = json.loads((source / "flake.lock").read_text())["nodes"]
    for key, node in before.items():
        old = node.get("locked", {}).get("lastModified", 0)
        new = after.get(key, {}).get("locked", {}).get("lastModified", 0)
        if old and new and new < old:
            raise ValueError(f"Refusing older {key} input; run homelab-update --sync-state before rebuilding")


def evaluate(nix, source, attribute):
    return run(
        nix, "eval", "--raw",
        f'path:{source.resolve()}#darwinConfigurations.mac-mini.config.{attribute}',
        capture=True,
    )


def build(nix, source, link):
    source = source.resolve()
    run(nix, "build", f"path:{source}#darwinConfigurations.mac-mini.system",
        "--out-link", str(link), "--option", "max-jobs", "1", "--option", "cores", "4")
    settings = evaluate(nix, source, 'environment.etc."homelab/update-config.json".source')
    return json.loads(Path(settings).read_text())


def stage(config, directory):
    directory = directory.resolve()
    if directory.exists():
        raise ValueError(f"Candidate directory already exists: {directory}")
    if shutil.disk_usage("/nix/store").free < 20 * 1024**3:
        raise ValueError("Less than 20 GiB free; reclaim storage before downloading/building updates")
    directory.mkdir(mode=0o700, parents=True)
    source = directory / "nix"
    shutil.copytree(config["source"], source, symlinks=True, ignore=shutil.ignore_patterns("__pycache__"))
    source.chmod(0o700)
    (source / "flake.lock").chmod(0o600)
    run(config["nix"], "flake", "update", "--flake", f"path:{source}")
    if json.loads((source / "flake.lock").read_text()) == json.loads((Path(config["source"]) / "flake.lock").read_text()):
        return None
    check_inputs(source)
    candidate = build(config["nix"], source, directory / "system")
    candidate["base_source"] = config["source"]
    write_json(directory / "candidate.json", candidate)
    return candidate


def as_user(config, *args, **kwargs):
    uid = pwd.getpwnam(config["user"]).pw_uid
    return run("/bin/launchctl", "asuser", str(uid),
               "/usr/bin/sudo", "-H", "-u", config["user"], *args, **kwargs)


def preflight(config):
    uid = pwd.getpwnam(config["user"]).pw_uid
    run("/bin/launchctl", "print", f"gui/{uid}", capture=True, timeout=10)


def apply_candidate(config, directory):
    candidate = json.loads((directory / "candidate.json").read_text())
    current = APPLIED_SOURCE.resolve(strict=True)
    desired = Path(candidate["source"])
    system = (directory / "system").resolve(strict=True)
    if current != desired or CURRENT_SYSTEM.resolve(strict=True) != system:
        # /etc is published before Home Manager and the final /run/current-system link.
        if current not in (desired, Path(candidate["base_source"])):
            raise ValueError("The installed configuration changed since this candidate was staged")
        if not nightly_window():
            report("deferred", "Verified candidate retained for the next maintenance window")
            return False
        check_inputs(desired)
        preflight(config)
        # Monthly configuration backups have their own launch agent. A switch only checks freshness.
        as_user(config, "/bin/zsh", str(current / "maintenance/backup-r2.sh"), "--check-age", timeout=60)
        if not nightly_window():
            report("deferred", "Maintenance window closed. Verified candidate retained.")
            return False
        if system.parent != Path("/nix/store"):
            raise ValueError("The queued system must be an immutable Nix output")
        old_system = CURRENT_SYSTEM.resolve(strict=True)
        run(str(Path(config["nix"]).with_name("nix-store")), "--add-root", str(STATE / "last-good"),
            "--realise", str(old_system))
        uid = pwd.getpwnam(config["user"]).pw_uid
        # These are the profile-selection and activation steps of darwin-rebuild switch.
        run(str(Path(config["nix"]).with_name("nix-env")), "-p", "/nix/var/nix/profiles/system", "--set", str(system))
        run("/bin/launchctl", "asuser", str(uid), str(system / "sw/bin/darwin-rebuild"), "activate")
        if APPLIED_SOURCE.resolve(strict=True) != desired or CURRENT_SYSTEM.resolve(strict=True) != system:
            raise ValueError("Activation did not publish the queued system and source")
    for attempt in range(60):
        try:
            run("/run/current-system/sw/bin/pg_isready", "-h", "/tmp", "-p", "5432", timeout=10)
            if as_user(config, "/run/current-system/sw/bin/redis-cli", "ping", capture=True, timeout=10) != "PONG":
                raise ValueError("Redis is not ready")
            break
        except (ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
            if attempt == 59:
                raise
            time.sleep(2)
    report("success", "Nix configuration activated and local services verified")
    return True


def queued_directory():
    queue = STATE / "queued.json"
    if not queue.exists():
        return None
    directory = Path(json.loads(queue.read_text())["directory"])
    if directory.parent != STATE / "runs" or not RUN_NAME.fullmatch(directory.name) or directory.is_symlink():
        raise ValueError("Invalid queued activation path")
    return directory


@contextlib.contextmanager
def locked():
    STATE.mkdir(mode=0o700, exist_ok=True)
    if STATE.is_symlink() or STATE.stat().st_uid != 0 or STATE.stat().st_mode & 0o077:
        raise ValueError(f"Unsafe privileged state directory: {STATE}")
    with (STATE / "update.lock").open("w") as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        yield


def clean_runs():
    runs = STATE / "runs"
    if not runs.exists():
        return
    directories = sorted(
        path for path in runs.iterdir()
        if RUN_NAME.fullmatch(path.name) and path.is_dir() and not path.is_symlink()
    )
    verified = [d for d in directories if (d / "candidate.json").is_file() and (d / "system").is_symlink()]
    keep = {*verified[-2:], queued_directory()}
    for directory in directories:
        if directory not in keep:
            shutil.rmtree(directory)


def scheduled(config):
    if (Path(config["home"]) / "Library/Application Support/Homelab/recovery/pending").exists():
        report("deferred", "Fresh-Mac recovery is incomplete; background updates remain paused")
        return
    if not str(Path(config["source"]).resolve()).startswith("/nix/store/"):
        raise ValueError("Unattended updates must start from the immutable, activated Nix source")
    if not nightly_window():
        report("deferred", "Outside the 02:00–03:00 local maintenance window")
        return
    with locked():
        previous = STATE / "worker.json"
        if previous.exists():
            label = json.loads(previous.read_text())["label"]
            if not re.fullmatch(r"org\.example\.homelab\.apply\.[0-9a-f]{32}", label):
                raise ValueError("Invalid previous worker label")
            job = subprocess.run(
                ["/bin/launchctl", "print", f"system/{label}"], capture_output=True, text=True,
            )
            if job.returncode == 0:
                if re.search(r"(?m)^\s*state = running$", job.stdout):
                    print("Previous activation is still running; leaving it alone", flush=True)
                    return
                run("/bin/launchctl", "bootout", f"system/{label}")
        directory = queued_directory()
        if directory is not None:
            record = directory / "candidate.json"
            candidate = json.loads(record.read_text()) if record.is_file() else {}
            # Old-format queues, and candidates based on a superseded deployment, must be restaged.
            if not candidate.get("base_source") or not (directory / "system").exists() or config["source"] not in (candidate["base_source"], candidate.get("source")):
                (STATE / "queued.json").unlink()
                directory = None
        clean_runs()
        if directory is None:
            report("running", "Building updated Nix inputs")
            run_id = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ") + "-" + uuid.uuid4().hex[:8]
            directory = STATE / "runs" / run_id
            if stage(config, directory) is None:
                report("success", "All Nix inputs are current")
                return
        label = "org.example.homelab.apply." + uuid.uuid4().hex
        write_json(STATE / "queued.json", {"directory": str(directory), "label": label})
        write_json(STATE / "worker.json", {"label": label})
        # Explicit system bootstrap avoids inheriting a sudo caller's GUI domain.
        # Never respawn failed activations automatically.
        submit_worker(label)


def submit_worker(label):
    plist = STATE / "worker.plist"
    plist.write_bytes(plistlib.dumps({
        "Label": label,
        "ProgramArguments": ["/run/current-system/sw/bin/homelab-update", "--activate-queued"],
        "RunAtLoad": True,
        "KeepAlive": False,
        "StandardOutPath": LOG,
        "StandardErrorPath": LOG,
    }))
    plist.chmod(0o600)
    run("/bin/launchctl", "bootstrap", "system", str(plist))


def sync_state(config):
    if os.geteuid() == 0:
        raise ValueError("Run --sync-state without sudo; it writes only your checkout")
    source = APPLIED_SOURCE.resolve(strict=True)
    destination = Path(config["repository"]) / "nix"
    write_json(destination / "flake.lock", json.loads((source / "flake.lock").read_text()))
    print("Copied the deployed Nix lock to the checkout")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, required=True)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--guard", action="store_true")
    action.add_argument("--stage", type=Path, help="Build a candidate without activation")
    action.add_argument("--scheduled", action="store_true")
    action.add_argument("--activate-queued", action="store_true")
    action.add_argument("--sync-state", action="store_true")
    action.add_argument("--preflight", action="store_true",
                        help="Verify the configured login session is available")
    args = parser.parse_args()
    config = json.loads(args.config.read_text())
    if args.guard:
        check_inputs(Path(config["source"]))
    elif args.stage:
        stage(config, args.stage)
    elif args.sync_state:
        sync_state(config)
    else:
        if os.geteuid() != 0:
            raise ValueError("Nightly activation requires the installed root launchd job")
        if args.preflight:
            try:
                preflight(config)
            except (OSError, ValueError, subprocess.SubprocessError) as error:
                write_json(PREFLIGHT, {"status": "failure", "message": str(error), "time": int(time.time())})
                PREFLIGHT.chmod(0o644)
                raise
            write_json(PREFLIGHT, {"status": "success", "time": int(time.time())})
            PREFLIGHT.chmod(0o644)
        elif args.scheduled:
            scheduled(config)
        else:
            with locked():
                directory = queued_directory()
                if directory is not None and apply_candidate(config, directory):
                    (STATE / "queued.json").unlink()


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, plistlib.InvalidFileException, subprocess.SubprocessError) as error:
        print(f"ERROR: {error}", file=sys.stderr, flush=True)
        if os.geteuid() == 0 and "--guard" not in sys.argv and "--preflight" not in sys.argv:
            report("failure", str(error))
        sys.exit(1)
