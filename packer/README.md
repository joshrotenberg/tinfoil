# Tinfoil

Package a BEAM release as one executable. Give Tinfoil the release your build already produces. It bundles your application, its Erlang runtime (ERTS), and its native dependencies with a small Rust launcher. Your users download the file for their platform and run it without installing Erlang, Elixir, or Tinfoil.

> This README describes the intended product. The [spike guide](SPIKE.md) covers the current implementation and the [design spec](SPEC.md) records the experiments behind it.

## Quick start

On the packaging machine, unpack the [tool archive for your target](SPIKE.md#try-a-prebuilt-tool-pair). Keep `tinfoil` and `tinfoil-launcher` together and add their directory to your `PATH`. Run `tinfoil --version` to check the installation.

Start with a release that includes ERTS for the target machine. For example, if your CI produces a Mix release tarball and your CLI handles arguments in `Demo.CLI.main/1`, add one step after release assembly.

```sh
mkdir -p dist
tinfoil pack _build/prod/demo-0.1.0.tar.gz --entry Demo.CLI -o dist/demo
./dist/demo echo hello
# arg=hello
```

Ship `dist/demo`. A user can rename it, move it, pipe input to it, and read its exit status. Your CLI owns its arguments and standard streams.

You can also pass the assembled directory directly. Mix produces this directory by default and writes a `.tar.gz` when the release includes the `:tar` step.

```sh
tinfoil pack _build/prod/rel/demo --entry Demo.CLI -o dist/demo
tinfoil inspect dist/demo
```

`inspect` checks the embedded payload digest and shows which release and entry point the executable will run. The `pack` step can run without the project source or Mix.

**Starting from a Mix project?** Run `tinfoil build` beside `mix.exs`. It asks Mix to assemble the release, infers the entry point when possible, and writes `dist/<release>`.

## Choose how the executable starts

Tinfoil works with the layout and startup script produced by your release tool. The same native packager handles an Elixir CLI built with Mix and an Erlang service assembled with Rebar3 and Relx.

| What you want to run | Option for `pack` | What happens at startup |
| --- | --- | --- |
| An Elixir CLI | `--entry Demo.CLI` | Calls `Demo.CLI.main/1` with the user's arguments. |
| An OTP app in a Mix release | `--application my_app` | Starts the app and its dependencies, then waits for VM shutdown. This is the default when the app and release share a name. |
| A full Mix service | `--service mix` | Runs `bin/<release> start` in the foreground. |
| A full Relx service | `--service relx` | Runs `bin/<release> foreground` using the stock extended start script. |

Supply service settings through the environment and let your process manager supervise the executable. A CLI that needs its own installed path, for example to register itself as an MCP server, can read `TINFOIL_BIN_PATH`.

## What happens on the user's machine

The first launch unpacks the embedded release into a private, per-user cache. Startup works offline. Later launches reuse that copy and start a fresh VM. A different payload gets its own cache entry, so replacing the executable upgrades the app and putting the previous executable back selects the previous code. Keep persistent application data outside the extraction directory.

Set `TINFOIL_CACHE_DIR` to choose a writable location that permits execution. This also lets a service account with a read-only home run the bundle.

## Native dependencies and targets

Package once per operating system and architecture, on a matching builder. If a native extension (NIF) links to a library on the build machine, inspect the release to see what it needs. On macOS and Linux, use `--allow` to name directories the packer can copy libraries from.

```sh
tinfoil native inspect _build/prod/rel/demo
tinfoil pack _build/prod/rel/demo --entry Demo.CLI --allow /opt/vendor/lib -o dist/demo
```

Tinfoil works on a staged copy. It relocates supported libraries so the application can find them after extraction and reports unresolved dependencies during packaging. A library can also load files at runtime. OpenSSL's provider modules are one example. Exercise those paths on a clean machine, such as by making an HTTPS request with the packed executable.

| Target | What to choose at build time |
| --- | --- |
| macOS arm64 and x86-64 | Build ERTS and NIFs for your oldest supported macOS. For example, `--min-macos 14.0` rejects a bundle if the launcher or any packaged native image declares a later minimum or lacks a declaration. Test the result on that OS. |
| Linux arm64 and x86-64 | A glibc build uses compatible host libraries. For one asset per architecture that runs on Alpine and Ubuntu, package a musl release with the musl loader and its dependencies. Use `--strip-debug` to remove native debug information from the bundled `beam.smp`. |
| Windows x86-64 | Package a Windows Mix CLI release with its required DLLs and give the output an `.exe` suffix. |

## Where it fits in release CI

Run `tinfoil pack` while the target's native libraries are available. Download the finished executable in a fresh job and exercise it with the build machine's dependencies out of reach. Your publishing job can then sign the artifact, generate checksums and attestations, and attach it under the name your installer expects.

For example, `hexpm-mcp` tested prebuilt Tinfoil downloads on five targets. Its runtime jobs started the downloaded server over stdio, listed its 24 MCP tools, made a live Hex lookup over TLS, and exercised an installer upgrade. [Consumer migration](https://github.com/joshrotenberg/hexpm-mcp/pull/108) · [Results and remaining gaps](SPEC.md#prebuilt-tools-and-the-first-consumer)

For projects that want distribution automation as well, the goal is to carry forward the existing Tinfoil integration for GitHub Releases, shell and PowerShell installers, Homebrew, and Scoop. Projects with their own publishing workflow can stop at `pack`. [Existing Mix integration](https://github.com/joshrotenberg/tinfoil)
