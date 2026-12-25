#!/usr/bin/env python3

import argparse
import ctypes
import datetime
import json
import os
from pathlib import Path
import pwd
import re
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request


KEYCHAIN_SERVICE = "homelab.discord-webhook-url"
COLORS = {
    "success": 0x57F287,
    "default": 0x5865F2,
    "high": 0xFAA61A,
    "urgent": 0xED4245,
}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, response, code, message, headers, url):
        return None


def validate_webhook(url):
    parsed = urllib.parse.urlsplit(url)
    if (
        parsed.scheme != "https"
        or parsed.hostname != "discord.com"
        or parsed.port not in (None, 443)
        or parsed.username
        or parsed.fragment
        or not re.fullmatch(r"/api(?:/v\d+)?/webhooks/\d+/[A-Za-z0-9._-]+/?", parsed.path)
        or urllib.parse.parse_qs(parsed.query)
    ):
        raise ValueError("Invalid Discord webhook URL")
    path = re.sub(r"^/api(?:/v\d+)?/webhooks/", "/api/v10/webhooks/", parsed.path.rstrip("/"))
    return urllib.parse.urlunsplit(parsed._replace(path=path, query="wait=true"))


def keychain_password(account):
    result = subprocess.run(
        [
            "/usr/bin/security",
            "find-generic-password",
            "-w",
            "-a",
            account,
            "-s",
            KEYCHAIN_SERVICE,
        ],
        capture_output=True,
        text=True,
    )
    if result.returncode == 0:
        return result.stdout.rstrip("\n")
    return None


def send_notification(title, severity, message):
    account = pwd.getpwuid(os.getuid()).pw_name
    webhook = keychain_password(account)
    if not webhook:
        return False

    url = validate_webhook(webhook)
    now = datetime.datetime.now(datetime.timezone.utc).isoformat()
    payload = json.dumps({
        "username": "Homelab",
        "embeds": [{
            "title": title,
            "description": message,
            "color": COLORS.get(severity, COLORS["default"]),
            "timestamp": now,
            "footer": {"text": "Homelab host"},
        }],
        "allowed_mentions": {"parse": []},
    }).encode()
    request = urllib.request.Request(
        url,
        data=payload,
        headers={"Content-Type": "application/json", "User-Agent": "Homelab-Notifications/1.0"},
        method="POST",
    )
    try:
        with urllib.request.build_opener(NoRedirect()).open(request, timeout=10) as response:
            if response.status not in (200, 204):
                return False
    except (urllib.error.URLError, urllib.error.HTTPError, TimeoutError, OSError):
        return False
    return True


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--title")
    parser.add_argument("--severity", choices=COLORS.keys(), default="default")
    parser.add_argument("--message")
    args = parser.parse_args()

    if not args.title or args.message is None:
        parser.error("--title and --message are required")
    if not send_notification(args.title, args.severity, args.message):
        print("Discord notification unavailable or delivery failed", file=sys.stderr)
        raise SystemExit(1)


if __name__ == "__main__":
    main()
