#!/bin/sh
# Compiles upstream Box64 0.4.4 for ARM64 inside the Debian forky
# (20261208T000000Z) sysroot with ARM64 DynaRec enabled and Gizlet
# relocatable runtime prefix support.
set -eu

out=$1
mkdir -p /tmp/box64 /tmp/build /tmp/stage/bin /tmp/stage/lib/box64-x86_64-linux-gnu /tmp/stage/etc /tmp/stage/doc

tar -xzf /in/box64.tar.gz -C /tmp/box64 --strip-components=1
patch -d /tmp/box64 -p1 < /in/box64-gizlet.patch

cpus=$(nproc 2>/dev/null || echo 4)
cmake -S /tmp/box64 -B /tmp/build -G Ninja \
    -DARM64=1 \
    -DARM_DYNAREC=ON \
    -DCMAKE_BUILD_TYPE=RelWithDebInfo \
    -DNOGIT=1 \
    -DBOX64_KDE_PROFILE_PLUGIN=OFF \
    -DCMAKE_C_FLAGS='-ffile-prefix-map=/tmp/box64/=box64/ -ffile-prefix-map=/tmp/build/=build/' > /tmp/cmake.log 2>&1 || {
    tail -n 120 /tmp/cmake.log >&2
    exit 1
}

cmake --build /tmp/build --target box64 --parallel "$cpus" > /tmp/build.log 2>&1 || {
    tail -n 120 /tmp/build.log >&2
    exit 1
}

[ -f /tmp/build/box64 ] || { echo "compiled box64 binary missing in /tmp/build" >&2; ls -la /tmp/build >&2; exit 1; }

strip --strip-unneeded -o /tmp/stage/bin/box64 /tmp/build/box64
chmod 0755 /tmp/stage/bin/box64

readelf -h /tmp/stage/bin/box64 | grep -q 'Machine:.*AArch64'
echo "Box64 DT_NEEDED:"
dynamic=$(readelf -dW /tmp/stage/bin/box64)
printf '%s\n' "$dynamic" | grep '(NEEDED)' || true
needed=$(printf '%s\n' "$dynamic" | sed -n 's/.*(NEEDED).*\[\(.*\)\]/\1/p' | sort)
for dep in $needed; do
    case "$dep" in
    libc.so.6|libm.so.6|libdl.so.2|librt.so.1|libpthread.so.0|libresolv.so.2|libutil.so.1) ;;
    *) echo "ERROR: unexpected DT_NEEDED $dep in box64" >&2; exit 1 ;;
    esac
done

# Stage permissive-licensed upstream x86_64 guest libraries (preserving relative
# symlinks). GPL-licensed GCC runtime guest libraries (libstdc++.so.6 and
# libgcc_s.so.1) are sourced from pinned Debian forky amd64 packages in
# package_box64.sh so exact matching GCC corresponding source ships in -source.tar.
for lib in \
    libcrypto.so.1.0.0 \
    libcrypto.so.1.1 \
    libmbedcrypto.so.3 \
    libmbedcrypto.so.7 \
    libmbedtls.so.12 \
    libmbedtls.so.14 \
    libmbedx509.so.0 \
    libmbedx509.so.1 \
    libpng12.so.0 \
    libssl.so.1.0.0 \
    libssl.so.1.1 \
    libunwind.so.8; do
    cp -a "/tmp/box64/x64lib/$lib" /tmp/stage/lib/box64-x86_64-linux-gnu/
done
find /tmp/stage/lib/box64-x86_64-linux-gnu -type f -exec chmod 0755 {} +

# Build default etc/box64.box64rc: Gizlet RK3326/Panfrost defaults + upstream per-app profiles.
{
    cat /in/box64.box64rc.gizlet
    echo
    cat /tmp/box64/system/box64.box64rc
} > /tmp/stage/etc/box64.box64rc
chmod 0644 /tmp/stage/etc/box64.box64rc

install -m 0644 /tmp/box64/LICENSE /tmp/stage/doc/box64.copyright

mkdir -p "$(dirname "/out/$out")"
tar --sort=name --owner=0 --group=0 --numeric-owner \
    --mtime="@$SOURCE_DATE_EPOCH" -I 'gzip -n' \
    -cf "/out/$out" -C /tmp/stage .
