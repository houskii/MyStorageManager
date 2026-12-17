"""Offline tests. Pass MSM_TEST_APP=/tmp/.../MyStorageManager.app for the ad-hoc DMG smoke test."""
import base64
import hashlib
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
import xml.etree.ElementTree as ET

import release as r


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.home = self.root / "test home"
        self.home.mkdir()
        self.apps = self.root / "test apps"
        self.env = dict(os.environ, HOME=str(self.home), MSM_HOME=str(self.home / "data"),
                        MSM_APP_DIR=str(self.apps))
        self.dmg = self.root / "MyStorageManager-0.2.0-arm64.dmg"

    def test_feed_and_version_order(self):
        self.dmg.write_bytes(b"example")
        info = dict(CFBundleShortVersionString="0.2.0", CFBundleVersion="2", LSMinimumSystemVersion="14.0")
        signature = base64.b64encode(bytes(64)).decode()
        xml = r.appcast(info, "改进 <更新> & CLI", self.dmg, signature)
        item = ET.fromstring(xml).find("./channel/item")
        self.assertEqual(item.findtext("description"), "改进 <更新> & CLI")
        self.assertEqual(item.find("description").get(r.SP + "format"), "plain-text")
        enclosure = item.find("enclosure")
        self.assertEqual(enclosure.get("url"), r.REPO + "/releases/download/v0.2.0/" + self.dmg.name)
        self.assertEqual(enclosure.get("length"), "7")
        self.assertEqual(enclosure.get(r.SP + "edSignature"), signature)
        r.check_version("0.10.0", 3, xml)
        for version, build in [("0.2.0", 3), ("0.3.0", 2), ("../", 3), ("0.1.9", 9)]:
            with self.assertRaises(ValueError):
                r.check_version(version, build, xml)
        with self.assertRaises(ValueError):
            r.appcast(info, "notes", self.dmg, "AAAA")

    def install(self, script):
        return subprocess.run(["/bin/bash", script, "--dmg", self.dmg], env=self.env,
                              text=True, capture_output=True)

    def test_bad_download_and_existing_command(self):
        self.dmg.write_bytes(b"original")
        script = r.make_installer("0.2.0", self.dmg)
        self.assertIn(hashlib.sha256(b"original").hexdigest(), script.read_text())
        self.dmg.write_bytes(b"corrupt")
        failed = self.install(script)
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn("SHA-256", failed.stderr)
        self.assertFalse(list(self.apps.iterdir()))
        cli = self.home / ".local/bin/msm"
        cli.parent.mkdir(parents=True)
        cli.write_text("other")
        self.assertNotEqual(self.install(script).returncode, 0)
        self.assertEqual(cli.read_text(), "other")

    @unittest.skipUnless(os.getenv("MSM_TEST_APP"), "optional ad-hoc app smoke test")
    def test_install_and_reinstall(self):
        app = Path(os.environ["MSM_TEST_APP"])
        info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        version = info["CFBundleShortVersionString"]
        with self.assertRaisesRegex(ValueError, "证书签名"):
            r.inspect_app(app, version, int(info["CFBundleVersion"]), info["SUPublicEDKey"])
        self.dmg = self.root / f"MyStorageManager-{version}-arm64.dmg"
        r.package_dmg(app, self.dmg, self.root)
        script = r.make_installer(version, self.dmg)
        for _ in range(2):
            result = self.install(script)
            self.assertEqual(result.returncode, 0, result.stderr)
            cli = self.home / ".local/bin/msm"
            skill = self.home / ".agents/skills/msm/SKILL.md"
            resources = self.apps / app.name / "Contents/Resources"
            self.assertEqual(cli.resolve(), resources.resolve() / "bin/msm")
            self.assertEqual(skill.resolve(), resources.resolve() / "SKILL.md")
            self.assertIn("msm", subprocess.check_output([cli, "help"], env=self.env, text=True))


if __name__ == "__main__":
    unittest.main()
