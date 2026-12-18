#!/usr/bin/env python3
"""Unit tests for Schema 3 Box64 runtime manifest, .gzl packaging, and notice generation."""

import json
from pathlib import Path
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
import zipfile

PROJECT = Path(__file__).resolve().parent.parent


def minimal_aarch64_elf(e_machine: int = 183, elf_class: int = 2, elf_data: int = 1, e_type: int = 3) -> bytes:
    # Minimal 64-byte ELF header (defaults to ELF64 LE ET_DYN EM_AARCH64).
    hdr = bytearray(64)
    hdr[0:4] = b"\x7fELF"
    hdr[4] = elf_class
    hdr[5] = elf_data
    hdr[6] = 1  # EV_CURRENT
    struct.pack_into("<HH", hdr, 16, e_type, e_machine)
    return bytes(hdr)


class PackagingTests(unittest.TestCase):
    def test_manifest_sets_schema3_entry_and_mount_names(self) -> None:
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
            self.assertEqual(manifest["entry"], "bin/launch")
            self.assertEqual(manifest["rootfs"], "runtime.sqfs")
            self.assertEqual(manifest["mount_names"], ["box64.squashfs"])
            self.assertNotIn("runtimes", manifest)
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
            (stage / "bin").mkdir(parents=True)
            (stage / "licenses").mkdir(parents=True)
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/manifest.py"), str(PROJECT / "gizlet.toml"), str(stage / "manifest.json")],
                check=True,
            )
            (stage / "bin/launch").write_bytes(minimal_aarch64_elf())
            (stage / "bin/launch").chmod(0o755)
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
                self.assertIn("bin/launch", names)
                self.assertIn("runtime.sqfs", names)
                self.assertIn("CHECKSUMS", names)
                launch_info = archive.getinfo("bin/launch")
                self.assertEqual((launch_info.external_attr >> 16) & 0o777, 0o755)
                self.assertIn("licenses/runtime-box64-MIT.txt", names)
                for name in required_licenses:
                    member = f"licenses/{name}"
                    self.assertIn(member, names)
                    self.assertGreater(len(archive.read(member)), 0)
                manifest = json.loads(archive.read("manifest.json"))
                self.assertEqual(manifest["schema"], 3)
                self.assertEqual(manifest["entry"], "bin/launch")
                self.assertNotIn("runtimes", manifest)

    def test_pack_rejects_missing_non_elf_and_wrong_arch_entry(self) -> None:
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            stage = root / "stage"
            dist = root / "dist"
            (stage / "bin").mkdir(parents=True)
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/manifest.py"), str(PROJECT / "gizlet.toml"), str(stage / "manifest.json")],
                check=True,
            )
            (stage / "runtime.sqfs").write_bytes(b"hsqs" + b"\x00" * 64)

            res_missing = subprocess.run(
                [sys.executable, str(PROJECT / "scripts/pack.py"), str(stage), str(dist)],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res_missing.returncode, 0)
            self.assertIn("missing entry", res_missing.stderr)

            (stage / "bin/launch").write_text("#!/bin/sh\necho hi\n", encoding="utf-8")
            (stage / "bin/launch").chmod(0o755)
            res = subprocess.run(
                [sys.executable, str(PROJECT / "scripts/pack.py"), str(stage), str(dist)],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("ELF", res.stderr)

            (stage / "bin/launch").write_bytes(minimal_aarch64_elf(e_machine=62))  # EM_X86_64
            (stage / "bin/launch").chmod(0o755)
            res_arch = subprocess.run(
                [sys.executable, str(PROJECT / "scripts/pack.py"), str(stage), str(dist)],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res_arch.returncode, 0)
            self.assertIn("AArch64", res_arch.stderr)

            (stage / "bin/launch").write_bytes(minimal_aarch64_elf(elf_class=1))  # ELFCLASS32
            (stage / "bin/launch").chmod(0o755)
            res_class = subprocess.run(
                [sys.executable, str(PROJECT / "scripts/pack.py"), str(stage), str(dist)],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res_class.returncode, 0)
            self.assertIn("64-bit", res_class.stderr)

    def test_notice_includes_pinned_versions_guest_libs_and_exclusions(self) -> None:
        with TemporaryDirectory() as tmp:
            out = Path(tmp) / "NOTICE.md"
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/notice.py"), str(PROJECT), "0.4.4.1-dev.1", str(out)],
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
            self.assertIn("io.gizlet.runtime-box64-0.4.4.1-dev.1-source.tar", text)


if __name__ == "__main__":
    unittest.main()
