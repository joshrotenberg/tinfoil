defmodule Tinfoil.Plan do
  @moduledoc """
  Build a structured plan describing what tinfoil would build and
  release from the current config.

  The plan is the shared data structure between `mix tinfoil.plan`
  (human output), the GitHub Actions build matrix (JSON output), and
  future `mix tinfoil.build` / `mix tinfoil.publish` tasks.

  This module is deliberately pure — no filesystem, no network, no
  shelling out — so it is trivial to test and safe to call from any
  context. The companion `mix tinfoil.plan` task layers in side
  effects on top: pretty-printing for humans, and native-code
  warnings via `Tinfoil.NifCheck`.
  """

  alias Tinfoil.{Config, Target}

  @type target_plan :: %{
          target: Target.target(),
          runner: String.t(),
          triple: String.t(),
          os_family: atom(),
          toolchain: atom(),
          archive: String.t()
        }

  @type build_entry :: %{
          id: String.t(),
          targets: String.t(),
          runner: String.t(),
          toolchain: atom()
        }

  @type t :: %{
          app: atom(),
          version: String.t(),
          archive_format: atom(),
          checksums: atom(),
          trigger: atom(),
          ci: map(),
          targets: [target_plan()],
          single_runner_per_os: boolean(),
          attestations: boolean(),
          github: map(),
          homebrew: map(),
          scoop: map(),
          installer: map()
        }

  @doc """
  Build a plan map from a resolved `%Tinfoil.Config{}`.

  The `:targets` list preserves the order the user configured.
  """
  @spec build(Config.t()) :: t()
  def build(%Config{} = config) do
    %{
      app: config.app,
      version: config.version,
      archive_format: config.archive_format,
      checksums: config.checksums,
      trigger: config.trigger,
      ci: config.ci,
      targets: Enum.map(config.targets, &target_plan(&1, config)),
      single_runner_per_os: config.single_runner_per_os,
      attestations: config.attestations,
      github: config.github,
      homebrew: config.homebrew,
      scoop: config.scoop,
      installer: config.installer
    }
  end

  @doc """
  Return the GitHub Actions matrix fragment — an object with an
  `include` array, one entry per target.

  Suitable for feeding into `strategy.matrix` via `fromJson()`:

      - id: plan
        run: echo "matrix=$(mix tinfoil.plan --format matrix)" >> $GITHUB_OUTPUT

      build:
        needs: plan
        strategy:
          matrix: ${{ fromJson(needs.plan.outputs.matrix) }}
  """
  @spec matrix(t()) :: %{include: [target_plan()]}
  def matrix(%{targets: targets}), do: %{include: targets}

  @doc """
  Return the list of build job matrix entries.

  In the default (`single_runner_per_os: false`) mode every tinfoil
  target is its own entry, so the CI matrix is one job per target.

  When `:single_runner_per_os` is true, targets that share both a
  runner and an OS family are collapsed into a single entry. The
  `:targets` field is a comma-separated list of tinfoil target names
  that the generated workflow loops over with a shell `for`.
  """
  @spec build_entries(t()) :: [build_entry()]
  def build_entries(%{single_runner_per_os: true, targets: targets}),
    do: grouped_entries(targets)

  def build_entries(%{targets: targets}),
    do: Enum.map(targets, &flat_entry/1)

  ## ───────────────────── internals ─────────────────────

  defp target_plan(target, config) do
    spec = Target.spec!(target, config.extra_targets)

    %{
      target: target,
      runner: Map.get(config.ci[:runners] || %{}, target, spec.runner),
      triple: spec.triple,
      os_family: spec.os_family,
      toolchain: toolchain(spec, config.ci),
      archive: Config.archive_filename(config, target)
    }
  end

  defp toolchain(%{os_family: :darwin}, %{macos_source: source}) when not is_nil(source),
    do: :macos_source

  defp toolchain(spec, _ci), do: Map.get(spec, :toolchain, :setup_beam)

  defp flat_entry(%{target: target, runner: runner, toolchain: toolchain}) do
    %{id: to_string(target), targets: to_string(target), runner: runner, toolchain: toolchain}
  end

  # Targets share a job only when they share a runner and a toolchain:
  # the job sets up one toolchain on one machine. A group is named after
  # its OS family unless that family needs more than one job (every
  # built-in target has its own runner), in which case each job is named
  # after its first target.
  defp grouped_entries(targets) do
    groups =
      targets
      |> Enum.group_by(&{&1.os_family, &1.runner, &1.toolchain})
      |> Enum.sort_by(fn {_key, [first | _]} -> Enum.find_index(targets, &(&1 == first)) end)

    families = Enum.frequencies_by(groups, fn {{os_family, _, _}, _} -> os_family end)

    groups
    |> Enum.map(fn {{os_family, runner, toolchain}, entries} ->
      names = Enum.map(entries, &to_string(&1.target))
      id = if families[os_family] == 1, do: to_string(os_family), else: hd(names)
      %{id: id, targets: Enum.join(names, ","), runner: runner, toolchain: toolchain}
    end)
    |> Enum.sort_by(& &1.id)
  end
end
