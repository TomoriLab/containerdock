#!/usr/bin/env python3
"""Exercise the release updater with an isolated tap and synthetic source archive."""

import hashlib
import io
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/update-homebrew-formula.py"
GUEST = "Sources/ContainerDockCLI/Resources/containerdock-guest-arm64.oci.tar"
MANIFEST = "Package.swift"
COMMIT = "a" * 40
OLD = "b" * 40
ZERO = "0" * 64
GUEST_DATA = b"guest archive fixture"
GUEST_OID = hashlib.sha256(GUEST_DATA).hexdigest()
MANIFEST_DATA = b'dependencies: [.package(url: "https://github.com/apple/container.git", exact: "1.8.0")],\n'


class FormulaTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.formula = Path(directory.name, "containerdock.rb")
        self.archive = Path(directory.name, "source.tar.gz")
        self.original = f'''class Containerdock < Formula
  url "https://codeload.github.com/TomoriLab/containerdock/tar.gz/{OLD}"
  version "0.1.0-20261129-1795922652"
  sha256 "{ZERO}"
  def caveats
    <<~EOS
      This snapshot requires Apple container service 1.7.1.
    EOS
  end
  test do
    assert_equal "{ZERO}", archive.sha256
  end
end
'''
        self.formula.write_text(self.original)
        with tarfile.open(self.archive, "w:gz") as tar:
            for relpath, payload in [(GUEST, GUEST_DATA), (MANIFEST, MANIFEST_DATA)]:
                info = tarfile.TarInfo(f"containerdock-{COMMIT}/{relpath}")
                info.size = len(payload)
                tar.addfile(info, io.BytesIO(payload))

    def invoke(self, tag, commit=COMMIT, guest=GUEST_OID):
        return subprocess.run(
            [sys.executable, SCRIPT, "--formula", self.formula, "--tag", tag,
             "--commit", commit, "--archive", self.archive, "--guest-oid", guest],
            capture_output=True, text=True,
        )

    def succeeds(self, tag):
        result = self.invoke(tag)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_stable_release_and_replay(self):
        self.succeeds("v0.1.0")
        expected = self.original.replace(OLD, COMMIT).replace("0.1.0-20261129-1795922652", "0.1.0")
        expected = expected.replace("1.7.1", "1.8.0")
        expected = expected.replace(ZERO, hashlib.sha256(self.archive.read_bytes()).hexdigest(), 1)
        self.assertEqual(self.formula.read_text(), expected.replace(ZERO, GUEST_OID))
        self.succeeds("0.1.0")
        self.succeeds("v0.1.0-rc.9")
        self.assertEqual(self.formula.read_text(), expected.replace(ZERO, GUEST_OID))

    def test_prerelease_order(self):
        self.succeeds("v0.2.0-rc.10")
        before = self.formula.read_text()
        self.succeeds("v0.2.0-rc.2")
        self.assertEqual(self.formula.read_text(), before)
        self.succeeds("v0.2.0")

    def test_rejects_conflicting_rerelease(self):
        self.succeeds("v1.0.0")
        before = self.formula.read_text().replace(COMMIT, OLD)
        self.formula.write_text(before)
        self.assertNotEqual(self.invoke("v1.0.0").returncode, 0)
        self.assertEqual(self.formula.read_text(), before)

    def test_invalid_release_leaves_formula_intact(self):
        for tag, commit, guest in [
            ("v01.0.0", COMMIT, GUEST_OID),
            ("v0.1.0-01", COMMIT, GUEST_OID),
            ("v0.1.0", COMMIT, ZERO),
            ("v0.1.0", OLD, GUEST_OID),
        ]:
            with self.subTest(tag=tag, commit=commit, guest=guest):
                self.assertNotEqual(self.invoke(tag, commit, guest).returncode, 0)
                self.assertEqual(self.formula.read_text(), self.original)

    def test_ambiguous_formula_rejected(self):
        before = self.original + f'  sha256 "{ZERO}"\n'
        self.formula.write_text(before)
        self.assertNotEqual(self.invoke("v1.0.0").returncode, 0)
        self.assertEqual(self.formula.read_text(), before)

    def test_missing_apple_container_pin_rejected(self):
        with tarfile.open(self.archive, "w:gz") as tar:
            for relpath, payload in [(GUEST, GUEST_DATA), (MANIFEST, b"dependencies: []\n")]:
                info = tarfile.TarInfo(f"containerdock-{COMMIT}/{relpath}")
                info.size = len(payload)
                tar.addfile(info, io.BytesIO(payload))
        self.assertNotEqual(self.invoke("v1.0.0").returncode, 0)
        self.assertEqual(self.formula.read_text(), self.original)


if __name__ == "__main__":
    unittest.main()
