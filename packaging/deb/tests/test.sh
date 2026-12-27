#!/usr/bin/env bash
# Build the .deb, then install/exercise/remove it. Installing needs root and
# modifies the system, so run it in a container or VM:
#   docker run --rm -v "$PWD":/src -w /src debian:stable packaging/deb/tests/test.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1" >&2; exit 1; }
check() { local d="$1"; shift; "$@" >/dev/null 2>&1 && pass "$d" || fail "$d"; }

deb="$("$here/../build.sh")"; echo "built $deb"

# Static checks
dpkg-deb -I "$deb" >/dev/null && pass "control metadata readable"
contents="$(dpkg-deb -c "$deb")"
grep -q ' ./usr/bin/wslc$' <<<"$contents" && pass "ships /usr/bin/wslc" || fail "missing wslc"
grep -q 'container -> wslc' <<<"$contents" && pass "ships container alias" || fail "missing alias"
unpacked="$(mktemp -d)"; trap 'rm -rf "$unpacked"' EXIT
dpkg-deb -x "$deb" "$unpacked"
helper="$unpacked/usr/bin/wslc-build-unfsd"
check "build helper has install.sh's unfs3 patches" grep -q '^patch_unfs3_source() {$' "$helper"
for f in "$helper" "$here"/../build.sh "$here"/../DEBIAN/postinst; do
  bash -n "$f" || fail "syntax $f"
done; pass "shell syntax"
if command -v shellcheck >/dev/null; then
  shellcheck -S warning "$helper" "$here"/../build.sh "$here"/../DEBIAN/postinst && pass shellcheck || fail shellcheck
fi
command -v lintian >/dev/null && { lintian --no-tag-display-limit "$deb" || true; }

[[ $EUID -eq 0 ]] || { echo "not root: skipping install tests"; exit 0; }

# Install (dpkg -i then resolve deps the way apt would)
export DEBIAN_FRONTEND=noninteractive
dpkg -i "$deb" >/dev/null 2>&1 || apt-get install -y -f >/dev/null
check "package installed" dpkg -s wslc-remote
check "wslc runs (_help)" wslc _help
want="wslc-remote $(sed -n 's/^version = "\(.*\)"/\1/p' "$here/../../../Cargo.toml" | head -n1)"
[[ "$(wslc _version)" == "$want" ]] && pass "reports its version" || fail "version (wanted $want)"
check "container alias runs" container _help

# Passthrough goes to $WSLC; use a fake wslc.exe to prove the wiring.
fake="$(mktemp -d)/wslc.exe"
printf '#!/bin/sh\necho "fake-wslc $*"\n' >"$fake"; chmod +x "$fake"
[[ "$(WSLC="$fake" wslc images -q)" == "fake-wslc images -q" ]] && pass "passthrough to real wslc" || fail "passthrough"
[[ "$(WSLC="$fake" container ps)" == "fake-wslc ps" ]] && pass "alias passthrough" || fail "alias passthrough"

# The helper builds the patched unfsd where wslc finds it, and a stock one on
# PATH is never picked up (it truncates files).
unfsd=/usr/local/bin/wslc-remote-unfsd
if [[ -e $unfsd ]]; then
  echo "skip: $unfsd already exists"
else
  install -D -m 0755 /dev/stdin "$unpacked/stock/unfsd" <<<$'#!/bin/sh\nexit 0'
  out="$(WSLC="$fake" PATH="$unpacked/stock:$PATH" wslc _check 2>&1 || true)"
  grep -q "'wslc-remote-unfsd' not found" <<<"$out" && pass "stock unfsd is not used" || fail "stock unfsd: $out"
  wslc-build-unfsd >"$unpacked/build.log" 2>&1 || { tail -n 40 "$unpacked/build.log"; fail "wslc-build-unfsd"; }
  out="$(WSLC="$fake" wslc _check 2>&1 || true)"
  grep -q "userspace NFS server: $unfsd" <<<"$out" && pass "wslc finds the unfsd that wslc-build-unfsd builds" || fail "built unfsd: $out"
  rm -f "$unfsd"
fi

# Remove / purge cleanly
apt-get remove -y wslc-remote >/dev/null
[[ ! -e /usr/bin/wslc && ! -e /usr/bin/container ]] && pass "remove deletes files" || fail "remove left files"
dpkg -P wslc-remote >/dev/null 2>&1; pass "purge"
echo "all tests passed"
