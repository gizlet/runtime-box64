#!/bin/bash
# Smoke verification for runtime.sqfs inside the forky VM/namespace:
#   1. Unpacks runtime.sqfs and asserts zero duplicate ARM64 libc6 / Mesa / ALSA / SDL2.
#   2. Verifies bin/box64 is the sole AArch64 ELF and lib/box64-x86_64-linux-gnu/* are x86-64.
#   3. Unpacks Runtime 1 fixture and verifies ld-linux-aarch64.so.1 --list has 0 missing deps.
#   4. Runs box64 --version as non-root UID 20001 with PR_SET_NO_NEW_PRIVS under Runtime 1.
#   5. Compiles and executes both a static x86_64 ELF and a dynamically-linked x86_64 ELF
#      under box64 as UID 20001 (NoNewPrivileges) against the Runtime 1 fixture, verifying:
#        - ARM64 DynaRec execution (integer + libm FP)
#        - Automatic discovery of <runtime>/lib/box64-x86_64-linux-gnu/ (libstdc++.so.6, libpng12.so.0)
#        - Native Runtime 1 wrapping (libEGL.so.1, libGLESv2.so.2, libSDL2-2.0.so.0, libasound.so.2)
#        - Automatic loading of <runtime>/etc/box64.box64rc and env override precedence
set -eu

sqfs=$1
rt1_tar=$2

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

rootfs="$work/rootfs"
rt1="$work/rt1"
guest_dir="$work/guest"
unpriv_home="$work/home"
unpriv_cache="$work/cache"
mkdir -p "$rt1" "$guest_dir" "$unpriv_home/.config" "$unpriv_home/.local/share" "$unpriv_cache/mesa"

unsquashfs -q -d "$rootfs" "$sqfs"
tar -xzf "$rt1_tar" -C "$rt1"

# 1. Zero forbidden ARM64 system libraries outside x86_64 guest lib dir.
forbidden=$(find "$rootfs" \
    -path "$rootfs/lib/box64-x86_64-linux-gnu" -prune -o \
    \( \( -type f -o -type l \) \( \
        -name 'libc.so*' -o -name 'ld-linux-aarch64.so*' -o \
        -name 'libm.so*' -o -name 'libmvec.so*' -o -name 'libpthread.so*' -o \
        -name 'libdl.so*' -o -name 'librt.so*' -o -name 'libresolv.so*' -o \
        -name 'libstdc++*' -o -name 'libgcc_s*' -o \
        -name 'libEGL*' -o -name 'libGLES*' -o -name 'libGLX*' -o \
        -name 'libOpenGL*' -o -name 'libGLdispatch*' -o -name 'libglvnd*' -o \
        -name 'libgbm*' -o -name 'libdrm*' -o -name 'libgallium*' -o \
        -name 'libglapi*' -o -name 'libLLVM*' -o \
        -name 'libasound*' -o -name 'libSDL2*' -o -name 'libSDL3*' -o -name 'libSDL*' \
    \) -o -type d \( -name 'dri' -o -name 'gconv' -o -name 'alsa-lib' \) \) -print)
[ -z "$forbidden" ] || { echo "FAIL: forbidden system libraries in runtime.sqfs: $forbidden" >&2; exit 1; }

# 2. Required layout, sole AArch64 ELF, and x86-64 guest lib architecture checks.
for req in \
    bin/box64 \
    box64 \
    usr/bin/box64 \
    lib/box64-x86_64-linux-gnu/libstdc++.so.6 \
    lib/box64-x86_64-linux-gnu/libgcc_s.so.1 \
    lib/box64-x86_64-linux-gnu/libpng12.so.0 \
    usr/lib/box64-x86_64-linux-gnu/libstdc++.so.6 \
    etc/box64.box64rc \
    usr/share/doc/box64/copyright \
    usr/share/doc/gcc-16-x86_64/copyright \
    usr/share/doc/gcc-runtime-gpl3/copyright \
    usr/share/doc/libpng12/copyright \
    usr/share/doc/libunwind/copyright \
    usr/share/doc/mbedtls/copyright \
    usr/share/doc/openssl-1.0/copyright \
    usr/share/doc/openssl-1.1/copyright \
    usr/share/doc/runtime-box64/copyright; do
    [ -s "$rootfs/$req" ] || { echo "FAIL: missing or empty $req in runtime.sqfs" >&2; exit 1; }
done
[ ! -e "$rootfs/lib/box64-x86_64-linux-gnu/libstdc++.so.5" ] || {
    echo "FAIL: unpinned prebuilt libstdc++.so.5 must not be shipped" >&2
    exit 1
}

