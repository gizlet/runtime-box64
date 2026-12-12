#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
project=$PWD
dist=${GIZLET_DIST:-"$project/dist"}
bazel_jobs=${BAZEL_JOBS:-4}
if [ -z "${PYTHON:-}" ]; then
    for cand in python3 python3.14 python3.13 python3.12 python3.11 /opt/homebrew/bin/python3 /usr/local/bin/python3; do
        if command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then
            python=$cand
            break
        fi
    done
    [ -n "${python:-}" ] || { echo "Python 3.11 or newer is required." >&2; exit 1; }
else
    python=$PYTHON
fi
target=aarch64-unknown-linux-gnu

case ${1:-} in
    build)
        bazel build --jobs="$bazel_jobs" //engine:box64
        ;;
    test)
        sh -n engine/build_box64.sh engine/package_box64.sh engine/smoke_box64.sh \
            bazel/build_sysroot.sh bazel/build_sdl2.sh bazel/build_runtime1_fixture.sh \
            scripts/dev.sh scripts/ci.sh
        "$python" -m py_compile scripts/manifest.py scripts/pack.py scripts/notice.py scripts/sources.py scripts/test_packaging.py
        "$python" scripts/test_packaging.py
        bazel test --jobs="$bazel_jobs" --test_output=errors //engine:box64_smoke_test
        bazel build --jobs="$bazel_jobs" //engine:runtime
        ;;
    package)
        if [ "$#" -gt 2 ] || [ "${2:-$target}" != "$target" ]; then
            echo "This project packages $target." >&2
            exit 2
        fi
        bazel build --jobs="$bazel_jobs" //engine:runtime
        mkdir -p "$dist"
        rm -f "$dist"/io.gizlet.runtime-box64-*-"$target"-lite.gzl
        staging=$(mktemp -d)
        trap 'rm -rf "$staging"' EXIT
        mkdir -p "$staging/licenses"
        install -m 0644 bazel-bin/engine/runtime.sqfs "$staging/runtime.sqfs"
        install -m 0644 LICENSE "$staging/LICENSE"
        install -m 0644 LICENSE "$staging/licenses/runtime-box64-MIT.txt"
        for lic in "$project"/licenses/*.txt; do
            [ -f "$lic" ] || continue
            install -m 0644 "$lic" "$staging/licenses/$(basename "$lic")"
        done
        "$python" scripts/manifest.py gizlet.toml "$staging/manifest.json"
        version=$("$python" -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' "$staging/manifest.json")
        "$python" scripts/notice.py "$project" "$version" "$staging/NOTICE.md"
        "$python" scripts/pack.py "$staging" "$dist"
        ;;
    smoke)
        version=$("$python" -c 'import tomllib, sys; print(tomllib.loads(open(sys.argv[1]).read())["version"])' "$project/gizlet.toml")
        gzl="$dist/io.gizlet.runtime-box64-${version}-${target}-lite.gzl"
        [ -f "$gzl" ] || { echo "No .gzl package found at $gzl; run '$0 package' first." >&2; exit 2; }
        work=$(mktemp -d)
        trap 'rm -rf "$work"' EXIT
        "$python" -I -m zipfile -e "$gzl" "$work/pkg"
        if command -v sha256sum >/dev/null 2>&1; then
            (cd "$work/pkg" && sha256sum --quiet -c CHECKSUMS)
        else
            (cd "$work/pkg" && shasum -a 256 -c CHECKSUMS >/dev/null)
        fi
        cmp -s "$work/pkg/runtime.sqfs" "$project/bazel-bin/engine/runtime.sqfs" || {
            echo "Packaged runtime.sqfs differs from bazel-bin/engine/runtime.sqfs" >&2
            exit 1
        }
        "$python" - "$work/pkg/manifest.json" "$project/gizlet.toml" "$work/pkg" <<'PY'
import json, sys, tomllib
from pathlib import Path
m = json.loads(open(sys.argv[1]).read())
t = tomllib.loads(open(sys.argv[2]).read())
pkg_root = Path(sys.argv[3])
pkg = t["packages"][0]
assert m["schema"] == 3, m
assert m["kind"] == "runtime", m
assert m["id"] == t["id"] == "io.gizlet.runtime-box64", m
assert m["name"] == t["name"], m
assert m["version"] == t["version"], m
assert m["runtime"] == t.get("runtime", 1) == 1, m
assert m["target"] == pkg["target"], m
assert m["tier"] == pkg["tier"], m
assert m["rootfs"] == pkg["rootfs"] == "runtime.sqfs", m
assert m["mount_names"] == pkg["mount_names"] == ["box64.squashfs"], m
assert "entry" not in m, m
required_licenses = (
    "LICENSE",
    "NOTICE.md",
    "licenses/runtime-box64-MIT.txt",
    "licenses/box64-MIT.txt",
    "licenses/gcc-runtime-GPL-3.0-with-GCC-exception-3.1.txt",
    "licenses/libpng12-libpng.txt",
    "licenses/libunwind-MIT.txt",
    "licenses/mbedtls-Apache-2.0.txt",
    "licenses/openssl-1.0-OpenSSL-SSLeay.txt",
    "licenses/openssl-1.1-OpenSSL.txt",
)
for rel in required_licenses:
    p = pkg_root / rel
    assert p.is_file() and p.stat().st_size > 0, f"missing or empty {rel} in .gzl"
PY
        bazel test --jobs="$bazel_jobs" --test_output=errors //engine:box64_smoke_test
        echo "Smoke verification passed for $gzl"
        ;;
    sources)
        "$python" scripts/sources.py
        ;;
    run)
        echo "io.gizlet.runtime-box64 is a shared engine/compat runtime (mount_names = [\"box64.squashfs\"]); invoke via Gizlet OS Runtime 1 or runtime-pm." >&2
        exit 2
        ;;
    *)
        echo "Usage: $0 build|test|package [TARGET]|smoke|sources|run" >&2
        exit 2
        ;;
esac
