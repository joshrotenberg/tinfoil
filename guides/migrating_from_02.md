# Migrating from Tinfoil 0.2

Tinfoil 0.3 packs an ordinary Mix release with the prebuilt Rust packer.
Make the following edits in your project and regenerate its release
workflow.

## Update the dependency and release

Change your Tinfoil dependency in `mix.exs`:

```elixir
{:tinfoil, "~> 0.3.0", runtime: false}
```

Remove the `:burrito` dependency, the `&Burrito.wrap/1` release step, and
the release's `burrito:` options. Remove helpers that only selected the
Burrito wrap step, such as a condition on `BURRITO_TARGET`. A project with
only the default release can omit its `:releases` block. For a customized
release, keep its name, applications, and other release steps. Tinfoil
uses the first configured release and needs it to include ERTS, which
Mix includes by default.

In `:tinfoil`, remove `:zig_version` from `:ci` and replace any
Burrito-specific extra targets with native targets. Use `ci: [runners: ...]`
to override a built-in runner. Custom targets specify `:runner`, `:triple`,
`:archive_ext`, and `:os_family`, with an optional `:toolchain`.
Check that GitHub Actions can schedule every target you ship. In
particular, Linux arm64 and Windows now build on matching runners.
[Targets and runners](targets.md)

If you support an older macOS version, use an Erlang toolchain built
for that deployment target. Set `min_macos` to enforce the floor when
packing, and smoke-test the executable on the oldest macOS version you
support. [Configuration reference](configuration.md)

## Choose how the executable starts

For a CLI, point `:start` at a module with a public `main/1`:

```elixir
start: [entry: MyCli.CLI]
```

The launcher passes the command-line arguments to that function. If a
Burrito-only `Application.start/2` callback used `Burrito.Util.Args.argv/0`
to dispatch the CLI, move that dispatch to `main/1` and remove the old
callback. If you use Burrito's environment variable to locate the
installed executable, read `TINFOIL_BIN_PATH` for the Tinfoil executable.

For a regular OTP application, use `start: [application: :my_cli]`. For a
foreground Mix release service, use `start: [service: :mix]`.

## Verify and regenerate

```sh
mix deps.update tinfoil
mix deps.unlock --unused
mix tinfoil.plan
MIX_ENV=prod mix tinfoil.pack
./dist/my_cli --help
mix tinfoil.generate --force
```

Replace `my_cli` and `--help` with your release name and an argument
your CLI accepts. The executable has an `.exe` suffix on Windows. To
pack a release you have already assembled, pass its directory or
tarball with `mix tinfoil.pack --release path/to/release`.

Review the generated workflow and installer changes before committing
them. Compare the planned archive names, packaged executable names,
installer URLs, and package manager destinations against your previous
release. The built-in triples and `checksums-sha256.txt` filename carry
forward from 0.2, so keeping those distribution settings lets users
upgrade through their existing installer.

Projects that call the workflow from Release Please can rehearse
the generated pipeline using its `preview` input.
[Automatic releases with release-please](release_please.md)
