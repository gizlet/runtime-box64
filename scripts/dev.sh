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
        # shellcheck disable=SC2086
        bazel build --jobs="$bazel_jobs" ${BAZEL_FLAGS:-} //engine:launch //engine:box64
        ;;
    test)
        sh -n engine/build_box64.sh engine/package_box64.sh engine/smoke_box64.sh \
            bazel/build_sysroot.sh bazel/build_sdl2.sh bazel/build_runtime1_fixture.sh \
            scripts/dev.sh scripts/ci.sh
        "$python" -m py_compile scripts/manifest.py scripts/pack.py scripts/notice.py scripts/sources.py scripts/test_packaging.py
        "$python" scripts/test_packaging.py
        # shellcheck disable=SC2086
        bazel test --jobs="$bazel_jobs" ${BAZEL_FLAGS:-} --test_output=errors //engine:launch_unit_test //engine:box64_smoke_test
        # shellcheck disable=SC2086
        bazel build --jobs="$bazel_jobs" ${BAZEL_FLAGS:-} //engine:launch //engine:runtime
        ;;
    package)
        if [ "$#" -gt 2 ] || [ "${2:-$target}" != "$target" ]; then
            echo "This project packages $target." >&2
            exit 2
        fi
        # shellcheck disable=SC2086
        bazel build --jobs="$bazel_jobs" ${BAZEL_FLAGS:-} //engine:launch //engine:runtime
        mkdir -p "$dist"
        rm -f "$dist"/io.gizlet.runtime-box64-*-"$target"-lite.gzl
        staging=$(mktemp -d)
        trap 'rm -rf "$staging"' EXIT
        mkdir -p "$staging/bin" "$staging/licenses"
        install -m 0755 bazel-bin/engine/launch "$staging/bin/launch"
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
        cmp -s "$work/pkg/bin/launch" "$project/bazel-bin/engine/launch" || {
            echo "Packaged bin/launch differs from bazel-bin/engine/launch" >&2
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
assert m["entry"] == pkg["entry"] == "bin/launch", m
assert m["rootfs"] == pkg["rootfs"] == "runtime.sqfs", m
assert m["mount_names"] == pkg["mount_names"] == ["box64.squashfs"], m
assert "runtimes" not in m, m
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
        # shellcheck disable=SC2086
        bazel test --jobs="$bazel_jobs" ${BAZEL_FLAGS:-} --test_output=errors //engine:box64_smoke_test
        echo "Smoke verification passed for $gzl"
        ;;
    sources)
        "$python" scripts/sources.py
        ;;
    run)
        echo "Usage: bin/launch run --dir=<dir> --entry=<relpath> --save=<save_dir> [-- [--gptk=<relpath.gptk>] [--weston] <app_args...>]" >&2
        echo "On Gizlet OS, reference runner = \"github.com/gizlet/runtime-box64\" directly in gizlet.toml (or mount via mount_names from io.gizlet.runtime-pm)." >&2
        exit 2
        ;;
    *)
        echo "Usage: $0 build|test|package [TARGET]|smoke|sources|run" >&2
        exit 2
        ;;
esac
