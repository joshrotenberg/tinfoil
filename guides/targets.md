# Targets and runners

Tinfoil uses abstract target atoms (`:darwin_arm64`, `:linux_x86_64`,
and so on). Each one names a GitHub runner, a way to get Erlang and
Elixir on it, a triple for the archive name, and an archive format.

The Tinfoil packer does not cross-compile. It packs the release that
the build machine assembled, with that machine's Erlang runtime and
native libraries, so every target builds on a matching runner.

## Supported targets

| Target            | Triple                       | GitHub runner      | Toolchain    | Archive   |
| ----------------- | ---------------------------- | ------------------ | ------------ | --------- |
| `:darwin_arm64`   | `aarch64-apple-darwin`       | `macos-15`         | `setup_beam` | `.tar.gz` |
| `:darwin_x86_64`  | `x86_64-apple-darwin`        | `macos-15-intel`   | `setup_beam` | `.tar.gz` |
| `:linux_x86_64`   | `x86_64-unknown-linux-musl`  | `ubuntu-24.04`     | `alpine`     | `.tar.gz` |
| `:linux_arm64`    | `aarch64-unknown-linux-musl` | `ubuntu-24.04-arm` | `alpine`     | `.tar.gz` |
| `:windows_x86_64` | `x86_64-pc-windows-msvc`     | `windows-2025`     | `setup_beam` | `.zip`    |

Triples follow the standard Rust-style convention since that is
what users expect to see in release asset names.

Toolchains:

- `setup_beam`: `erlef/setup-beam` installs the configured Erlang
  and Elixir on the runner. On macOS these come from
  `erlef/otp_builds`, which links OpenSSL statically.
- `alpine`: the build runs inside the official Elixir Alpine image
  (`ci: [alpine_image: ...]` overrides it). The release carries musl,
  so one archive per architecture runs on any Linux distribution. The
  packer bundles the native libraries the release needs from `/lib`
  and `/usr/lib` and strips debug symbols.

> **`ubuntu-24.04-arm` is free for public repositories.** Private
> repositories need a paid plan for arm64 runners. Drop
> `:linux_arm64` from `:targets` if you cannot use one.

> **`:darwin_x86_64` uses `macos-15-intel`**, GitHub's last Intel
> runner label, available until August 2027. After that date, native
> x86_64 macOS runners will no longer exist on GitHub Actions. By
> then the Intel Mac install base will be small enough that dropping
> the target is likely the right call.

## How a target is built

`mix tinfoil.build --target darwin_arm64`:

1. runs `mix release` for the project's first release (or the app
   name when there is no `:releases` block),
2. downloads the pinned Tinfoil packer for the machine if it is not
   in `_build/` yet, checking its SHA-256,
3. runs `tinfoil pack` on `_build/<env>/rel/<release>` with the
   `:start` and packer options from the `:tinfoil` config,
4. archives the executable as
   `my_cli-0.1.0-aarch64-apple-darwin.tar.gz` and writes a SHA-256
   sidecar.

Your release needs no extra steps: tinfoil packs what
`mix release` produces.

## How the executable starts

Set `:start` in the `:tinfoil` config:

| `:start`                   | At startup                                                     |
| -------------------------- | -------------------------------------------------------------- |
| `[entry: MyCli.CLI]`       | Calls `MyCli.CLI.main/1` with the user's arguments.             |
| `[application: :my_app]`   | Starts the app and its dependencies, then waits for VM shutdown. |
| `[service: :mix]`          | Runs `bin/<release> start` in the foreground.                   |

Without `:start`, the packer starts the application when the app and
release share a name. A CLI that needs its own installed path can
read `TINFOIL_BIN_PATH`.

The first launch unpacks the release into a per-user cache; later
launches reuse it. See the [packer README](https://github.com/joshrotenberg/tinfoil/blob/main/packer/README.md) for
the cache, native library and inspection details.

## Previewing the plan

`mix tinfoil.plan` prints the resolved target map read-only:

```
$ mix tinfoil.plan
tinfoil plan for my_cli 0.1.0

  target         toolchain   runner        archive
  -------------  ----------  ------------  ---------------------------------------------
  darwin_arm64   setup_beam  macos-15      my_cli-0.1.0-aarch64-apple-darwin.tar.gz
  linux_x86_64   alpine      ubuntu-24.04  my_cli-0.1.0-x86_64-unknown-linux-musl.tar.gz

  format:    tar_gz (sha256)
  github:    owner/my_cli (draft: false)
  homebrew:  disabled
  installer: ~/.local/bin
```

For CI consumption, `--format matrix` emits a compact GitHub
Actions matrix fragment:

```yaml
- id: plan
  run: echo "matrix=$(mix tinfoil.plan --format matrix)" >> "$GITHUB_OUTPUT"

build:
  needs: plan
  strategy:
    matrix: ${{ fromJson(needs.plan.outputs.matrix) }}
```

## Collapsing the matrix

By default every target is its own CI job. Set
`single_runner_per_os: true` to put targets that share a runner and a
toolchain into one job that builds them in turn. Every built-in
target has its own runner, so this only changes anything when
`:extra_targets` adds a target on a runner that a built-in target
already uses.

## NIFs

Because every target builds natively, NIFs (Rustler crates,
`elixir_make` C extensions, `c_src/` sources) compile the same way
they do on a developer machine. They can still link libraries from
the build machine that a user's machine lacks. `mix tinfoil.plan`
lists deps that look like NIFs so you know where to look.

The packer bundles and relocates the libraries it is allowed to
(`:allow`) and reports anything it could not resolve. Check a packed
executable with `tinfoil native inspect`, and run it once on a clean
machine.
