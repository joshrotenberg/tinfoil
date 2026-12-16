# Tinfoil bundling spike

Tinfoil packages an assembled BEAM release as one executable for arm64 and x86-64 macOS and Linux, or for x86-64 Windows. Use your existing release tool to compile the application and include the Erlang runtime (ERTS). Run `tinfoil pack` on the matching platform, then distribute the resulting file through your usual release process. [Design and limits](SPEC.md)

## Quick start

Give `pack` a **release tarball** (`.tar.gz` or `.tgz`) or an **assembled release directory**. The release must include its startup script and ERTS for the machine that will run it. Install the matching `tinfoil` and `tinfoil-launcher` binaries side by side on a packaging machine for that platform. [Build the tools from source](#try-the-included-demo)

For example, a Mix release configured with `steps: [:assemble, :tar]` produces a tarball you can pass directly to the packer. For a CLI whose entry point is `Demo.CLI.main/1`, run

```sh
mkdir -p dist
tinfoil pack _build/prod/demo-0.1.0.tar.gz --entry Demo.CLI -o dist/demo
./dist/demo echo hello
```

For directory input, pass `_build/prod/rel/demo` in place of the tarball. The demo prints `arg=hello`. Use `tinfoil inspect dist/demo` to verify the payload digest and entry point. Copy `dist/demo` to a compatible machine. On first launch it extracts the runtime and application to a private cache.

For a Mix release, choose the launch option that fits the application.

| How your app runs | Option for `pack` |
| --- | --- |
| An Elixir CLI reads arguments and exits | `--entry Module` calls `Module.main/1` with the arguments. |
| An OTP app manages the VM’s lifetime | `--application APP` starts the app and its dependencies and waits for VM shutdown. Omitting launch options selects the OTP app with the release name. |
| A service boots the full release | `--service mix` invokes the release’s foreground startup script. |

For a Relx release, use `--service relx` to boot via its extended foreground launcher. [Service examples](#wrap-a-long-running-service)

For native dependencies, `tinfoil native inspect RELEASE_DIR` lists planned copies and edits for an unpacked release. Pass `--allow DIR` to `pack` for each external library directory you approve. For example, a macOS release using Homebrew OpenSSL 4 may need `--allow "$(brew --prefix openssl@4)"`. Packaging uses the Xcode command line tools on macOS and `patchelf` for ELF relocation on Linux. [Native dependency handling](#inspect-and-repair-native-dependencies)

### Try a prebuilt tool pair

Download the archive for your target and `checksums-sha256.txt` from the [v0.1.0-rc.1 prerelease](https://github.com/joshrotenberg/tinfoil-spike/releases/tag/v0.1.0-rc.1). Keep the CLI and launcher from the same archive together. In CI, pin the prerelease tag and the expected SHA-256 for the archive you download.

On Apple Silicon, you can verify and unpack the pair with the following commands.

```sh
set -e
tinfoil_dir=$(mktemp -d)
tag=v0.1.0-rc.1
archive="tinfoil-${tag#v}-aarch64-apple-darwin.tar.gz"
base="https://github.com/joshrotenberg/tinfoil-spike/releases/download/$tag"
curl -fsSL "$base/$archive" -o "$tinfoil_dir/$archive"
curl -fsSL "$base/checksums-sha256.txt" -o "$tinfoil_dir/checksums-sha256.txt"
(
  cd "$tinfoil_dir"
  awk -v archive="$archive" '$2 == archive { print }' checksums-sha256.txt |
    shasum -a 256 --check
  tar -xzf "$archive"
)
export PATH="$tinfoil_dir:$PATH"
tinfoil --version
```

Choose the tools for the **release you are packaging**. Windows archives contain `tinfoil.exe` and `tinfoil-launcher.exe`. The prebuilt Linux tools package musl releases on Alpine. For glibc releases, build the pair from source on a glibc host.

| Release target | Archive suffix |
| --- | --- |
| macOS arm64 | `aarch64-apple-darwin.tar.gz` |
| macOS x86-64 | `x86_64-apple-darwin.tar.gz` |
| Linux musl arm64 | `aarch64-unknown-linux-musl.tar.gz` |
| Linux musl x86-64 | `x86_64-unknown-linux-musl.tar.gz` |
| Windows x86-64 | `x86_64-pc-windows-msvc.tar.gz` |

### Try the included demo

From this repository, build the Rust tools and use Mix to prepare the example release. Use Rust (edition 2024), Elixir 1.20 and OTP 29, with the Xcode command line tools on macOS or `build-essential`, `binutils` and `patchelf` on Ubuntu 24.04.

```sh
cargo build --release --locked --workspace
export PATH="$PWD/target/release:$PATH"
cd examples/demo
MIX_ENV=prod mix release --overwrite
mkdir -p dist
tinfoil pack _build/prod/rel/demo --entry Demo.CLI -o dist/demo
./dist/demo echo hello
```

## Wrap a long-running service

Select the foreground launcher that matches the tool that assembled your release. The Relx example allows the Homebrew OpenSSL installation used by the macOS HTTPS fixture.

```sh
mkdir -p dist
tinfoil pack --service mix _build/prod/rel/my_app -o dist/my_app
tinfoil pack --service relx _build/prod/rel/my_server \
  --allow "$(brew --prefix openssl@4)" -o dist/my_server
```

The bundle runs Mix's `start` or Relx's `foreground`. Enable `extended_start_script` in Relx and use a production release with copied files. Pass runtime settings through the environment and run the executable in the foreground under your service manager. Relx retains its node naming and distribution settings. For several instances of one bundle, point `RELX_OUT_FILE_PATH` at a separate writable directory per instance if Relx renders config templates.

Run `./scripts/service.sh` with Mix, Rebar3 and OTP linked to Homebrew OpenSSL 4 to assemble and test both examples. The Erlang example serves HTTPS on loopback with a temporary test certificate. The test blocks access to Homebrew at runtime, verifies the certificate and response, and checks that the loaded OpenSSL library and legacy provider came from the bundle.

[macOS CI](.github/workflows/macos-portability.yml) assembles the service bundles in its build job and runs the same probes from the downloaded artifacts in a fresh runtime job.

For OpenSSL, native repair appends to Mix's `env.sh` or inserts exports after the root directory is set in the stock extended Relx launchers. It checks the launcher layout before editing. The `--allow` option is needed for `pack` when it copies OpenSSL from that installation.

## Mix project convenience

From a project root containing `mix.exs`, `tinfoil build` combines Mix release assembly and packaging in one command.

```sh
tinfoil build
./dist/my_app
```

The Mix adapter sets `MIX_ENV=prod`, fetches production dependencies, asks Mix to assemble a fresh release in a temporary directory and passes it to the same packer to produce `dist/<release>`. An existing lockfile must be current. Mix may create one on first use. `--no-deps-get` skips fetching. The project keeps its usual Mix build cache. The command runs project code during compilation, so build only trusted projects.

Mix chooses the release using the project's default. Use `--release NAME` when several are defined without a default. For startup, explicit flags take precedence. Otherwise the Mix adapter checks these in order.

1. An Elixir escript's configured `main_module`. It starts the configured app first, unless `app: nil` is set.
2. An OTP application with a startup callback in the project or its included umbrella children. It must own VM shutdown.
3. A single Elixir module exporting `main/1` in the project's own compiled code.

If several entries match, the build asks you to choose. Dependencies are excluded from automatic selection. A library with no runnable entry needs a CLI module or startup callback.

```sh
tinfoil build --release api --application my_api
tinfoil build --entry MyApp.CLI -o dist/my-tool
tinfoil build --allow /absolute/path/to/vendor/lib
```

The Mix convenience command creates the output directory when needed. Both commands accept an existing Tinfoil bundle as the output of a rebuild and refuse to overwrite unrelated files.

## Try the real hexpm-mcp server

Build the test server from a local clone of [hexpm-mcp](https://github.com/joshrotenberg/hexpm-mcp) with tag `v0.3.10` available. The last command below makes a live read-only request to Hex.

```sh
./scripts/hexpm.sh "$HOME/Code/github.com/joshrotenberg/hexpm-mcp"
./dist/hexpm_mcp --version
./scripts/check_hexpm.py ./dist/hexpm_mcp --transport stdio
mcp-repl -e 'call info {"name":"tinfoil"}' -- "$PWD/dist/hexpm_mcp" --transport stdio
```

[The fixture](scripts/hexpm.sh) verifies the tag and asks Mix to produce `hexpm_mcp-0.3.10.tar.gz` from the tagged application. It passes that tarball directly to `tinfoil pack` to produce `dist/hexpm_mcp`. The executable starts the upstream OTP app, which takes `--transport stdio` when used as an MCP subprocess. A separate test release adds [an Elixir entry module](examples/hexpm/entry.ex) to exercise standalone stdio defaults and installer behavior.

The test uses Python 3 and OTP 29. On macOS, the fixture passes the Homebrew OpenSSL 4 prefix to `pack --allow` so the bundle includes the library and its provider. On Ubuntu the application uses the system OpenSSL 3 library. Use `HEXPM_LIVE=1` to include the live lookup and inspect loaded libraries. Installer checks use `init --dry-run`.

## Inspect and repair native dependencies

[The native crate](crates/native/src/lib.rs) runs inside `build` and `pack` on both platforms. It examines the assembled release, including ERTS, executables and NIFs. It stages a copy if a file needs editing. A launcher must link only to system libraries because it starts before the payload is available.

Run the two [NIF fixtures](scripts/native.sh) with Hex and the build tools listed under [Try the included demo](#try-the-included-demo) installed. The first run fetches locked dependencies. The script leaves both the original releases and the bundled executables available for inspection.

```sh
./scripts/native.sh
./dist/exqlite_demo    # exqlite rows=2 sum=42
./dist/rustler_demo    # rustler=42
tool=./target/release/tinfoil
rel=examples/rustler/_build/prod/rel/rustler_demo
libs=examples/rustler/_build/external
"$tool" native inspect "$rel"
"$tool" pack "$rel" --allow "$libs" --entry RustlerDemo.CLI -o dist/rustler_demo
```

`native inspect` prints the source paths, copies and edits without executing the release. Review them before passing one or more `--allow` directories. For `pack` and `native repair`, only external files under those canonical paths can be copied. `build` also recognizes three specific files from the active Apple Silicon Homebrew OpenSSL installation when OTP’s crypto NIF imports that library. It reports automatic inclusion of libcrypto, its matching legacy provider and license. Other libraries and custom prefixes still need `--allow`. To study a repaired release separately, use a new destination with the original release name.

```sh
stage=$(mktemp -d)
"$tool" native repair "$rel" --allow "$libs" -o "$stage/rustler_demo"
"$tool" native verify "$stage/rustler_demo"
```

`native verify` rescans an unpacked tree for remaining repairs and checks any bundled Homebrew OpenSSL runtime files. `tinfoil inspect <executable>` checks the bundle digest and displays metadata. Neither command exercises application code. See [native dependency results](SPEC.md#native-dependency-results) for the runtime tests and macOS restrictions.

## Linux portability

[Linux CI](.github/workflows/linux-portability.yml) builds all three executables on x86-64 Ubuntu 24.04. A second job downloads only the binaries and probes, then runs them as an unprivileged user in a fresh Ubuntu 24.04 container. It has no Erlang, Elixir, Rust or Tinfoil installation. Python drives the test. A live Hex request checks TLS and the process’s loaded libraries.

When built for glibc, Linux bundles use the host’s standard shared libraries, including OpenSSL 3 for the Hex server. A compatible runtime also needs the usual Unix shell utilities and CA certificates for HTTPS. The cache defaults to `$XDG_CACHE_HOME/tinfoil-spike` or `~/.cache/tinfoil-spike`. Set `TINFOIL_CACHE_DIR` to choose a different location on an executable filesystem.

To package an Alpine release for the same architecture on either a musl or glibc host, build the Rust binaries for musl with a static C runtime and run `pack` in Alpine. Pass `--allow /lib --allow /usr/lib` to approve copying the loader and its dependencies. The launcher resolves the bundled musl interpreter in the private cache before starting ERTS.

Use `tinfoil pack RELEASE --strip-debug -o FILE` or `tinfoil build --strip-debug` to reduce Linux bundle size. This runs GNU `strip --strip-debug` on the staged `erts-*/bin/beam.smp` before compression. It skips runtimes that already lack debug sections. The original release, application code and NIFs retain their debug information. Install binutils on the packaging machine to use this option. Omit the flag if you need native source locations when debugging the bundled VM.

For private libraries, give each importing binary a RUNPATH to its direct dependencies at build time and pass the corresponding `--allow` directories. Tinfoil uses `patchelf` on a staged copy to replace build paths with paths relative to the importing file. [ELF details and limitations](SPEC.md#linux)

## Windows CLI releases

Use an ERTS-inclusive Windows x86-64 Mix tarball. Install `tinfoil.exe` and `tinfoil-launcher.exe` side by side, then run `tinfoil pack RELEASE.tar.gz -o program.exe`. The launcher starts the bundled Erlang executable directly, passes through arguments and standard streams, and keeps the VM in a Windows job object. The cache defaults to `%LOCALAPPDATA%\tinfoil`.

## Check the minimum macOS version

`native inspect` and `native verify` report the highest declared macOS deployment target and every file setting it. `pack` also checks the stock launcher and prints the result to stderr. Use the version of macOS you intend to support as a compatibility check.

```sh
tool=./target/release/tinfoil
rel=examples/exqlite/_build/prod/rel/exqlite_demo
"$tool" native inspect "$rel"
"$tool" pack "$rel" --entry ExqliteDemo.CLI --min-macos "$(sw_vers -productVersion)" -o dist/exqlite_demo
```

For example, `--min-macos 15.0` rejects a NIF built for 27.2. The check also fails if an image has no deployment target. Without the flag, Tinfoil reports missing declarations alongside the highest known version. This option cannot lower the requirement of precompiled code. See [how the minimum is calculated](SPEC.md#macos-deployment-targets).

## Test without Homebrew access

[The two-job workflow](.github/workflows/macos-portability.yml) builds the three CLI applications and both service fixtures on a macOS 26 arm64 runner and checks the deployment targets against 26.0. The second job downloads the signed binaries and runtime probes in a tar archive. It has no source checkout or build step. The local equivalent after building the fixtures and server is

```sh
./scripts/portable.sh dist
```

[The runtime probe](scripts/portable.sh) first proves that a readable Homebrew executable becomes unreadable under the sandbox. Each application starts with a fresh home and cache, a system-only PATH and reads denied under `/opt/homebrew` and `/usr/local`. The probe checks code signatures, runs both NIFs and makes a live HTTPS request to Hex. The Python observer checks the server's library mappings from outside the sandbox. A network outage fails the live test.

The runner still has development tools installed. This tests dependency isolation on an ordinary GitHub-hosted Mac. It does not exercise Gatekeeper, notarization or a pristine OS install. The probe fails if the deprecated `sandbox-exec` utility is unavailable or its denial check stops working.

## Local results on 9 December 2026

On macOS 27.2.1 arm64, Rust 1.100.1, Elixir 1.20.5 and OTP 29 the demo was about 6.7 MB. The [smoke test](scripts/smoke.sh) checks arguments, exit status, piped input, concurrent cold starts, warm cache reuse and damaged bundles. A warm start still launches a new BEAM VM.

The spike reads whole bundles into memory and assumes a trusted private cache. If the runtime reports a damaged cache entry, move the named digest directory aside and retry. See [the limits and next tests](SPEC.md#work-after-the-spike).

## Verification

Run the last command in the clean runtime environment on Linux or on a Mac with Homebrew installed.

```sh
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --locked -- -D warnings
mix format --check-formatted crates/cli/src/build/assemble.exs examples/hexpm/entry.ex
(cd examples/demo && mix format --check-formatted mix.exs 'lib/**/*.ex')
./scripts/smoke.sh
./scripts/build.sh
./scripts/native.sh
HEXPM_LIVE=1 ./scripts/hexpm.sh "$HOME/Code/github.com/joshrotenberg/hexpm-mcp"
./scripts/portable.sh dist
```
