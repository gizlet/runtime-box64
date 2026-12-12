#!/usr/bin/env python3
"""Unit tests for Schema 3 Box64 runtime manifest, .gzl packaging, and notice generation."""

import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
import zipfile

PROJECT = Path(__file__).resolve().parent.parent


class PackagingTests(unittest.TestCase):
    def test_manifest_omits_entry_and_sets_schema3_mount_names(self) -> None:
        with TemporaryDirectory() as tmp:
            out = Path(tmp) / "manifest.json"
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/manifest.py"), str(PROJECT / "gizlet.toml"), str(out)],
                check=True,
            )
            manifest = json.loads(out.read_text(encoding="utf-8"))
            self.assertEqual(manifest["schema"], 3)
            self.assertEqual(manifest["kind"], "runtime")
            self.assertEqual(manifest["id"], "io.gizlet.runtime-box64")
            self.assertEqual(manifest["runtime"], 1)
            self.assertEqual(manifest["target"], "aarch64-unknown-linux-gnu")
            self.assertEqual(manifest["tier"], "lite")
            self.assertEqual(manifest["rootfs"], "runtime.sqfs")
            self.assertEqual(manifest["mount_names"], ["box64.squashfs"])
            self.assertNotIn("entry", manifest)
            self.assertNotIn("license", manifest)
            self.assertNotIn("links", manifest)

    def test_pack_creates_valid_schema3_gzl_with_guest_licenses(self) -> None:
        required_licenses = (
            "box64-MIT.txt",
            "gcc-runtime-GPL-3.0-with-GCC-exception-3.1.txt",
            "libpng12-libpng.txt",
            "libunwind-MIT.txt",
            "mbedtls-Apache-2.0.txt",
            "openssl-1.0-OpenSSL-SSLeay.txt",
            "openssl-1.1-OpenSSL.txt",
        )
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            stage = root / "stage"
            dist = root / "dist"
            (stage / "licenses").mkdir(parents=True)
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/manifest.py"), str(PROJECT / "gizlet.toml"), str(stage / "manifest.json")],
                check=True,
            )
            (stage / "runtime.sqfs").write_bytes(b"hsqs" + b"\x00" * 64)
            (stage / "LICENSE").write_text((PROJECT / "LICENSE").read_text(encoding="utf-8"), encoding="utf-8")
            (stage / "licenses/runtime-box64-MIT.txt").write_text(
                (PROJECT / "LICENSE").read_text(encoding="utf-8"), encoding="utf-8"
            )
            for name in required_licenses:
                src = PROJECT / "licenses" / name
                self.assertTrue(src.is_file() and src.stat().st_size > 0, f"missing repo license {src}")
                (stage / "licenses" / name).write_bytes(src.read_bytes())
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/pack.py"), str(stage), str(dist)],
                check=True,
            )
            gzls = list(dist.glob("*.gzl"))
            self.assertEqual(len(gzls), 1)
            with zipfile.ZipFile(gzls[0]) as archive:
                names = set(archive.namelist())
                self.assertIn("manifest.json", names)
                self.assertIn("runtime.sqfs", names)
                self.assertIn("CHECKSUMS", names)
                self.assertIn("licenses/runtime-box64-MIT.txt", names)
                for name in required_licenses:
                    member = f"licenses/{name}"
                    self.assertIn(member, names)
                    self.assertGreater(len(archive.read(member)), 0)
                manifest = json.loads(archive.read("manifest.json"))
                self.assertEqual(manifest["schema"], 3)
                self.assertNotIn("entry", manifest)

    def test_notice_includes_pinned_versions_guest_libs_and_exclusions(self) -> None:
        with TemporaryDirectory() as tmp:
            out = Path(tmp) / "NOTICE.md"
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/notice.py"), str(PROJECT), "0.4.4.0-dev.1", str(out)],
                check=True,
            )
            text = out.read_text(encoding="utf-8")
            self.assertIn("v0.4.4", text)
            self.assertIn("2.32.10", text)
            self.assertIn("20261208T000000Z", text)
            self.assertIn("lib/box64-x86_64-linux-gnu/", text)
            self.assertIn("libstdc++6", text)
            self.assertIn("libgcc-s1", text)
            self.assertIn("gcc-16-base", text)
            self.assertIn("OpenSSL Toolkit", text)
            self.assertIn("io.gizlet.runtime-box64-0.4.4.0-dev.1-source.tar", text)


if __name__ == "__main__":
    unittest.main()
