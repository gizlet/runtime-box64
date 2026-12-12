# gizlet/runtime-box64

Shared **Box64 0.4.4** x86_64-to-ARM64 userspace translator runtime (`io.gizlet.runtime-box64`) for Gizlet OS (`mount_names = ["box64.squashfs"]`).

Built with **Bazel + `@gizlet_os`** as a Schema 3 `kind = "runtime"` package aligned with Gizlet OS `Runtime 1` (Debian `forky` arm64 snapshot `20261208T000000Z`).

## Contents of `runtime.sqfs`

- `bin/box64` (plus compatibility symlinks `box64` and `usr/bin/box64`): ARM64 Box64 0.4.4 compiled with `-DARM64=1 -DARM_DYNAREC=ON -DCMAKE_BUILD_TYPE=RelWithDebInfo -DNOGIT=1` and Gizlet relocatable prefix support.
- `lib/box64-x86_64-linux-gnu/` (plus symlink `usr/lib/box64-x86_64-linux-gnu`): x86_64 guest libraries — `libstdc++.so.6` and `libgcc_s.so.1` from pinned Debian `forky` `amd64` snapshot `20261208T000000Z` (with exact matching `gcc-16` corresponding source in `-source.tar`), plus permissive-licensed upstream Box64 `x64lib/` libraries (`libpng12.so.0`, OpenSSL, Mbed TLS, `libunwind.so.8`). These are x86_64 guest libraries only — zero ARM64 Runtime 1 system libraries are bundled.
- `etc/box64.box64rc`: Gizlet RK3326 / Mali Panfrost default `[*]` profile prepended to upstream Box64's per-application profiles, automatically loaded relative to the mounted runtime prefix while respecting explicit `BOX64_*` environment overrides.
- `usr/share/doc/`: embedded license notices.

## Runtime 1 Sharing & Invariants

- **Zero duplicate ARM64 system libraries**: `runtime.sqfs` bundles no ARM64 `libc6`, `ld-linux-aarch64.so.1`, Mesa (`libEGL*`, `libGLES*`, `libgbm*`, `libdrm*`, `dri/*`), ALSA (`libasound*`), or `libSDL2*`. At runtime, `bin/box64` links Runtime 1 glibc and wraps native Runtime 1 GL/EGL/GLES, SDL2, and ALSA libraries via `dlopen`.
- **Non-root compatible**: Verified under unprivileged UID `20001` with `PR_SET_NO_NEW_PRIVS` enabled inside `krun_vm_test`.

## Build, Test & Package

```sh
./scripts/dev.sh build      # Compile Box64 payload inside Debian forky arm64 sysroot
./scripts/dev.sh test       # Unit tests + krun_vm_test (ARM64 Linux & Apple Silicon macOS)
./scripts/dev.sh package    # Package Schema 3 .gzl into dist/
./scripts/dev.sh smoke      # Verify .gzl CHECKSUMS, manifest, and krun_vm_test
./scripts/dev.sh sources    # Generate dist/sources/*-NOTICE.md and *-source.tar
./scripts/ci.sh             # Full CI pipeline
```
