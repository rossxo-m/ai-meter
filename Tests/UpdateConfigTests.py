import base64
import importlib.util
import pathlib
import plistlib
import unittest


ROOT = pathlib.Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("update_config", ROOT / "scripts/check-update-config.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class UpdateConfigTests(unittest.TestCase):
    def setUp(self):
        self.fixture_key = base64.b64encode(bytes(range(32))).decode()
        self.build = f"<key>SUFeedURL</key><string>{module.EXPECTED_FEED}</string>"

    def test_sync_transport_exception_is_limited_to_tailnet(self):
        source = (ROOT / "scripts/build.sh").read_text()
        xml = source.split("<?xml", 1)[1].split("\nPLIST", 1)[0]
        info = plistlib.loads(("<?xml" + xml).encode())
        self.assertEqual(info["NSAppTransportSecurity"], {
            "NSExceptionDomains": {"100.64.0.0/10": {"NSExceptionAllowsInsecureHTTPLoads": True}}
        })

    def test_upstream_key_is_rejected_for_release(self):
        with self.assertRaisesRegex(ValueError, "upstream"):
            module.validate(module.UPSTREAM_PUBLIC_KEY, self.build)
        module.validate(module.UPSTREAM_PUBLIC_KEY, self.build, local_development=True)

    def test_wrong_feed_is_rejected_even_for_local_build(self):
        with self.assertRaisesRegex(ValueError, "SUFeedURL"):
            module.validate(self.fixture_key, self.build.replace("rossxo-m/ai-meter", "emmepra/codex-meter"), True)

    def test_key_must_be_canonical_ed25519_public_key(self):
        for key in ("placeholder", base64.b64encode(b"too short").decode(), self.fixture_key + "="):
            with self.assertRaises(ValueError):
                module.validate(key, self.build)
        module.validate(self.fixture_key + "\n", self.build)


if __name__ == "__main__":
    unittest.main()
