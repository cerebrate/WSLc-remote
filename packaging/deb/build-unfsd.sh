#!/usr/bin/env bash
# Build UNFS3's unfsd with wslc-remote's patches, as a static (musl) binary that
# runs on any distro release, for the package to ship.
# Usage: packaging/deb/build-unfsd.sh OUTDIR
#   writes OUTDIR/{unfsd,LICENSE.unfs3,COPYING.libtirpc}
# Needs: musl-gcc (musl-tools), make, flex, bison, pkg-config, curl, bzip2.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="$(mkdir -p "$1" && cd "$1" && pwd)"

UNFS3=0.11.0
UNFS3_SHA256=42ef63cd949b65a4ead30bee269703059a8c4269bef6aa1533215ad1c2a26d6f
TIRPC=1.3.7
TIRPC_SHA256=b47d3ac19d3549e54a05d0019a6c400674da716123858cfdb6d3bdd70a66c702

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
die() { echo "build-unfsd: $*" >&2; exit 1; }
quietly() { "$@" >"$work/log" 2>&1 || { tail -n 40 "$work/log" >&2; die "failed: $*"; }; }

fetch() { # fetch URL SHA256 DIR : download, verify and unpack into DIR
  curl -fsSL --retry 3 "$1" -o "$work/archive" || die "could not download $1"
  echo "$2  $work/archive" | sha256sum -c --quiet - || die "checksum mismatch: $1"
  mkdir "$3" && tar -xf "$work/archive" -C "$3" --strip-components 1
}
fetch "https://github.com/unfs3/unfs3/releases/download/unfs3-$UNFS3/unfs3-$UNFS3.tar.gz" "$UNFS3_SHA256" "$work/unfs3"
fetch "https://downloads.sourceforge.net/project/libtirpc/libtirpc/$TIRPC/libtirpc-$TIRPC.tar.bz2" "$TIRPC_SHA256" "$work/tirpc"

# The same patches as install.sh: use its function rather than keep a copy that
# could go stale.
patches="$(sed -n '/^patch_unfs3_source() {$/,/^}$/p' "$here/../../install.sh")"
[[ "$patches" == *$'\n}' ]] || die "no patch_unfs3_source in install.sh"
eval "$patches"
patch_unfs3_source "$work/unfs3" || die "could not apply wslc-remote's patches to UNFS3 $UNFS3"

# musl has no <sys/queue.h>, and musl-gcc doesn't see the kernel's headers. Give
# it just those of the system's, not glibc's.
inc="$work/include"; mkdir -p "$inc/sys"
multiarch="/usr/include/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || echo "$(uname -m)-linux-gnu")"
ln -s /usr/include/linux /usr/include/asm-generic "$multiarch/asm" "$inc/"
sed 's/^#include <sys\/cdefs.h>$//' "$multiarch/sys/queue.h" >"$inc/sys/queue.h"

export CC=musl-gcc
jobs="-j$(nproc)"
cd "$work/tirpc"
quietly ./configure --disable-gssapi --disable-shared --prefix="$work/prefix" CFLAGS="-O2 -idirafter $inc"
quietly make "$jobs" install
cd "$work/unfs3"
export PKG_CONFIG_PATH="$work/prefix/lib/pkgconfig"
quietly ./configure CFLAGS="-O2 -idirafter $inc -I$work/prefix/include/tirpc"
quietly make "$jobs" LDFLAGS="-static -s -L$work/prefix/lib -ltirpc -lpthread"

install -m 0755 unfsd "$out/unfsd"
install -m 0644 LICENSE "$out/LICENSE.unfs3"
# COPYING has Bull's notice only; most of the code has Sun's, in each file.
{ cat "$work/tirpc/COPYING"; echo; sed '/\*\//q' "$work/tirpc/src/clnt_vc.c"; } >"$out/COPYING.libtirpc"
