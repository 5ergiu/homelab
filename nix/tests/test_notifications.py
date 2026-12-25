import json
import unittest
from pathlib import Path
from unittest.mock import patch
import urllib.request

import importlib.util
ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location(
    "discord_notify",
    ROOT / "scripts/discord-notify.py",
)
discord_notify = importlib.util.module_from_spec(spec)
spec.loader.exec_module(discord_notify)


class DiscordNotificationTests(unittest.TestCase):
    def test_webhook_url_is_restricted_to_official_discord_route(self):
        url = "https://discord.com/api/webhooks/123456789/fixture_token"
        self.assertEqual(
            discord_notify.validate_webhook(url),
            "https://discord.com/api/v10/webhooks/123456789/fixture_token?wait=true",
        )
        for invalid in (
            "http://discord.com/api/webhooks/123/token",
            "https://example.com/api/webhooks/123/token",
            "https://discord.com/api/webhooks/123/token?wait=false",
        ):
            with self.subTest(invalid=invalid):
                with self.assertRaises(ValueError):
                    discord_notify.validate_webhook(invalid)


    def test_discord_payload_is_acknowledged_only_on_success_status(self):
        webhook = "https://discord.com/api/webhooks/123456789/fixture_token"
        response = unittest.mock.Mock()
        response.status = 204
        response.__enter__ = unittest.mock.Mock(return_value=response)
        response.__exit__ = unittest.mock.Mock(return_value=False)
        opener = unittest.mock.Mock()
        opener.open.return_value = response

        with patch.object(discord_notify, "keychain_password", return_value=webhook), \
             patch.object(discord_notify.urllib.request, "build_opener",
                          return_value=opener):
            delivered = discord_notify.send_notification(
                "Mac mini state backup",
                "success",
                "Encrypted R2 backup completed.",
            )
        self.assertTrue(delivered)
        request = opener.open.call_args.args[0]
        self.assertEqual(request.method, "POST")
        payload = json.loads(request.data)
        self.assertEqual(payload["allowed_mentions"]["parse"], [])
        self.assertIn("Mac mini state backup", payload["embeds"][0]["title"])


if __name__ == "__main__":
    unittest.main()
