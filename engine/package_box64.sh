#!/bin/sh
# Packs bin/box64, x86_64 guest libs (lib/box64-x86_64-linux-gnu/), default
# etc/box64.box64rc, compatibility symlinks, and copyright notices into a
# deterministic runtime.sqfs with zero duplicate ARM64 Runtime 1 libraries.
set -eu

out=$1
root=/tmp/runtime-root
stage=/tmp/payload
mkdir -p \
    "$root/bin" \
    "$root/usr/bin" \
    "$root/lib/box64-x86_64-linux-gnu" \
    "$root/usr/lib" \
    "$root/etc" \
    "$root/usr/share/doc/box64" \
    "$root/usr/share/doc/runtime-box64" \
    "$stage"

tar -xzf /in/payload.tar.gz -C "$stage"

install -m 0755 "$stage/bin/box64" "$root/bin/box64"
ln -s bin/box64 "$root/box64"
ln -s ../../bin/box64 "$root/usr/bin/box64"

cp -a "$stage/lib/box64-x86_64-linux-gnu/." "$root/lib/box64-x86_64-linux-gnu/"
ln -s ../../lib/box64-x86_64-linux-gnu "$root/usr/lib/box64-x86_64-linux-gnu"

install -m 0644 "$stage/etc/box64.box64rc" "$root/etc/box64.box64rc"

install -m 0644 "$stage/doc/box64.copyright" "$root/usr/share/doc/box64/copyright"
for notice in /in/notices/*; do
    [ -f "$notice" ] || continue
    pkg=${notice##*/}
    mkdir -p "$root/usr/share/doc/$pkg"
    install -m 0644 "$notice" "$root/usr/share/doc/$pkg/copyright"
done

# Assert zero forbidden ARM64 system libraries anywhere outside the x86_64 guest lib dir.
forbidden=$(find "$root" \
    -path "$root/lib/box64-x86_64-linux-gnu" -prune -o \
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
if [ -n "$forbidden" ]; then
    echo "ERROR: forbidden system libraries present in runtime.sqfs:" >&2
    echo "$forbidden" >&2
    exit 1
fi

# Assert every file under lib/box64-x86_64-linux-gnu/ is an x86-64 guest ELF
# and never includes libc6/Mesa/ALSA/SDL2.
guest_count=0
for f in "$root/lib/box64-x86_64-linux-gnu"/*; do
    [ -e "$f" ] || continue
    base=${f##*/}
    case "$base" in
    libc.so*|ld-linux*|libEGL*|libGLES*|libGLX*|libOpenGL*|libGLdispatch*|libglvnd*|libgbm*|libdrm*|libgallium*|libglapi*|libLLVM*|libasound*|libSDL*)
        echo "ERROR: forbidden library inside lib/box64-x86_64-linux-gnu/: $base" >&2
        exit 1
        ;;
    esac
    if [ -f "$f" ] && [ ! -L "$f" ]; then
        readelf -h "$f" | grep -q 'Machine:.*Advanced Micro Devices X86-64' || {
            echo "ERROR: non-x86_64 file in lib/box64-x86_64-linux-gnu/: $base" >&2
            exit 1
        }
        guest_count=$((guest_count + 1))
    fi
done
[ "$guest_count" -ge 10 ] || { echo "ERROR: expected bundled x86_64 guest libs, found $guest_count" >&2; exit 1; }

# Assert bin/box64 is the ONLY AArch64 ELF binary in runtime.sqfs.
aarch64_elfs=$(find "$root" -type f -exec sh -c '
    for p do
        if readelf -h "$p" 2>/dev/null | grep -q "Machine:.*AArch64"; then
            printf "%s\n" "$p"
        fi
    done
' sh {} +)
if [ "$aarch64_elfs" != "$root/bin/box64" ]; then
    echo "ERROR: unexpected AArch64 ELF files in runtime.sqfs:" >&2
    echo "$aarch64_elfs" >&2
    exit 1
fi

abs_links=$(find "$root" -type l -lname '/*')
[ -z "$abs_links" ] || { echo "ERROR: absolute symlinks in runtime.sqfs: $abs_links" >&2; exit 1; }

if readelf -dW "$root/bin/box64" | grep -qE '\((RPATH|RUNPATH)\)'; then
    echo "ERROR: unexpected RPATH/RUNPATH in bin/box64:" >&2
    readelf -dW "$root/bin/box64" | grep -E '\((RPATH|RUNPATH)\)' >&2
    exit 1
fi

epoch=$SOURCE_DATE_EPOCH
find "$root" -exec touch -h -d "@$epoch" {} +
unset SOURCE_DATE_EPOCH
mkdir -p "$(dirname "/out/$out")"
mksquashfs "$root" "/out/$out" -comp zstd -noappend -no-xattrs -all-root \
    -all-time "$epoch" -mkfs-time "$epoch" -no-progress -quiet
