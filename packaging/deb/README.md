# Debian/Ubuntu package

Builds `wslc-remote_<version>_<arch>.deb` (amd64 or arm64, whichever it runs on), which
installs `/usr/bin/wslc`, the `/usr/bin/container` alias and `/usr/bin/wslc-remote-unfsd`.

```sh
packaging/deb/build.sh            # -> packaging/deb/dist/*.deb
sudo apt install ./packaging/deb/dist/wslc-remote_*.deb
```

It needs `cargo` with the musl target
(`rustup target add "$(uname -m)-unknown-linux-musl"`) and
`sudo apt install gcc musl-tools make flex bison pkg-config curl bzip2`.

`wslc-remote-unfsd` is UNFS3's `unfsd` with wslc-remote's patches, which `build-unfsd.sh` takes
from `install.sh`. Both binaries are static, so one package runs on any release. The distro's
`unfs3` package isn't used: a stock `unfsd` truncates existing files that a container opens to
append. The versions of UNFS3 and libtirpc are pinned in `build-unfsd.sh`; a fix in either needs a
new release of this package.

## Testing

```sh
packaging/deb/tests/test.sh                       # as non-root: build + static checks only
docker run --rm -v "$PWD":/src -w /src rust:bookworm \
  bash -c 'rustup target add "$(uname -m)-unknown-linux-musl" && apt-get update -qq && apt-get install -y -qq musl-tools flex bison python3 lintian shellcheck && packaging/deb/tests/test.sh'
```

`tests/nfs.py` checks over NFS that the server keeps existing files. As root, `test.sh` also
installs the package, runs `wslc`/`container` against a fake `wslc.exe`, and removes/purges it.
`cargo test` covers `wslc` itself.

## Releases

1. Set the version in `Cargo.toml` (and run `cargo check` to update `Cargo.lock`), and merge it.
2. Create a release on GitHub with a new tag `v<version>`, e.g. `v0.3.1`.

Publishing the release makes `.github/workflows/deb.yml` build and test
`wslc-remote_<version>_<arch>.deb` for amd64 and arm64, and attach them to it.
`.github/workflows/release.yml` attaches the plain binaries, as the tag is new. Pull requests build and
test the packages without publishing them. Only pushing a tag makes a release without `.deb`s:
GitHub doesn't start workflows for releases that a workflow creates.
