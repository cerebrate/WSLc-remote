# Debian/Ubuntu package

Builds `wslc-remote_<version>_<arch>.deb` (amd64 or arm64, whichever it runs on), which installs `/usr/bin/wslc`, the
`/usr/bin/container` alias and `/usr/bin/wslc-build-unfsd`.

```sh
packaging/deb/build.sh            # -> packaging/deb/dist/*.deb
sudo apt install ./packaging/deb/dist/wslc-remote_*.deb
```

It needs `cargo` with the musl target
(`rustup target add "$(uname -m)-unknown-linux-musl"`) and a C compiler to link with.

`wslc` needs UNFS3's `unfsd` with wslc-remote's patches. `sudo wslc-build-unfsd` builds it
into `/usr/local/bin/wslc-remote-unfsd`; `build.sh` copies the patches from `install.sh`.
The distro's `unfs3` package isn't used: a stock `unfsd` truncates existing files that a
container opens to append.

## Testing

```sh
packaging/deb/tests/test.sh                       # as non-root: build + static checks only
docker run --rm -v "$PWD":/src -w /src rust:bookworm \
  bash -c 'rustup target add "$(uname -m)-unknown-linux-musl" && apt-get update -qq && apt-get install -y -qq lintian shellcheck && packaging/deb/tests/test.sh'
```

As root it also installs the package, runs `wslc`/`container` against a fake
`wslc.exe`, builds the patched `unfsd` with
`wslc-build-unfsd`, and removes/purges the package. `cargo test` covers `wslc` itself.

## Releases

`.github/workflows/deb.yml` runs the tests on every pull request. On a push to `main` (a merged
PR) it also builds `wslc-remote_<version>+git<date>.<sha>_<arch>.deb` for amd64 and arm64 and
publishes them as a GitHub release. The base version is the one in `Cargo.toml`.
