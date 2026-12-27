#!/usr/bin/env bash
# Build wslc-remote_<version>_<arch>.deb into packaging/deb/dist/, for this
# machine's architecture. Needs dpkg-deb, and cargo with the musl target.
# Usage: packaging/deb/build.sh [version]     (default: <Cargo.toml version>+git<commit date>.<sha>)
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"

if [[ -n "${1:-}" ]]; then
  version="$1"
else
  # The commit's date, so that every architecture of a release gets the same version.
  snapshot="$(TZ=UTC git -C "$repo" log -1 --date=format-local:%Y%m%d --format=%cd.%h 2>/dev/null || true)"
  version="$(sed -n 's/^version = "\(.*\)"/\1/p' "$repo/Cargo.toml" | head -n1)+git${snapshot:-$(date -u +%Y%m%d).local}"
fi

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

# wslc-build-unfsd applies the same unfs3 patches as install.sh: take the
# function from there rather than keep a copy that could go stale.
sed -n '/^patch_unfs3_source() {$/,/^}$/p' "$repo/install.sh" >"$stage/patch"
[[ "$(tail -n1 "$stage/patch")" == "}" ]] || { echo "no patch_unfs3_source in install.sh" >&2; exit 1; }
sed -e "/^@PATCH_UNFS3_SOURCE@\$/{r $stage/patch" -e 'd}' "$here/files/wslc-build-unfsd.in" \
  >"$stage/usr/bin/wslc-build-unfsd"
chmod 0755 "$stage/usr/bin/wslc-build-unfsd"
rm "$stage/patch"

install -m 0644 "$repo/README.md" "$stage/usr/share/doc/wslc-remote/README.md"
install -m 0644 "$repo/LICENSE" "$stage/usr/share/doc/wslc-remote/copyright"
printf 'wslc-remote (%s) unstable; urgency=low\n\n  * Snapshot build.\n\n -- wslc-remote maintainers <noreply@example.invalid>  %s\n' \
  "$version" "$(date -uR)" | gzip -9n >"$stage/usr/share/doc/wslc-remote/changelog.gz"
sed -e "s/@VERSION@/$version/" -e "s/@ARCH@/$arch/" "$here/DEBIAN/control.in" >"$stage/DEBIAN/control"
install -m 0755 "$here/DEBIAN/postinst" "$stage/DEBIAN/postinst"

mkdir -p "$here/dist"
out="$here/dist/wslc-remote_${version}_${arch}.deb"
dpkg-deb --root-owner-group --build "$stage" "$out" >/dev/null
echo "$out"