aarch64_elfs=$(find "$rootfs" -type f -exec sh -c '
    for p do
        if readelf -h "$p" 2>/dev/null | grep -q "Machine:.*AArch64"; then
            printf "%s\n" "$p"
        fi
    done
' sh {} +)
if [ "$aarch64_elfs" != "$rootfs/bin/box64" ]; then
    echo "FAIL: expected only bin/box64 to be AArch64 ELF, found: $aarch64_elfs" >&2
    exit 1
fi

for f in "$rootfs/lib/box64-x86_64-linux-gnu"/*; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    readelf -h "$f" | grep -q 'Machine:.*Advanced Micro Devices X86-64' || {
        echo "FAIL: non-x86_64 file in lib/box64-x86_64-linux-gnu/: $f" >&2
        exit 1
    }
done

# 3. Verify bin/box64 has zero unresolved dynamic symbols against Runtime 1 fixture.
ld_out=$("$rt1/lib/ld-linux-aarch64.so.1" --library-path "$rt1/lib" --list "$rootfs/bin/box64" 2>&1) || {
    echo "$ld_out" >&2
    exit 1
}
echo "$ld_out"
if printf '%s\n' "$ld_out" | grep -q 'not found'; then
    echo "FAIL: unresolved dynamic symbols in bin/box64" >&2
    exit 1
fi

# 4. Build tiny real x86_64 Linux ELF binaries (static + dynamically linked).
cat > "$guest_dir/static_test.S" <<'ASM'
.section .rodata
msg:
    .ascii "BOX64_STATIC_OK sum=4950\n"
    .set msg_len, . - msg

.section .text
.global _start
_start:
    # Compute sum(0..99) = 4950 in x86_64 integer loop to exercise DynaRec.
    xor %eax, %eax
    xor %ecx, %ecx
1:
    add %ecx, %eax
    inc %ecx
    cmp $100, %ecx
    jl 1b
    cmp $4950, %eax
    jne fail

    # write(1, msg, msg_len)
    mov $1, %eax
    mov $1, %edi
    lea msg(%rip), %rsi
    mov $msg_len, %edx
    syscall

    # exit_group(0)
    mov $231, %eax
    xor %edi, %edi
    syscall
fail:
    mov $231, %eax
    mov $42, %edi
    syscall
ASM

x86_64-linux-gnu-gcc -nostdlib -static -Wl,--build-id=none \
    "$guest_dir/static_test.S" -o "$guest_dir/guest_static.x86_64"
readelf -h "$guest_dir/guest_static.x86_64" | grep -q 'Machine:.*Advanced Micro Devices X86-64'

cat > "$guest_dir/dyn_test.c" <<'C'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <unistd.h>

typedef struct {
    uint8_t major;
    uint8_t minor;
    uint8_t patch;
} SDL_version;

static void *must_dlopen(const char *name) {
    void *h = dlopen(name, RTLD_NOW);
    if (!h) {
        fprintf(stderr, "dlopen(%s) failed: %s\n", name, dlerror());
        exit(10);
    }
    return h;
}

static void *must_dlsym(void *h, const char *lib, const char *sym) {
    dlerror();
    void *p = dlsym(h, sym);
    if (!p) {
        fprintf(stderr, "dlsym(%s, %s) failed: %s\n", lib, sym, dlerror());
        exit(11);
    }
    return p;
}

static void check_rt1_maps(const char *rt1_lib) {
    FILE *fp = fopen("/proc/self/maps", "r");
    if (!fp) {
        perror("fopen(/proc/self/maps)");
        exit(12);
    }
    int seen_egl = 0, seen_gles = 0, seen_sdl2 = 0, seen_alsa = 0;
    char line[1024];
    while (fgets(line, sizeof(line), fp)) {
        if (strstr(line, "/usr/lib/aarch64-linux-gnu/") || strstr(line, "/lib/aarch64-linux-gnu/")) {
            fprintf(stderr, "unexpected host ARM64 library mapped: %s", line);
            fclose(fp);
            exit(13);
        }
        if (strstr(line, rt1_lib)) {
            if (strstr(line, "libEGL.so.1")) seen_egl = 1;
            if (strstr(line, "libGLESv2.so.2")) seen_gles = 1;
            if (strstr(line, "libSDL2-2.0.so.0")) seen_sdl2 = 1;
            if (strstr(line, "libasound.so.2")) seen_alsa = 1;
        }
    }
    fclose(fp);
    if (!seen_egl || !seen_gles || !seen_sdl2 || !seen_alsa) {
        fprintf(stderr, "missing Runtime 1 mappings: egl=%d gles=%d sdl2=%d alsa=%d\n",
                seen_egl, seen_gles, seen_sdl2, seen_alsa);
        exit(14);
    }
}

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "missing rt1 lib path arg\n");
        return 1;
    }
    uid_t uid = getuid();
    uid_t euid = geteuid();
    int nnp = prctl(PR_GET_NO_NEW_PRIVS, 0, 0, 0, 0);
    if (uid != 20001 || euid != 20001 || nnp != 1) {
        fprintf(stderr, "unexpected privs: uid=%u euid=%u nnp=%d\n", uid, euid, nnp);
        return 2;
    }

    /* Exercise x86_64 FP + libm math under ARM64 DynaRec. */
    double acc = 0.0;
    for (int i = 1; i <= 100; ++i) {
        acc += sqrt((double)(i * i));
    }
    if ((int)(acc + 0.5) != 5050) {
        fprintf(stderr, "math mismatch: %.6f\n", acc);
        return 3;
    }

    /* Verify auto-discovered x86_64 guest libs in <runtime>/lib/box64-x86_64-linux-gnu/. */
    void *h_stdcxx = must_dlopen("libstdc++.so.6");
    (void)must_dlsym(h_stdcxx, "libstdc++.so.6", "_Znwm");

    void *h_png = must_dlopen("libpng12.so.0");
    uint32_t (*png_ver_fn)(void) = (uint32_t (*)(void))must_dlsym(h_png, "libpng12.so.0", "png_access_version_number");
    uint32_t png_ver = png_ver_fn();

    /* Verify native Runtime 1 wrapped libraries (Mesa EGL/GLESv2, SDL2, ALSA). */
    void *h_egl = must_dlopen("libEGL.so.1");
    (void)must_dlsym(h_egl, "libEGL.so.1", "eglGetProcAddress");

    void *h_gles = must_dlopen("libGLESv2.so.2");
    (void)must_dlsym(h_gles, "libGLESv2.so.2", "glGetString");

    void *h_sdl2 = must_dlopen("libSDL2-2.0.so.0");
    void (*sdl_ver_fn)(SDL_version *) = (void (*)(SDL_version *))must_dlsym(h_sdl2, "libSDL2-2.0.so.0", "SDL_GetVersion");
    SDL_version sv = {0, 0, 0};
    sdl_ver_fn(&sv);

    void *h_alsa = must_dlopen("libasound.so.2");
    const char *(*alsa_ver_fn)(void) = (const char *(*)(void))must_dlsym(h_alsa, "libasound.so.2", "snd_asoundlib_version");
    const char *alsa_ver = alsa_ver_fn();

    check_rt1_maps(argv[1]);

    printf("BOX64_DYN_OK uid=%u nnp=%d sum=%d png=%u sdl=%u.%u.%u alsa=%s rt1_maps=ok\n",
           uid, nnp, (int)(acc + 0.5), png_ver,
           sv.major, sv.minor, sv.patch, alsa_ver ? alsa_ver : "null");
    fflush(stdout);

    dlclose(h_alsa);
    dlclose(h_sdl2);
    dlclose(h_gles);
    dlclose(h_egl);
    dlclose(h_png);
    dlclose(h_stdcxx);
    return 0;
}
C

