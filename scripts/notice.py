#!/usr/bin/env python3
"""Writes NOTICE.md for io.gizlet.runtime-box64 from gizlet.toml, engine/upstream.bzl, and Debian locks."""

import json
import re
import sys
import tomllib
from pathlib import Path


def parse_upstream(path: Path) -> dict[str, str]:
    text = path.read_text(encoding="utf-8")
    out: dict[str, str] = {}
    for key in (
        "BOX64_VERSION",
        "BOX64_ARCHIVE",
        "BOX64_SHA256",
        "SDL2_VERSION",
        "SDL2_ARCHIVE",
        "SDL2_SHA256",
    ):
        match = re.search(rf'^{key}\s*=\s*"([^"]+)"', text, re.M)
        if not match:
            raise ValueError(f"{path}: missing {key}")
        out[key] = match.group(1)
    out["BOX64_URL"] = f"https://github.com/ptitSeb/box64/archive/refs/tags/v{out['BOX64_VERSION']}.tar.gz"
    out["SDL2_URL"] = f"https://github.com/libsdl-org/SDL/releases/download/release-{out['SDL2_VERSION']}/{out['SDL2_ARCHIVE']}"
    return out


def main() -> None:
    if len(sys.argv) != 4:
        sys.exit(f"usage: {sys.argv[0]} PROJECT_DIR VERSION OUTPUT_MD")

    project = Path(sys.argv[1]).resolve()
    version = sys.argv[2]
    output = Path(sys.argv[3])

    spec = tomllib.loads((project / "gizlet.toml").read_text(encoding="utf-8"))
    up = parse_upstream(project / "engine/upstream.bzl")
    build_lock = json.loads((project / "debian/forky-build/packages.lock.json").read_text(encoding="utf-8"))
    x64_guest_lock = json.loads((project / "debian/forky-x64-guest/packages.lock.json").read_text(encoding="utf-8"))
    rt1_lock = json.loads((project / "debian/runtime1/packages.lock.json").read_text(encoding="utf-8"))

    pkg = spec["packages"][0]
    mount_names = ", ".join(f"`{name}`" for name in pkg.get("mount_names", []))
    release = f"https://github.com/gizlet/runtime-box64/releases/tag/v{version}"

    abi_pkgs = [
        p for p in build_lock["packages"]
        if p["name"] in (
            "libc6-dev",
            "libasound2-dev",
            "libdrm-dev",
            "libegl-dev",
            "libgles-dev",
            "libudev-dev",
            "libwayland-dev",
            "zlib1g-dev",
        )
    ]

    lines = [
        f"# {spec['name']} ({spec['id']}) {version}: notices",
        "",
        f"This package provides the Gizlet Schema 3 engine runtime `{spec['id']}`",
        f"(mount aliases: {mount_names}), compiled for `aarch64-unknown-linux-gnu` inside",
        f"Debian `{build_lock['suite']}` snapshot `{build_lock['snapshot']}`",
        f"(`https://snapshot.debian.org/archive/debian/{build_lock['snapshot']}/`).",
        "",
        "## Runtime 1 alignment & excluded ARM64 libraries",
        "",
        "`runtime.sqfs` ships the ARM64 `bin/box64` binary, compatibility symlinks,",
        "default `etc/box64.box64rc` (tuned for RK3326 / Mali Panfrost), x86_64 guest",
        "libraries under `lib/box64-x86_64-linux-gnu/`, and copyright notices.",
        "It excludes all ARM64 system libraries — `libc6`, `ld-linux-aarch64.so.1`,",
        "`libstdc++6`, `libgcc_s`, Mesa (`libEGL*`, `libGLES*`, `libgbm*`, `libdrm*`,",
        "`dri/*`), ALSA (`libasound*`), and `libSDL2*` — reusing Gizlet OS `Runtime 1`",
        "at run time via dynamic linking and Box64 native library wrapping.",
        "Full license texts are also embedded inside `runtime.sqfs` under `/usr/share/doc/`.",
        "",
        "## Upstream & Debian components",
        "",
        f"- **Box64 (`ptitSeb/box64`)** (`v{up['BOX64_VERSION']}`): MIT License (`licenses/box64-MIT.txt`, `/usr/share/doc/box64/copyright`)",
        f"  - Source: `{up['BOX64_URL']}`",
        f"  - SHA-256: `{up['BOX64_SHA256']}`",
        f"- **Bundled x86_64 GCC guest libraries** (`lib/box64-x86_64-linux-gnu/{{libstdc++.so.6,libgcc_s.so.1}}`):",
        f"  - Sourced from pinned Debian `{x64_guest_lock['suite']}` `amd64` snapshot `{x64_guest_lock['snapshot']}` (`libstdc++6`, `libgcc-s1`, `gcc-16-base`)",
        "  - License: GPL-3.0-or-later WITH GCC-exception-3.1 (`licenses/gcc-runtime-GPL-3.0-with-GCC-exception-3.1.txt`, `/usr/share/doc/gcc-16-x86_64/copyright`, `/usr/share/doc/gcc-runtime-gpl3/copyright`)",
        "  - Corresponding Debian `gcc-16` source package is shipped in `-source.tar`.",
        "- **Permissive-licensed x86_64 guest libraries** (`lib/box64-x86_64-linux-gnu/`, from pinned upstream Box64 `x64lib/`):",
        "  - `libpng12.so.0` (1.2.54, https://www.libpng.org/): libpng License (`licenses/libpng12-libpng.txt`, `/usr/share/doc/libpng12/copyright`)",
        "  - `libcrypto.so.1.0.0`, `libssl.so.1.0.0` (OpenSSL 1.0.1, https://www.openssl.org/): OpenSSL / Original SSLeay License (`licenses/openssl-1.0-OpenSSL-SSLeay.txt`, `/usr/share/doc/openssl-1.0/copyright`)",
        "  - `libcrypto.so.1.1`, `libssl.so.1.1` (OpenSSL 1.1.1n, https://www.openssl.org/): OpenSSL License (`licenses/openssl-1.1-OpenSSL.txt`, `/usr/share/doc/openssl-1.1/copyright`)",
        "  - `libmbedcrypto.so.7` (`.3`), `libmbedtls.so.14` (`.12`), `libmbedx509.so.1` (`.0`) (Mbed TLS, Copyright The Mbed TLS Contributors, https://www.trustedfirmware.org/projects/mbed-tls/): Apache-2.0 (`licenses/mbedtls-Apache-2.0.txt`, `/usr/share/doc/mbedtls/copyright`)",
        "  - `libunwind.so.8` (https://www.nongnu.org/libunwind/): MIT License (`licenses/libunwind-MIT.txt`, `/usr/share/doc/libunwind/copyright`)",
        f"- **SDL2 ABI fixture** (`{up['SDL2_VERSION']}`): zlib License (used in Runtime 1 smoke fixture; wrapped from Runtime 1 `libSDL2-2.0.so.0` at run time)",
        f"  - Source: `{up['SDL2_URL']}`",
        f"  - SHA-256: `{up['SDL2_SHA256']}`",
        "- **Gizlet packaging, relocatable prefix patch & Bazel rules**: MIT License (`licenses/runtime-box64-MIT.txt`, `/usr/share/doc/runtime-box64/copyright`, `https://github.com/gizlet/runtime-box64`)",
        "",
        "### Third-party acknowledgments",
        "",
        "This product includes software developed by the OpenSSL Project for use in",
        "the OpenSSL Toolkit (https://www.openssl.org/). This product includes",
        "cryptographic software written by Eric Young (eay@cryptsoft.com).",
        "",
        "## Corresponding source",
        "",
        f"The corresponding source archive is attached to {release} as",
        f"`{spec['id']}-{version}-source.tar`, containing the pinned upstream tarballs,",
        "pinned Debian x86_64 guest GCC source (`gcc-16`) and ARM64 sysroot ABI source",
        "packages listed below, and this repository's Bazel rules, patches,",
        "configuration, and build scripts.",
        "",
        "### Pinned Debian x86_64 guest packages (corresponding sources included in `-source.tar`)",
        "",
        "| Package | Architecture | Version |",
        "| --- | --- | --- |",
    ]
    for p in x64_guest_lock["packages"]:
        lines.append(f"| {p['name']} | {x64_guest_lock['architecture']} | {p['version']} |")

    lines += [
        "",
        "### Pinned Debian ARM64 ABI packages (corresponding sources included in `-source.tar`)",
        "",
        "| Package | Version |",
        "| --- | --- |",
    ]
    for p in abi_pkgs:
        lines.append(f"| {p['name']} | {p['version']} |")

    lines += [
        "",
        "### Runtime 1 ABI baseline packages (not bundled in `runtime.sqfs`)",
        "",
        "| Package | Version |",
        "| --- | --- |",
    ]
    for p in rt1_lock["packages"]:
        if p["name"] in ("libc6", "libasound2t64", "libdrm2", "libegl1", "libegl-mesa0", "libgbm1", "libgles2", "libstdc++6", "libwayland-client0", "zlib1g"):
            lines.append(f"| {p['name']} | {p['version']} |")

    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text("\n".join(lines) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
