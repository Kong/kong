"""Exercise postinstall's permissions pass in a temporary package tree."""

import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest


class PostinstallTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.etc = self.root / "etc/kong"
        self.etc.mkdir(parents=True)
        self.bin = self.root / "bin"
        self.bin.mkdir()

        # Account and ownership changes are recorded, not performed. chmod
        # runs on real files in this disposable tree.
        for command in ("groupadd", "useradd", "chown"):
            executable = self.bin / command
            executable.write_text(
                '#!/bin/sh\n'
                'printf "%s\\n" "$@" >> "$MOCK_OWNERSHIP_LOG"\n'
            )
            executable.chmod(0o755)

        script = Path(__file__).with_name("postinstall.sh").read_text()
        script = script.replace("/etc/kong", str(self.etc))
        script = script.replace("/usr/local/", str(self.root / "usr/local") + "/")
        self.script = self.root / "postinstall.sh"
        self.script.write_text(script)

    def install(self):
        log = self.root / "ownership.log"
        env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}",
                   MOCK_OWNERSHIP_LOG=str(log))
        subprocess.run(["sh", str(self.script)], env=env, check=True)
        return log.read_text().splitlines()

    def file(self, name, mode):
        path = self.etc / name
        path.write_text("example\n")
        path.chmod(mode)
        return path

    def test_preserves_package_logrotate_mode_and_ownership(self):
        config = self.file("kong.logrotate", 0o644)
        other = self.file("kong.conf.default", 0o644)
        paths = self.install()
        self.assertEqual(stat.S_IMODE(config.stat().st_mode), 0o644)
        self.assertNotIn(str(config), paths)
        self.assertEqual(stat.S_IMODE(other.stat().st_mode), 0o664)
        self.assertIn(str(other), paths)

    def test_does_not_promote_preexisting_custom_config_to_root(self):
        config = self.file("kong.logrotate", 0o664)
        paths = self.install()
        self.assertEqual(config.read_text(), "example\n")
        self.assertEqual(stat.S_IMODE(config.stat().st_mode), 0o664)
        self.assertNotIn(str(config), paths)

    def test_ignores_symlink_for_logrotate(self):
        destination = self.root / "external-config"
        destination.write_text("unrelated\n")
        destination.chmod(0o600)
        config = self.etc / "kong.logrotate"
        config.symlink_to(destination)
        paths = self.install()
        self.assertTrue(config.is_symlink())
        self.assertEqual(stat.S_IMODE(destination.stat().st_mode), 0o600)
        self.assertNotIn(str(config), paths)

    def test_missing_logrotate_does_not_prevent_other_file_setup(self):
        other = self.file("kong.conf.default", 0o640)
        paths = self.install()
        self.assertEqual(stat.S_IMODE(other.stat().st_mode), 0o660)
        self.assertIn(str(other), paths)


if __name__ == "__main__":
    unittest.main()