x86_64-linux-gnu-gcc -O2 "$guest_dir/dyn_test.c" -o "$guest_dir/guest_dyn.x86_64" -lm -ldl
readelf -h "$guest_dir/guest_dyn.x86_64" | grep -q 'Machine:.*Advanced Micro Devices X86-64'

# Make test tree readable by unprivileged UID 20001 and grant ownership of writable dirs.
chmod 0755 "$work"
chmod -R a+rX "$rootfs" "$rt1" "$guest_dir"
chown -R 20001:20001 "$unpriv_home" "$unpriv_cache"

# Helper: execute a command under Runtime 1 ld-linux-aarch64.so.1 as non-root
# UID/GID 20001 with PR_SET_NO_NEW_PRIVS=1.
run_unpriv_rt1() {
    python3 - "$rt1" "$unpriv_home" "$unpriv_cache" "$@" <<'PY'
import ctypes, os, subprocess, sys

rt1, home, cache = sys.argv[1:4]
cmd = sys.argv[4:]

libc = ctypes.CDLL("libc.so.6", use_errno=True)
PR_SET_NO_NEW_PRIVS = 38

def drop_privs():
    os.setgid(20001)
    os.setuid(20001)
    if libc.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0:
        err = ctypes.get_errno()
        raise OSError(err, os.strerror(err))

env = {
    "PATH": "/usr/bin:/bin",
    "HOME": home,
    "XDG_CONFIG_HOME": f"{home}/.config",
    "XDG_DATA_HOME": f"{home}/.local/share",
    "XDG_CACHE_HOME": cache,
    "MESA_SHADER_CACHE_DIR": f"{cache}/mesa",
    "__EGL_VENDOR_LIBRARY_DIRS": f"{rt1}/share/glvnd/egl_vendor.d",
    "LIBGL_DRIVERS_PATH": f"{rt1}/lib/dri",
    "GBM_BACKENDS_PATH": f"{rt1}/lib/gbm",
    "ALSA_CONFIG_DIR": f"{rt1}/share/alsa",
    "ALSA_CONFIG_PATH": f"{rt1}/share/alsa/alsa.conf",
    "SDL_VIDEODRIVER": "dummy",
    "SDL_AUDIODRIVER": "dummy",
    "LD_LIBRARY_PATH": f"{rt1}/lib",
}
for k, v in os.environ.items():
    if k.startswith("BOX64_"):
        env[k] = v

full_cmd = [f"{rt1}/lib/ld-linux-aarch64.so.1", "--library-path", f"{rt1}/lib", *cmd]
proc = subprocess.run(full_cmd, env=env, preexec_fn=drop_privs)
raise SystemExit(proc.returncode)
PY
}

