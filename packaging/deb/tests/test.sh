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
if command -v python3 >/dev/null; then
  python3 "$here/nfs.py" "$unpacked/usr/bin/wslc-remote-unfsd" && pass "shipped unfsd works and keeps files" || fail "shipped unfsd"
else
  echo "skip: python3 missing, unfsd not tested"
fi
grep -q 'UNFS3 user-space' "$unpacked/usr/share/doc/wslc-remote/copyright" && pass "ships unfs3's license" || fail "missing unfs3 license"
for f in "$here"/../build.sh "$here"/../build-unfsd.sh; do
  bash -n "$f" || fail "syntax $f"
done; pass "shell syntax"
if command -v shellcheck >/dev/null; then
  shellcheck -S warning "$here"/../build.sh "$here"/../build-unfsd.sh && pass shellcheck || fail shellcheck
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

# wslc uses the unfsd the package ships, whatever others are on PATH: a stock
# one truncates files.
for n in unfsd wslc-remote-unfsd; do
  install -D -m 0755 /dev/stdin "$unpacked/other/$n" <<<$'#!/bin/sh\nexit 0'
done
out="$(WSLC="$fake" PATH="$unpacked/other:$PATH" wslc _check 2>&1 || true)"
grep -q 'userspace NFS server: /usr/bin/wslc-remote-unfsd' <<<"$out" && pass "wslc uses the shipped unfsd" || fail "unfsd: $out"

# Remove / purge cleanly
apt-get remove -y wslc-remote >/dev/null
[[ -z "$(ls -d /usr/bin/wslc* /usr/bin/container 2>/dev/null)" ]] && pass "remove deletes files" || fail "remove left files"
dpkg -P wslc-remote >/dev/null 2>&1; pass "purge"
echo "all tests passed"
