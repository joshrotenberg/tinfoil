defmodule Tinfoil.MixProject do
  use Mix.Project

  @version "0.2.22"
  @source_url "https://github.com/joshrotenberg/tinfoil"

  def project do
    [
      app: :tinfoil,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      description: description(),
      package: package(),
      source_url: @source_url,
      docs: docs(),
      name: "tinfoil",
      dialyzer: dialyzer()
    ]
  end

  def cli do
    [preferred_envs: [quality: :test]]
  end

  def application do
    [
      extra_applications: [:logger, :eex]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:jason, "~> 1.4"},
      {:req, "~> 0.7"},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:plug, "~> 1.0", only: :test}
    ]
  end

  # `mix quality` is the gate: CI runs it, and so should you before a push.
  defp aliases do
    [
      quality: [
        "hex.audit",
        "deps.unlock --check-unused",
        "format --check-formatted",
        "compile --warnings-as-errors",
        "credo --strict",
        "test --warnings-as-errors"
      ],
      "quality.types": ["dialyzer"]
    ]
  end

  defp dialyzer do
    [
      plt_add_apps: [:mix, :eex],
      plt_file: {:no_warn, "_build/dev/dialyxir_#{System.otp_release()}.plt"},
      flags: [:error_handling, :unknown, :underspecs]
    ]
  end

  defp description do
    "Package BEAM releases as single executables and ship them: " <>
      "CI workflows, GitHub Releases, Homebrew formulas, Scoop manifests and installers."
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md",
        "Docs" => "https://hexdocs.pm/tinfoil"
      },
      files: ~w(lib priv/templates .formatter.exs mix.exs README.md LICENSE CHANGELOG.md)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      source_url: @source_url,
      extras: [
        "README.md",
        "guides/getting_started.md": [title: "Getting started"],
        "guides/migrating_from_02.md": [title: "Migrating from Tinfoil 0.2"],
        "guides/configuration.md": [title: "Configuration"],
        "guides/targets.md": [title: "Targets and runners"],
        "guides/distribution.md": [title: "Distribution"],
        "guides/release_please.md": [title: "Automatic releases with release-please"],
        "guides/mix_tasks.md": [title: "Mix tasks"],
        "CHANGELOG.md": [title: "Changelog"]
      ],
      groups_for_extras: [
        Guides: ~r"guides/.*"
      ],
      groups_for_modules: [
        "Public API": [
          Tinfoil,
          Tinfoil.Config,
          Tinfoil.Target,
          Tinfoil.Plan
        ],
        "Build lifecycle": [
          Tinfoil.Build,
          Tinfoil.Archive,
          Tinfoil.Publish
        ],
        Integration: [
          Tinfoil.Packer,
          Tinfoil.Generator
        ],
        "Mix tasks": [
          Mix.Tasks.Tinfoil.Init,
          Mix.Tasks.Tinfoil.Install,
          Mix.Tasks.Tinfoil.Pack,
          Mix.Tasks.Tinfoil.Generate,
          Mix.Tasks.Tinfoil.Plan,
          Mix.Tasks.Tinfoil.Build,
          Mix.Tasks.Tinfoil.Publish
        ]
      ]
    ]
  end
end
