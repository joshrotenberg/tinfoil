# AGENTS.md

Working instructions for coding agents, and a quick reference for people.

## Project

tinfoil packs Elixir releases into single-file executables and ships
them: it generates the GitHub Actions release workflow, builds and packs
each target on a matching runner, publishes the GitHub Release, and
updates Homebrew and Scoop. Pre-1.0, published on Hex as `tinfoil`. The
Rust packer it downloads lives in `packer/` and is released separately
with `packer-v*` tags.

## Layout

| Path | Contents |
|---|---|
| `lib/tinfoil/` | Config, target matrix, plan, build, packer download, publish, Homebrew, Scoop |
| `lib/mix/tasks/` | The `mix tinfoil.*` tasks |
| `priv/templates/` | EEx templates for the generated workflow, installers, formula and manifest |
| `test/` | ExUnit tests; `test/support/` has shared helpers |
| `guides/` | User documentation, published as ExDoc extras |
| `docs/` | Design notes and decision records (`docs/design/`), not published |
| `packer/` | The Rust packer and launcher (Cargo workspace), with its own README and SPEC |

## Setup

Elixir 1.18+ on OTP 27+ (CI: 1.18/27 and 1.20/29). `mix deps.get`.
The packer needs a stable Rust toolchain; see `packer/README.md`.

## Gates

Run before every push. CI runs the same commands.

    mix quality          # audit, format, compile -Werror, credo --strict, tests
    mix quality.types    # Dialyzer
    mix docs --warnings-as-errors

Workflow changes also pass actionlint and zizmor (`workflow-lint.yml`).
Pin actions by full commit SHA with a `# vX` comment.

## Conventions

- Conventional Commits for commits and PR titles (release-please reads them).
- No AI attribution lines in commits or PRs.
- Public functions get `@doc` and `@spec`.
- `Tinfoil.Packer` pins the packer version and per-target SHA-256s.
  Bump them together after a `packer-v*` release.
- The generated workflow template (`priv/templates/release.yml.eex`) is
  product output; test changes to it through `test/tinfoil/generator_test.exs`.

## Releasing

Merge the release-please PR. CI publishes to Hex, then dispatches
`dogfood.yml`. Packer releases: push a `packer-vX.Y.Z` tag that matches
the crate versions in `packer/crates/*/Cargo.toml`.
