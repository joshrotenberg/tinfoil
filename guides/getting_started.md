# Getting started

Tinfoil generates a GitHub Actions workflow that builds your Elixir
CLI on each target platform, packs the release into one executable,
and ships it as a GitHub Release on every tag. This guide covers the minimum you need to get to a working
release.

For a full worked example, see the
[`tinfoil_demo`](https://github.com/joshrotenberg/tinfoil_demo)
repo.

Existing 0.2 projects can follow [Migrating from Tinfoil 0.2](migrating_from_02.md).

## Add the dependency

Add `:tinfoil` to `mix.exs`:

```elixir
def deps do
  [
    {:tinfoil, "~> 0.3", runtime: false}
  ]
end
```

> **Don't set `only: :dev`.** The generated CI workflow runs
> `MIX_ENV=prod mix tinfoil.build`, so tinfoil must compile in the
> prod environment too. `runtime: false` keeps it out of the started
> applications at runtime while still making the mix tasks available
> during builds.

## Configure

Add a `:tinfoil` key to `project/0`:

```elixir
def project do
  [
    app: :my_cli,
    version: "0.1.0",
    # ...
    tinfoil: [
      targets: [:darwin_arm64, :darwin_x86_64, :linux_x86_64, :linux_arm64],
      start: [entry: MyCli.CLI],
      homebrew: [enabled: true, tap: "owner/homebrew-tap"],
      installer: [enabled: true]
    ]
  ]
end
```

The only required key is `:targets`. Every other knob has a sensible
default, covered in the
[configuration reference](configuration.md).

`start: [entry: MyCli.CLI]` tells the packed executable to call
`MyCli.CLI.main/1` with the user's arguments:

```elixir
defmodule MyCli.CLI do
  def main(argv) do
    IO.puts("hello from my_cli: #{inspect(argv)}")
  end
end
```

You don't need a `:releases` block: tinfoil runs `mix release` and
packs the result. If you have one, tinfoil packs the first release it
lists. See [targets and runners](targets.md) for the other ways to
start (an OTP application or a full release service).

## Try it locally

```sh
mix tinfoil.pack --entry MyCli.CLI
./dist/my_cli hello
```

`mix tinfoil.pack` assembles the release, downloads the pinned
Tinfoil packer on first use, and writes an executable for this
machine.

## Generate the workflow

```sh
mix deps.get
mix tinfoil.init
```

On a fresh `mix new` project, you can skip the manual edits entirely:

```sh
mix archive.install hex tinfoil
mix tinfoil.init --install   # splices dep + starter config into mix.exs, writes lib/<app>/cli.ex
mix tinfoil.init             # generates the workflow + supporting files
```

Generated layout:

```
your-project/
├── .github/workflows/release.yml    ← CI pipeline (always)
├── .tinfoil/formula.rb.eex          ← if homebrew enabled
├── scripts/
│   ├── install.sh                   ← if installer enabled (Unix)
│   └── install.ps1                  ← if installer enabled (Windows)
└── mix.exs
```

Commit the generated files.

## Ship a release

```sh
git tag v0.1.0
git push --tags
```

The push fires `.github/workflows/release.yml`, which builds every
target in parallel, packages each binary with its sha256, and
publishes a GitHub Release with every archive attached. If you
enabled Homebrew or Scoop, the tap and bucket repos are updated in
the same run.

## Automating version bumps

Tinfoil's generated workflow reacts to tag pushes by default. A typical
next step is adding
[release-please](https://github.com/googleapis/release-please) to
open rolling release PRs driven by conventional commits, so tagging
becomes "merge the release PR."

The wiring has a couple of GitHub-specific auth gotchas, documented
in [Automatic releases with release-please](release_please.md).

## Next

- [Configuration reference](configuration.md) -- every option in the
  `:tinfoil` keyword.
- [Targets and runners](targets.md) -- the target matrix, runners,
  and how the executable starts.
- [Distribution](distribution.md) -- Homebrew, Scoop, installers,
  prerelease handling.
- [Mix tasks](mix_tasks.md) -- task-level reference.
