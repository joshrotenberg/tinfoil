defmodule Tinfoil do
  @moduledoc """
  Package BEAM releases as single executables and ship them.

  Tinfoil has two parts. The packer (`packer/` in this repository, a
  small Rust program) turns an assembled release into one executable
  that carries ERTS and a launcher. This Hex package downloads the
  pinned packer and generates the release pipeline around it: GitHub
  Actions builds on native runners, a GitHub Release with checksums and
  attestations, installers, Homebrew and Scoop.

  ## What tinfoil does

    * Generates a GitHub Actions workflow (`.github/workflows/release.yml`)
      from a `:tinfoil` keyword in `mix.exs`
    * At CI time, drives one `mix tinfoil.build` per target on a matching
      runner: runs `mix release`, packs the release with the packer,
      archives the executable and writes a `sha256` sidecar
    * After all builds finish, drives `mix tinfoil.publish` to create a
      GitHub Release and upload every archive plus a combined
      `checksums-sha256.txt`
    * Optionally generates `install.sh`/`install.ps1` installers, a
      Homebrew formula and a Scoop manifest

  ## Where to start

    * `Mix.Tasks.Tinfoil.Init` — scaffold config for a project
    * `Mix.Tasks.Tinfoil.Pack` — pack the release on this machine
    * `Mix.Tasks.Tinfoil.Plan` — read-only preview of what would be built
    * `Mix.Tasks.Tinfoil.Build` — single-target build + pack + archive + checksum
    * `Mix.Tasks.Tinfoil.Publish` — create GitHub Release and upload assets
    * `Tinfoil.Config` — schema, defaults, and validation for the
      `:tinfoil` keyword in `mix.exs`
    * `Tinfoil.Target` — the target matrix: runners, toolchains, triples
    * `Tinfoil.Packer` — installs and runs the prebuilt packer

  See the [README](readme.html) for installation and configuration.
  """

  alias Tinfoil.Config

  @doc """
  Load the current mix project's tinfoil config.

  This is a convenience wrapper around `Tinfoil.Config.load/1` that
  reads from `Mix.Project.config/0`.
  """
  @spec config() :: {:ok, Config.t()} | {:error, term()}
  def config do
    Config.load(Mix.Project.config())
  end

  @doc "Load the current mix project's tinfoil config, raising on error."
  @spec config!() :: Config.t()
  def config! do
    Config.load!(Mix.Project.config())
  end

  @doc "Return the tinfoil package version."
  @spec version() :: String.t()
  def version do
    Application.spec(:tinfoil, :vsn) |> to_string()
  end
end