# 5a. box64 --version via bin/box64 and root symlink box64 as UID 20001.
ver_out=$(run_unpriv_rt1 "$rootfs/bin/box64" --version 2>&1)
echo "Box64 version: $ver_out"
printf '%s\n' "$ver_out" | grep -qi 'Box64.*arm64.*v0\.4\.4.*Dynarec'

sym_ver=$(run_unpriv_rt1 "$rootfs/box64" --version 2>&1)
printf '%s\n' "$sym_ver" | grep -qi 'Box64.*arm64.*v0\.4\.4.*Dynarec'

# 5b. Execute static x86_64 ELF binary under UID 20001 + NoNewPrivileges.
static_out=$(run_unpriv_rt1 "$rootfs/bin/box64" "$guest_dir/guest_static.x86_64" 2>&1)
echo "=== static x86_64 run ==="
echo "$static_out"
printf '%s\n' "$static_out" | grep -q 'BOX64_STATIC_OK sum=4950'

# 5c. Execute dynamically-linked x86_64 ELF binary under UID 20001 + NoNewPrivileges,
#     verifying bundled x86_64 guest libs, Runtime 1 wrapped libs, and auto-loaded box64.box64rc.
dyn_out=$(BOX64_LOG=1 run_unpriv_rt1 "$rootfs/bin/box64" "$guest_dir/guest_dyn.x86_64" "$rt1/lib" 2>&1)
echo "=== dynamic x86_64 run (BOX64_LOG=1) ==="
echo "$dyn_out"
printf '%s\n' "$dyn_out" | grep -q 'BOX64_DYN_OK uid=20001 nnp=1 sum=5050 png=10254 sdl=2\.32\.10 alsa=.*rt1_maps=ok'
printf '%s\n' "$dyn_out" | grep -qF "Using emulated $rootfs/lib/box64-x86_64-linux-gnu/libstdc++.so.6"
printf '%s\n' "$dyn_out" | grep -qF "Using emulated $rootfs/lib/box64-x86_64-linux-gnu/libgcc_s.so.1"
printf '%s\n' "$dyn_out" | grep -qF "Using emulated $rootfs/lib/box64-x86_64-linux-gnu/libpng12.so.0"
printf '%s\n' "$dyn_out" | grep -q 'BOX64_WRAP_EGL=1'
printf '%s\n' "$dyn_out" | grep -q 'BOX64_DYNACACHE_LIMIT=64'

# 5d. Verify explicit BOX64_* environment variables override <runtime>/etc/box64.box64rc [*] defaults.
override_out=$(BOX64_LOG=1 BOX64_WRAP_EGL=0 BOX64_DYNACACHE=0 run_unpriv_rt1 "$rootfs/bin/box64" "$guest_dir/guest_static.x86_64" 2>&1)
echo "=== env override check ==="
echo "$override_out"
printf '%s\n' "$override_out" | grep -q 'BOX64_STATIC_OK sum=4950'
printf '%s\n' "$override_out" | grep -q 'BOX64_WRAP_EGL=0'
printf '%s\n' "$override_out" | grep -q 'BOX64_DYNACACHE=0'

echo "smoke_box64.sh: all checks passed"
