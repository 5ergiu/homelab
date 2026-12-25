#!/usr/bin/env python3
"""Hand the signed bundles previously installed by this flake to their vendors."""
import argparse
import ctypes
import json
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import tempfile

APPLICATIONS = Path("/Applications")
LEGACY = APPLICATIONS / "Nix Apps"
POLICY = Path(__file__).with_name("native-apps.json")


def verify(app, identity):
    with (app / "Contents/Info.plist").open("rb") as stream:
        metadata = plistlib.load(stream)
    if metadata["CFBundleIdentifier"] != identity["id"]:
        raise ValueError(f"Unexpected bundle identity in {app}")
    requirement = f'anchor apple generic and identifier "{identity["id"]}" and certificate leaf[subject.OU] = "{identity["team"]}"'
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", "-R=" + requirement, app], check=True)
    return metadata["CFBundleShortVersionString"], metadata["CFBundleVersion"]


def migrate(name, identity):
    target = APPLICATIONS / (name + ".app")
    if not target.is_symlink():
        if target.is_dir():
            verify(target, identity)
            print(f"{name}: native installation verified", flush=True)
        return
    original = LEGACY / target.name
    if not original.is_dir() or target.resolve(strict=True) != original.resolve(strict=True):
        raise ValueError(f"Unexpected application link: {target}")
    version = verify(original, identity)
    with tempfile.TemporaryDirectory(prefix=".homelab-app-", dir=APPLICATIONS) as tmp:
        staged = Path(tmp) / target.name
        subprocess.run(["/bin/cp", "-cR", original, staged], check=True)
        for directory, _, files in os.walk(staged):
            for entry in [Path(directory), *(Path(directory) / f for f in files)]:
                if not entry.is_symlink():
                    entry.chmod(stat.S_IMODE(entry.stat().st_mode) | stat.S_IWUSR)
        if verify(staged, identity) != version or not target.is_symlink() or target.resolve(strict=True) != original.resolve(strict=True):
            raise ValueError(f"Application changed during handoff: {name}")
        # RENAME_SWAP on APFS exchanges the signed directory and its old link atomically.
        swap = ctypes.CDLL(None, use_errno=True).renamex_np
        swap.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
        if swap(os.fsencode(staged), os.fsencode(target), 2) != 0:
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error), str(target))
    print(f"{name}: writable native bundle {version[0]} verified", flush=True)


def repair_links():
    for directory in (Path("/usr/local/bin"), Path.home() / ".orbstack/bin", Path.home() / ".docker/cli-plugins"):
        if not directory.is_dir():
            continue
        if not os.access(directory, os.W_OK):
            print(f"System activation will update protected command links in {directory}.", flush=True)
            continue
        for link in directory.iterdir():
            if not link.is_symlink():
                continue
            old = Path(os.readlink(link))
            if not old.is_relative_to(LEGACY):
                continue
            native = APPLICATIONS / old.relative_to(LEGACY)
            if not native.exists():
                raise ValueError(f"Missing native CLI target for {link}")
            with tempfile.TemporaryDirectory(prefix=".homelab-link-", dir=directory) as tmp:
                replacement = Path(tmp) / "link"
                replacement.symlink_to(native)
                os.replace(replacement, link)
            print(f"Updated native command link {link}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--links-only", action="store_true")
    args = parser.parse_args()
    if not args.links_only:
        for name, identity in json.loads(POLICY.read_text()).items():
            migrate(name, identity)
    repair_links()
