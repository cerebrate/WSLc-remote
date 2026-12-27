#!/usr/bin/env bash
# Build wslc-remote_<version>_<arch>.deb into packaging/deb/dist/, for this
# machine's architecture. Needs dpkg-deb, cargo with the musl target, and what
# build-unfsd.sh needs.
# Usage: packaging/deb/build.sh [version]     (default: the one in Cargo.toml)
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"

version="${1:-$(sed -n 's/^version = "\(.*\)"/\1/p' "$repo/Cargo.toml" | head -n1)}"

arch="$(dpkg --print-architecture)"
case "$arch" in
  amd64) target=x86_64-unknown-linux-musl ;;
  arm64) target=aarch64-unknown-linux-musl ;;
  *) echo "unsupported architecture: $arch (amd64 and arm64 only)" >&2; exit 1 ;;
esac

# Static (musl), so one binary runs on any release and in the --wslg relay container.
cargo build --manifest-path "$repo/Cargo.toml" --target-dir "$repo/target" \
  --release --locked --quiet --target "$target" >&2

stage="$(mktemp -d)"; trap 'rm -rf "$stage"' EXIT
install -d "$stage/DEBIAN" "$stage/usr/bin" "$stage/usr/share/doc/wslc-remote"
install -m 0755 "$repo/target/$target/release/wslc" "$stage/usr/bin/wslc"
ln -s wslc "$stage/usr/bin/container"

# The patched NFS server, next to wslc, where wslc looks for it first.
"$here/build-unfsd.sh" "$stage/unfsd" >&2
install -m 0755 "$stage/unfsd/unfsd" "$stage/usr/bin/wslc-remote-unfsd"

install -m 0644 "$repo/README.md" "$stage/usr/share/doc/wslc-remote/README.md"
{
  cat "$repo/LICENSE"
  printf '\n\n/usr/bin/wslc-remote-unfsd is UNFS3 (https://github.com/unfs3/unfs3), with the\npatches in wslc-remote'"'"'s install.sh:\n\n'
  cat "$stage/unfsd/LICENSE.unfs3"
  printf '\n\nIt is statically linked with libtirpc (https://sourceforge.net/projects/libtirpc/):\n\n'
  cat "$stage/unfsd/COPYING.libtirpc"
  printf '\n\nBoth programs are statically linked with musl (https://musl.libc.org/), under the\nMIT license, Copyright (c) 2005-2020 Rich Felker, et al.\n'
} >"$stage/usr/share/doc/wslc-remote/copyright"
chmod 0644 "$stage/usr/share/doc/wslc-remote/copyright"
rm -r "$stage/unfsd"
printf 'wslc-remote (%s) unstable; urgency=low\n\n  * See https://github.com/cerebrate/WSLc-remote/releases\n\n -- wslc-remote maintainers <noreply@example.invalid>  %s\n' \
  "$version" "$(date -uR)" | gzip -9n >"$stage/usr/share/doc/wslc-remote/changelog.gz"
sed -e "s/@VERSION@/$version/" -e "s/@ARCH@/$arch/" "$here/DEBIAN/control.in" >"$stage/DEBIAN/control"

mkdir -p "$here/dist"
out="$here/dist/wslc-remote_${version}_${arch}.deb"
dpkg-deb --root-owner-group --build "$stage" "$out" >/dev/null
echo "$out"
