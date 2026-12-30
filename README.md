# tinfoil

[![CI](https://github.com/joshrotenberg/tinfoil/actions/workflows/ci.yml/badge.svg)](https://github.com/joshrotenberg/tinfoil/actions/workflows/ci.yml)
[![Hex.pm](https://img.shields.io/hexpm/v/tinfoil.svg)](https://hex.pm/packages/tinfoil)
[![HexDocs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/tinfoil)
[![License](https://img.shields.io/hexpm/l/tinfoil.svg)](https://github.com/joshrotenberg/tinfoil/blob/main/LICENSE)

Release automation for Elixir CLIs. Tag a version, tinfoil ships single-file executables.

tinfoil packs the release that `mix release` already builds into one
executable with a small Rust launcher. The packer lives in
[`packer/`](https://github.com/joshrotenberg/tinfoil/blob/main/packer/README.md) and also works without Mix. tinfoil 0.3
replaces the Burrito-based 0.2 line; Burrito was archived in November
2026.

## What you get

A pushed `v*` tag produces:

- Executables for darwin (arm64, x86_64), linux (arm64, x86_64,
  musl, so they run on any distribution) and windows (x86_64), each
  built on a matching GitHub runner. Users don't install Erlang or
  Elixir.
- A GitHub Release with every archive attached, a combined
  `checksums-sha256.txt`, and build-provenance attestations.
- An optional `curl | sh` installer (Unix) and `iex (irm ...)`
  installer (Windows).
- An optional Homebrew formula pushed to your tap
  (macOS + Linux via Linuxbrew).
- An optional Scoop manifest pushed to your bucket (Windows).
- A regeneratable workflow -- `mix tinfoil.generate` rewrites
  `.github/workflows/release.yml` from your `mix.exs` config, so
  upgrading tinfoil upgrades the pipeline.

All configured via one `:tinfoil` keyword in `mix.exs`; no
hand-edited YAML. See
[`tinfoil_demo`](https://github.com/joshrotenberg/tinfoil_demo) for
a full working project.

> **Status:** pre-1.0. The mix tasks, workflow template, and Hex
> publish loop are all in place; the packer ships hexpm-mcp's
> release binaries. Defaults and target strategies are still evolving -- pin
> to an exact minor version if you need stability.

## Install

Add tinfoil to `mix.exs`. It must compile in prod, because the
generated workflow runs `MIX_ENV=prod mix tinfoil.build`:

```elixir
def deps do
  [
    {:tinfoil, "~> 0.2.22", runtime: false} # x-release-please-version
  ]
end
```

## Quick start

On a fresh `mix new` project:

```sh
mix archive.install hex tinfoil
mix tinfoil.init --install   # splices dep + starter config into mix.exs
mix tinfoil.init             # generates .github/workflows/release.yml
git add . && git commit -m "feat: add tinfoil"
git tag v0.1.0 && git push --follow-tags
```

That is the whole flow. Every subsequent tagged push produces a
full release.

To also automate the version-bumping side with release-please (so
tagging becomes "merge the release PR"), see the
[release-please guide](https://hexdocs.pm/tinfoil/release_please.html).

## Documentation

Full docs live on [hexdocs.pm/tinfoil](https://hexdocs.pm/tinfoil):

| Guide | What's in it |
|-------|--------------|
| [Getting started](https://hexdocs.pm/tinfoil/getting_started.html) | Install, configure, try it locally, first release. |
| [Migrating from Tinfoil 0.2](https://hexdocs.pm/tinfoil/migrating_from_02.html) | Replace Burrito and regenerate the release workflow. |
| [Configuration](https://hexdocs.pm/tinfoil/configuration.html) | Every option in the `:tinfoil` keyword. |
| [Targets and runners](https://hexdocs.pm/tinfoil/targets.html) | Target matrix, runners and toolchains, how the executable starts, NIFs. |
| [Distribution](https://hexdocs.pm/tinfoil/distribution.html) | Homebrew, Scoop, installers, prerelease handling, attestations. |
| [Automatic releases with release-please](https://hexdocs.pm/tinfoil/release_please.html) | Wiring release-please to tinfoil; the `GITHUB_TOKEN` gotcha and three fixes. |
| [Mix tasks](https://hexdocs.pm/tinfoil/mix_tasks.html) | Task reference. |

## Development

```sh
mix deps.get
mix quality          # audit, format, compile -Werror, credo --strict, tests
mix quality.types    # Dialyzer
mix docs --warnings-as-errors
```

CI runs the same commands. The Rust packer in `packer/` has its own
workflows; see its README. Agents and contributors: see
[AGENTS.md](https://github.com/joshrotenberg/tinfoil/blob/main/AGENTS.md).

## Related projects

- [Burrito](https://github.com/burrito-elixir/burrito) -- the
  archived project tinfoil 0.2 built on, and the inspiration for the
  packer.
- [cargo-dist](https://opensource.axo.dev/cargo-dist/) -- the
  equivalent tool in the Rust/Cargo ecosystem. Tinfoil borrows the
  pattern of a generated CI workflow that calls back into the tool
  via mix tasks, so upgrading the tool upgrades the pipeline.

## License

MIT.
