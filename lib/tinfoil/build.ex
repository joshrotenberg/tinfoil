defmodule Tinfoil.Build do
  @moduledoc """
  Build, pack, archive and checksum one target.

  A single `run/2` call is what one CI matrix entry does: run
  `mix release`, hand the assembled release to the Tinfoil packer to get
  one executable, then put that executable in a `.tar.gz` (or `.zip` on
  Windows) and write a sha256 sidecar.

  The generated workflow calls `mix tinfoil.build --target <atom>` once
  per matrix entry instead of embedding the packaging logic in bash, so
  upgrading tinfoil upgrades the pipeline. The packer does not
  cross-compile, so the target must match the machine running the build.
  """

  alias Tinfoil.{Archive, Config, Packer, Target}

  @type opts :: [
          target: Target.target(),
          skip_release: boolean(),
          output_dir: Path.t(),
          release_name: String.t(),
          release_path: Path.t(),
          stage_dir: Path.t()
        ]

  @type result :: %{
          target: Target.target(),
          binary: Path.t(),
          archive: Path.t(),
          sha256: String.t(),
          sha256_sidecar: Path.t()
        }

  @default_output_dir "_tinfoil"

  # The Alpine image keeps musl and its libraries under these paths. The
  # packer only copies libraries from directories it is allowed to read.
  @alpine_allow ["/lib", "/usr/lib"]

  @doc """
  Build a single target end-to-end.

  Steps:

    1. Unless `:skip_release` is set, run `mix release <name> --overwrite`.
    2. Install the pinned packer if needed and pack
       `_build/<env>/rel/<name>` into `_build/<env>/tinfoil_stage/<app>`.
    3. Archive the executable under the configured basename.
    4. Write a `.sha256` sidecar next to the archive.

  Returns a map describing what was produced.
  """
  @spec run(Config.t(), opts()) :: result()
  def run(%Config{} = config, opts) do
    target = Keyword.fetch!(opts, :target)
    skip_release = Keyword.get(opts, :skip_release, false)
    output_dir = Keyword.get(opts, :output_dir, @default_output_dir)
    name = Keyword.get_lazy(opts, :release_name, fn -> release_name(Mix.Project.config()) end)
    spec = Target.spec!(target, config.extra_targets)

    info(["* tinfoil building ", to_string(target)])

    if not skip_release do
      info("* running mix release #{name}")
      run_release(name)
    end

    release =
      Keyword.get_lazy(opts, :release_path, fn ->
        Path.join([Mix.Project.build_path(), "rel", name])
      end)

    if not File.dir?(release) do
      raise "no assembled release at #{release}. Did `mix release #{name}` succeed?"
    end

    binary_ext = binary_extension(spec)
    # Stage outside output_dir: CI uploads everything in output_dir.
    stage_dir =
      Keyword.get_lazy(opts, :stage_dir, fn ->
        Path.join(Mix.Project.build_path(), "tinfoil_stage")
      end)

    binary = Path.join(stage_dir, "#{config.app}#{binary_ext}")
    File.mkdir_p!(Path.dirname(binary))

    ensure_packer!()
    pack_opts = pack_options(config, spec)
    info(["* packing ", release, " into ", binary])
    args = Packer.pack_args(release, binary, pack_opts, spec.os_family)

    case Packer.run(args) do
      0 -> :ok
      status -> raise "tinfoil pack exited with status #{status}"
    end

    archive_basename = Config.archive_basename(config, target)
    archive_ext = Config.archive_extension(config, target)

    archive =
      package(
        archive_ext,
        binary,
        config.app,
        binary_ext,
        archive_basename,
        output_dir,
        config.extra_artifacts
      )

    {sha, sidecar} = Archive.sha256(archive)

    %{
      target: target,
      binary: binary,
      archive: archive,
      sha256: sha,
      sha256_sidecar: sidecar
    }
  end

  @doc """
  The packer options for a target: the project's `:tinfoil` settings,
  plus the defaults a toolchain needs. An Alpine build may copy
  libraries from the image's `/lib` and `/usr/lib`, and strips debug
  sections from `beam.smp` unless the project says otherwise.
  """
  @spec pack_options(Config.t(), Target.spec()) :: keyword()
  def pack_options(%Config{pack: pack}, %{toolchain: :alpine}) do
    pack
    |> Keyword.update(:allow, @alpine_allow, &Enum.uniq(@alpine_allow ++ &1))
    |> Keyword.put_new(:strip_debug, true)
  end

  def pack_options(%Config{pack: pack}, _spec), do: pack

  @doc """
  The release to build: the first entry in `:releases`, else the app.
  """
  @spec release_name(keyword()) :: String.t()
  def release_name(project) do
    case Keyword.get(project, :releases, []) do
      [{name, _} | _] -> to_string(name)
      _ -> to_string(Keyword.fetch!(project, :app))
    end
  end

  @doc """
  Arguments for `mix release`. Mix accepts a release name only when the
  project declares `:releases`; without one, `mix release` builds the
  default release named after the app.
  """
  @spec release_args(keyword(), String.t()) :: [String.t()]
  def release_args(project, name) do
    # --overwrite keeps mix release from prompting when an existing
    # release directory is present. tinfoil is an automation tool --
    # a prompt hang would deadlock CI without any useful signal.
    case Keyword.get(project, :releases, []) do
      [_ | _] -> [name, "--overwrite"]
      _ -> ["--overwrite"]
    end
  end

  defp ensure_packer! do
    if not Packer.installed?() do
      info("* downloading the Tinfoil packer #{Packer.version()}")

      case Packer.install() do
        {:ok, _dir} -> :ok
        {:error, message} -> raise message
      end
    end
  end

  @doc """
  Check that the release tag matches the given version.

  The tag comes from `opts[:tag]` if given, otherwise from the
  `GITHUB_REF_NAME` environment variable. Explicit beats env, matching
  how `Tinfoil.Publish`, `Tinfoil.Homebrew`, and `Tinfoil.Scoop` resolve
  the tag.

  Returns:

    * `:ok` — no tag available, or the tag matches
    * `{:skip, message}` — the tag is not version-shaped, so there is
      nothing meaningful to compare. Callers should warn and continue.
    * `{:error, message}` — a real mismatch
  """
  @spec validate_tag_version(String.t(), keyword()) ::
          :ok | {:skip, String.t()} | {:error, String.t()}
  def validate_tag_version(mix_version, opts \\ []) do
    case resolve_tag(opts) do
      :none -> :ok
      {:ok, source, tag} -> compare_tag(source, tag, mix_version)
    end
  end

  # Blank is treated as absent so a workflow that interpolates an unset
  # GitHub expression into `--tag ""` degrades to the env var rather than
  # comparing against nothing.
  defp resolve_tag(opts) do
    explicit = blank_to_nil(Keyword.get(opts, :tag))
    env = blank_to_nil(System.get_env("GITHUB_REF_NAME"))

    cond do
      explicit -> {:ok, :flag, explicit}
      env -> {:ok, :env, env}
      true -> :none
    end
  end

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(value), do: if(String.trim(value) == "", do: nil, else: value)

  defp compare_tag(source, tag, mix_version) do
    tag_version = String.trim_leading(tag, "v")

    cond do
      tag_version == mix_version -> :ok
      not version_shaped?(tag_version) -> {:skip, not_a_tag_message(source, tag)}
      true -> {:error, mismatch_message(tag, mix_version)}
    end
  end

  # A ref that does not even start with digits is a branch name, not a
  # botched tag. Reporting it as a version skew sends people to bump
  # mix.exs or re-tag, and neither is the problem.
  defp version_shaped?(candidate), do: Regex.match?(~r/^\d+\./, candidate)

  defp mismatch_message(tag, mix_version) do
    "tag #{tag} does not match mix.exs version #{mix_version}. " <>
      "Bump the version in mix.exs or re-tag."
  end

  defp not_a_tag_message(:flag, tag) do
    "--tag #{inspect(tag)} is not a version tag, so the mix.exs version " <>
      "check was skipped."
  end

  defp not_a_tag_message(:env, ref) do
    """
    GITHUB_REF_NAME is #{inspect(ref)}, which is not a version tag, so the
    mix.exs version check was skipped.

    A `workflow_call` run inherits the calling workflow's ref, so this is
    the caller's branch rather than the tag. The generated workflow passes
    `--tag` for that trigger; if yours does not, regenerate it with
    `mix tinfoil.generate`.
    """
  end

  ## ───────────────────── internals ─────────────────────

  # The packed executable needs .exe on Windows; other targets have no
  # extension on the output name.
  defp binary_extension(%{os_family: :windows}), do: ".exe"
  defp binary_extension(_), do: ""

  # Pick the packer based on the archive extension resolved for this target.
  # The binary's own extension (.exe on Windows) is preserved inside the
  # archive so `unzip` produces a runnable file. Extra files configured
  # via :extra_artifacts are bundled alongside the main binary.
  defp package(".zip", binary, app, binary_ext, basename, output_dir, extras) do
    Archive.zip(binary, "#{app}#{binary_ext}", basename, output_dir, extras)
  end

  defp package(".tar.gz", binary, app, _binary_ext, basename, output_dir, extras) do
    Archive.tar_gz(binary, app, basename, output_dir, extras)
  end

  defp run_release(name) do
    Mix.Task.run("release", release_args(Mix.Project.config(), name))
    Mix.Task.reenable("release")
  end

  defp info(message) do
    Mix.shell().info([:cyan, message, :reset])
  end
end
