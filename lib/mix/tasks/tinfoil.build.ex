defmodule Mix.Tasks.Tinfoil.Build do
  @shortdoc "Build one target and package it into a release archive"

  @moduledoc """
  Build a single tinfoil target end-to-end.

  Runs `mix release`, packs the release into one executable with the
  Tinfoil packer, then archives and checksums it. The target must match
  the machine running the build: the packer does not cross-compile. Designed to
  be called once per CI matrix entry — the generated workflow invokes
  it that way.

  ## Examples

      mix tinfoil.build --target darwin_arm64
      MIX_ENV=prod mix tinfoil.build --target linux_x86_64

  ## Flags

    * `--target`       — required, the tinfoil target atom to build
    * `--skip-release` — skip `mix release` and pack the release already
                         assembled in `_build/<env>/rel/<name>`
    * `--output-dir`   — directory for the archive (default `_tinfoil`)
    * `--tag`          — the release tag to check mix.exs against, e.g.
                         `v1.2.3`. Defaults to `GITHUB_REF_NAME`. Needed
                         under `trigger: :workflow_call`, where that env
                         var holds the calling workflow's branch.
    * `--skip-version-check` — skip the git tag vs mix.exs version check
  """

  use Mix.Task

  alias Tinfoil.{Build, Config, Target}

  @impl Mix.Task
  def run(argv) do
    {opts, _, _} =
      OptionParser.parse(argv,
        switches: [
          target: :string,
          skip_release: :boolean,
          output_dir: :string,
          tag: :string,
          skip_version_check: :boolean
        ]
      )

    target = parse_target(opts[:target])

    config =
      case Config.load(Mix.Project.config()) do
        {:ok, c} -> c
        {:error, reason} -> Mix.raise("tinfoil config error: #{inspect(reason)}")
      end

    if target not in config.targets do
      Mix.raise("target #{inspect(target)} not in :tinfoil :targets (#{inspect(config.targets)})")
    end

    unless opts[:skip_version_check] do
      check_version(config.version, Keyword.take(opts, [:tag]))
    end

    warn_if_not_prod()

    result =
      Build.run(config,
        target: target,
        skip_release: Keyword.get(opts, :skip_release, false),
        output_dir: Keyword.get(opts, :output_dir, "_tinfoil")
      )

    report(result)
  end

  defp check_version(version, opts) do
    case Build.validate_tag_version(version, opts) do
      :ok ->
        :ok

      {:skip, msg} ->
        Mix.shell().info([:yellow, "warning: ", msg, :reset])

      {:error, msg} ->
        Mix.raise(msg <> " Pass --skip-version-check to bypass.")
    end
  end

  defp parse_target(nil),
    do: Mix.raise("--target is required (e.g. --target darwin_arm64)")

  defp parse_target(string) do
    String.to_existing_atom(string)
  rescue
    ArgumentError ->
      Mix.raise("unknown --target #{inspect(string)}. Valid: #{inspect(Target.builtin())}")
  end

  defp warn_if_not_prod do
    if Mix.env() != :prod do
      Mix.shell().info([
        :yellow,
        "warning: building without MIX_ENV=prod is unusual for a release " <>
          "artifact. Use `MIX_ENV=prod mix tinfoil.build ...` in CI.\n",
        :reset
      ])
    end
  end

  defp report(result) do
    Mix.shell().info([
      :green,
      "* built ",
      :reset,
      result.archive,
      "\n",
      :green,
      "* sha256 ",
      :reset,
      result.sha256
    ])
  end
end
