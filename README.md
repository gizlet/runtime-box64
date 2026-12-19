# gizlet/runtime-box64

Shared **Box64 0.4.4** x86_64-to-ARM64 userspace translator runtime (`io.gizlet.runtime-box64`) for Gizlet OS. Apps use it as a Schema 3 direct `runner` (`bin/launch`, with optional `--weston` and `--gptk`). It also keeps `mount_names = ["box64.squashfs"]` as legacy compatibility for existing `io.gizlet.runtime-pm` ports.

Built with **Bazel + `@gizlet_os`** as a Schema 3 `kind = "runtime"` package for Gizlet OS `Runtime 1`; its Debian snapshots follow `gizlet/os` `runtime/packages.json`.

Invariants for contributors: [AGENTS.md](AGENTS.md). Cross-repo runner contract: [runtimes.md](https://github.com/gizlet/skill/blob/main/skills/gizlet-dev/references/runtimes.md) and the [porting guide](https://github.com/gizlet/skill/blob/main/skills/gizlet-dev/references/porting.md).

## Direct Runner Usage

x86_64 Linux games and apps can target `io.gizlet.runtime-box64` directly in `gizlet.toml` without `runtime-pm`:

```toml
[[packages]]
runner = "github.com/gizlet/runtime-box64"
entry = "game.x86_64"
args = ["--gptk=controls.gptk"]
```

Apps that need a Wayland / XWayland compositor opt in with `--weston` and declare `runtime-westonpack` on the **app** package itself (`runtime-box64` does not require `runtime-westonpack` globally):

```toml
[[packages]]
runner = "github.com/gizlet/runtime-box64"
runtimes = ["github.com/gizlet/runtime-westonpack"]
entry = "game.x86_64"
args = ["--weston", "--gptk=controls.gptk"]
```

- **Entry binary**: `bin/launch` (static `aarch64-unknown-linux-musl` binary placed alongside `runtime.sqfs` inside the `.gzl`).
- **Runner protocol**: `bin/launch run --dir=<dir> --entry=<relpath> --save=<save_dir> [--gptk=<relpath>] [--weston] [-- [--gptk=<relpath>] [--weston] <app_args...>]`. `--gptk` and `--weston` are the only runner options; they are accepted before `--` and as leading options after `--` (stopping at a second `--`, which is consumed, or the first other argument; all remaining arguments are passed verbatim to the `x86_64` program).
- **No executable bit required**: `--entry` must be a regular file strictly inside `--dir`, without requiring `+x`, so binaries stored on `noexec` TF2 cards execute cleanly via Box64's userspace ELF loader.
- **Default mode vs. `--weston`**: Without `--weston`, `bin/launch` runs `<root>/bin/box64 <entry> <app_args...>` directly via Runtime 1 (preferring `bin/gizlet-run`, falling back to `lib/ld-linux-aarch64.so.1 --library-path <rt1>/lib[:<LD_LIBRARY_PATH>]`). With `--weston`, it locates `io.gizlet.runtime-westonpack` via `GIZLET_RUNTIMES_JSON` (by id, or a `mount_names` entry starting with `weston`; falling back to `/run/gizlet/mnt/io.gizlet.runtime-westonpack`) and wraps the invocation with `/bin/sh <weston>/westonwrap.sh drm gl kiosk system ...`, leaving `WESTON_DISABLE_XWAYLAND` untouched so X11/XWayland titles work out of the box.
- **`--gptk=<relpath>`**: optionally spawns Runtime 1's `bin/gptokeyb2 box64 -c <file>` (resolving `<relpath>` inside `--dir`, or `GIZLET_APP_DIR` if separate, and prepending `lib/libinterpose.aarch64.so` to `LD_PRELOAD` for `gptokeyb2` only), forwarding `SIGTERM`/`SIGINT`/`SIGHUP` and terminating `gptokeyb2` when the app exits.
- **Environment**: `bin/launch` redirects `HOME`, `TMPDIR` and the XDG / Mesa cache directories under `--save`; the full list of variables it reads and sets is in [AGENTS.md](AGENTS.md#runner-contract).
- **Legacy PortMaster compatibility**: `mount_names = ["box64.squashfs"]` lets existing `io.gizlet.runtime-pm` ports mount the same `runtime.sqfs`. `runtime-pm` is frozen (existing installs only); new ports must not depend on it and use the direct runner above ([porting guide](https://github.com/gizlet/skill/blob/main/skills/gizlet-dev/references/porting.md)).

## Contents of `runtime.sqfs`

- `bin/box64` (plus compatibility symlinks `box64` and `usr/bin/box64`): ARM64 Box64 0.4.4 compiled with `-DARM64=1 -DARM_DYNAREC=ON -DCMAKE_BUILD_TYPE=RelWithDebInfo -DNOGIT=1` and Gizlet relocatable prefix support.
- `lib/box64-x86_64-linux-gnu/` (plus symlink `usr/lib/box64-x86_64-linux-gnu`): x86_64 guest libraries — `libstdc++.so.6` and `libgcc_s.so.1` from the pinned Debian `forky` `amd64` snapshot (with exact matching `gcc-16` corresponding source in `-source.tar`), plus permissive-licensed upstream Box64 `x64lib/` libraries (`libpng12.so.0`, OpenSSL, Mbed TLS, `libunwind.so.8`). These are x86_64 guest libraries only — zero ARM64 Runtime 1 system libraries are bundled.
- `etc/box64.box64rc`: Gizlet RK3326 / Mali Panfrost default `[*]` profile prepended to upstream Box64's per-application profiles, automatically loaded relative to the mounted runtime prefix while respecting explicit `BOX64_*` environment overrides.
- `usr/share/doc/`: embedded license notices.

## Runtime 1 Sharing & Invariants

- **No duplicate ARM64 system libraries**: `bin/box64` is the only AArch64 ELF in `runtime.sqfs`; glibc, Mesa/GLVND, libdrm, ALSA, SDL2 and `gptokeyb2` come from Runtime 1 (`$GIZLET_RUNTIME_1`, otherwise probed at the standard Gizlet OS locations). `engine/package_box64.sh` fails the build if any of them is bundled; the exact rules are in [AGENTS.md](AGENTS.md#invariants).
- **Non-root compatible**: no container or namespace; `engine/smoke_box64.sh` verifies Box64 under unprivileged UID `20001` with `PR_SET_NO_NEW_PRIVS` inside `krun_vm_test`.

## Build, Test & Package

```sh
./scripts/dev.sh build      # Build static bin/launch runner and Box64 payload
./scripts/dev.sh test       # Packaging tests, Rust launch unit tests, and krun_vm_test
./scripts/dev.sh package    # Build bin/launch + runtime.sqfs and package Schema 3 .gzl into dist/
./scripts/dev.sh smoke      # Verify .gzl CHECKSUMS, bin/launch, manifest, and krun_vm_test
./scripts/dev.sh sources    # Generate dist/sources/*-NOTICE.md and *-source.tar
./scripts/ci.sh             # Full CI pipeline
```
