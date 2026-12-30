defmodule Tinfoil.Config do
  @moduledoc """
  Schema, defaults, and validation for the `:tinfoil` key in `mix.exs`.

  The user's configuration lives in `project/0`:

      def project do
        [
          app: :my_cli,
          version: "0.1.0",
          tinfoil: [
            targets: [:darwin_arm64, :linux_x86_64],
            start: [entry: MyCli.CLI]
          ]
        ]
      end

  Everything except `:targets` has a default. `:start`, `:min_macos`,
  `:strip_debug` and `:allow` shape the packed executable; see
  `Tinfoil.Packer.pack_args/4`. `Tinfoil.Config.load/1`
  returns a fully-resolved `%Tinfoil.Config{}` struct, merging user
  values with defaults and inferring values from the surrounding mix
  project where possible.
  """

  alias Tinfoil.Target

  @enforce_keys [:app, :version, :targets]
  defstruct [
    :app,
    :version,
    :description,
    :homepage_url,
    :license,
    :targets,
    :pack,
    archive_name: "{app}-{version}-{target}",
    archive_format: :tar_gz,
    trigger: :tag_push,
    github: %{repo: nil, draft: false},
    homebrew: %{enabled: false, tap: nil, formula_name: nil},
    scoop: %{enabled: false, bucket: nil, manifest_name: nil},
    installer: %{enabled: false, install_dir: "~/.local/bin"},
    checksums: :sha256,
    prerelease_pattern: nil,
    extra_targets: %{},
    extra_artifacts: [],
    single_runner_per_os: false,
    attestations: true,
    ci: %{
      provider: :github_actions,
      elixir_version: "1.19",
      otp_version: "28"
    }
  ]

  @type t :: %__MODULE__{
          app: atom(),
          version: String.t(),
          description: String.t() | nil,
          homepage_url: String.t() | nil,
          license: String.t() | nil,
          targets: [Target.target()],
          pack: keyword(),
          archive_name: String.t(),
          archive_format: :tar_gz | :zip,
          trigger: :tag_push | :release_published | :workflow_call,
          github: map(),
          homebrew: map(),
          scoop: map(),
          installer: map(),
          checksums: :sha256,
          prerelease_pattern: Regex.t(),
          extra_targets: Target.extras(),
          extra_artifacts: [{Path.t(), Path.t()}],
          single_runner_per_os: boolean(),
          attestations: boolean(),
          ci: map()
        }

  @doc """
  Load and resolve the config from a mix project keyword list.

  Accepts the return value of `Mix.Project.config/0` (or an equivalent
  keyword list in tests). Returns `{:ok, config}` or `{:error, reason}`.
  """
  @spec load(keyword()) :: {:ok, t()} | {:error, term()}
  def load(project) when is_list(project) do
    app = Keyword.fetch!(project, :app)

    with {:ok, tinfoil} <- fetch_tinfoil(project),
         {:ok, extra_targets} <-
           Target.validate_extras(Keyword.get(tinfoil, :extra_targets, %{})),
         {:ok, extra_artifacts} <-
           normalize_extra_artifacts(Keyword.get(tinfoil, :extra_artifacts, [])),
         {:ok, targets} <- fetch_targets(tinfoil),
         :ok <- Target.validate(targets, extra_targets),
         {:ok, archive_name} <- fetch_archive_name(tinfoil),
         {:ok, archive_format} <- fetch_archive_format(tinfoil),
         {:ok, trigger} <- fetch_trigger(tinfoil),
         {:ok, prerelease_pattern} <- fetch_prerelease_pattern(tinfoil),
         {:ok, homebrew} <- fetch_homebrew(tinfoil, project),
         {:ok, scoop} <- fetch_scoop(tinfoil, project),
         {:ok, pack} <- fetch_pack(tinfoil),
         {:ok, ci} <- fetch_ci(tinfoil) do
      config = %__MODULE__{
        app: app,
        version: Keyword.fetch!(project, :version),
        description: Keyword.get(project, :description),
        homepage_url: Keyword.get(project, :homepage_url),
        license: extract_license(project),
        targets: targets,
        pack: pack,
        archive_name: archive_name,
        archive_format: archive_format,
        trigger: trigger,
        github: merge_github(Keyword.get(tinfoil, :github, [])),
        homebrew: homebrew,
        scoop: scoop,
        installer: merge_installer(Keyword.get(tinfoil, :installer, [])),
        checksums: Keyword.get(tinfoil, :checksums, :sha256),
        prerelease_pattern: prerelease_pattern,
        extra_targets: extra_targets,
        extra_artifacts: extra_artifacts,
        single_runner_per_os: Keyword.get(tinfoil, :single_runner_per_os, false),
        attestations: Keyword.get(tinfoil, :attestations, true),
        ci: ci
      }

      {:ok, config}
    end
  end

  @doc "Load the config, raising on any error."
  @spec load!(keyword()) :: t()
  def load!(project) do
    case load(project) do
      {:ok, config} -> config
      {:error, reason} -> raise ArgumentError, format_error(reason)
    end
  end

  @doc """
  Render an archive file name (without extension) for the given target.

  Uses `:archive_name` as a template. Available interpolations: `{app}`,
  `{version}`, `{target}` (the canonical triple).
  """
  @spec archive_basename(t(), Target.target()) :: String.t()
  def archive_basename(%__MODULE__{} = config, target) do
    triple = Target.triple(target, config.extra_targets)

    config.archive_name
    |> String.replace("{app}", to_string(config.app))
    |> String.replace("{version}", config.version)
    |> String.replace("{target}", triple)
  end

  @doc """
  Return the archive extension (including the leading dot) for a target.

  The target's own `archive_ext` wins when it differs from the
  project-wide `:archive_format` -- notably, Windows targets are
  always packaged as `.zip` regardless of the project setting since
  Windows users don't expect `.tar.gz`.
  """
  @spec archive_extension(t(), Target.target()) :: String.t()
  def archive_extension(%__MODULE__{} = config, target) do
    case Target.spec!(target, config.extra_targets).archive_ext do
      ".tar.gz" -> default_extension(config.archive_format)
      other -> other
    end
  end

  defp default_extension(:tar_gz), do: ".tar.gz"
  defp default_extension(:zip), do: ".zip"

  @doc """
  Full archive file name for a target, including extension.
  """
  @spec archive_filename(t(), Target.target()) :: String.t()
  def archive_filename(%__MODULE__{} = config, target) do
    archive_basename(config, target) <> archive_extension(config, target)
  end

  @doc """
  Return `true` when `tag` matches the configured prerelease `pattern`.

  This is the single source of truth for prerelease detection. The
  release-publish step uses it to mark the GitHub Release as a
  prerelease, and the Homebrew/Scoop steps use it to decide whether
  to skip publishing a package on a prerelease tag. Keeping the rule
  here (rather than duplicating it as hardcoded `-rc`/`-beta`/`-alpha`
  checks in the generated workflow YAML) means a custom
  `prerelease_pattern` is honored everywhere.
  """
  @spec prerelease?(String.t(), Regex.t()) :: boolean()
  def prerelease?(tag, %Regex{} = pattern) when is_binary(tag) do
    tag =~ pattern
  end

  ## ───────────────────── internals ─────────────────────

  defp fetch_tinfoil(project) do
    case Keyword.fetch(project, :tinfoil) do
      {:ok, tinfoil} when is_list(tinfoil) -> {:ok, tinfoil}
      {:ok, _} -> {:error, :tinfoil_config_not_keyword_list}
      :error -> {:error, :missing_tinfoil_config}
    end
  end

  defp fetch_targets(tinfoil) do
    case Keyword.fetch(tinfoil, :targets) do
      {:ok, [_ | _] = targets} -> {:ok, targets}
      {:ok, []} -> {:error, :empty_targets}
      {:ok, _} -> {:error, :targets_not_a_list}
      :error -> {:error, :missing_targets}
    end
  end

  defp fetch_archive_name(tinfoil) do
    name = Keyword.get(tinfoil, :archive_name, "{app}-{version}-{target}")

    cond do
      not is_binary(name) ->
        {:error, :archive_name_not_string}

      not String.contains?(name, "{target}") ->
        {:error, {:archive_name_missing_target_token, name}}

      true ->
        {:ok, name}
    end
  end

  @valid_archive_formats [:tar_gz, :zip]

  defp fetch_archive_format(tinfoil) do
    format = Keyword.get(tinfoil, :archive_format, :tar_gz)

    if format in @valid_archive_formats do
      {:ok, format}
    else
      {:error, {:invalid_archive_format, format}}
    end
  end

  @valid_triggers [:tag_push, :release_published, :workflow_call]

  # What event the generated workflow fires on.
  #
  #   * `:tag_push` -- `on: push: tags: ["v*"]`. Tinfoil creates the
  #     GitHub Release itself. The default.
  #   * `:release_published` -- `on: release: types: [published]`.
  #     Something else (release-please, changesets) creates the release
  #     and tinfoil attaches assets to it, preserving its body.
  #   * `:workflow_call` -- `on: workflow_call:` plus
  #     `workflow_dispatch:`. The release-managing workflow invokes this
  #     one directly with `uses:`, in the same run.
  #
  # `:workflow_call` exists because GitHub will not start a workflow run
  # from an event created with the default `GITHUB_TOKEN`. A stock
  # release-please setup creates both the tag and the release with that
  # token, so neither `:tag_push` nor `:release_published` ever fires --
  # silently, with no error and no binaries. Being invoked directly
  # sidesteps event attribution entirely.
  #
  # The pairing matters: `:release_published` without `--attach` would
  # try to create a release that already exists, and `--attach` under
  # `:tag_push` races whatever creates it. `Tinfoil.Generator` derives
  # the publish flags from this key so the two can't drift apart.
  # Options that shape the packed executable. They are handed to
  # `Tinfoil.Packer.pack_args/4` unchanged, so validate their shape here,
  # where the error message can name the config key.
  defp fetch_pack(tinfoil) do
    pack = Keyword.take(tinfoil, [:start, :min_macos, :strip_debug, :allow])

    Enum.reduce_while(pack, {:ok, pack}, fn {key, value}, acc ->
      case validate_pack_option(key, value) do
        :ok -> {:cont, acc}
        {:error, expected} -> {:halt, {:error, {:invalid_pack_option, key, value, expected}}}
      end
    end)
  end

  defp validate_pack_option(:start, [{:entry, mod}]) when is_atom(mod) or is_binary(mod), do: :ok
  defp validate_pack_option(:start, [{:application, app}]) when is_atom(app), do: :ok
  defp validate_pack_option(:start, [{:service, kind}]) when kind in [:mix, :relx], do: :ok

  defp validate_pack_option(:start, _),
    do: {:error, "[entry: Module], [application: :app] or [service: :mix | :relx]"}

  defp validate_pack_option(:min_macos, v) when is_binary(v), do: :ok
  defp validate_pack_option(:min_macos, _), do: {:error, ~s(a version string such as "14.0")}
  defp validate_pack_option(:strip_debug, v) when is_boolean(v), do: :ok
  defp validate_pack_option(:strip_debug, _), do: {:error, "a boolean"}

  defp validate_pack_option(:allow, v) when is_list(v) do
    if Enum.all?(v, &is_binary/1), do: :ok, else: {:error, "a list of directory strings"}
  end

  defp validate_pack_option(:allow, _), do: {:error, "a list of directory strings"}

  defp fetch_trigger(tinfoil) do
    trigger = Keyword.get(tinfoil, :trigger, :tag_push)

    if trigger in @valid_triggers do
      {:ok, trigger}
    else
      {:error, {:invalid_trigger, trigger}}
    end
  end

  # Accept either bare path strings (bundled at the same relative
  # location inside the tarball) or `%{source: ..., dest: ...}` maps
  # (explicit destination). Normalize everything into a list of
  # `{source, dest}` tuples so downstream code only sees one shape.
  defp normalize_extra_artifacts(nil), do: {:ok, []}
  defp normalize_extra_artifacts([]), do: {:ok, []}

  defp normalize_extra_artifacts(list) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn entry, {:ok, acc} ->
      case normalize_extra_artifact_entry(entry) do
        {:ok, tuple} -> {:cont, {:ok, [tuple | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      err -> err
    end
  end

  defp normalize_extra_artifacts(other),
    do: {:error, {:invalid_extra_artifacts, other}}

  defp normalize_extra_artifact_entry(path) when is_binary(path), do: {:ok, {path, path}}

  defp normalize_extra_artifact_entry(%{source: src, dest: dst})
       when is_binary(src) and is_binary(dst),
       do: {:ok, {src, dst}}

  defp normalize_extra_artifact_entry(other),
    do: {:error, {:invalid_extra_artifact, other}}

  @default_prerelease_pattern ~r/-(rc|beta|alpha)(\.|$)/

  defp fetch_prerelease_pattern(tinfoil) do
    case Keyword.fetch(tinfoil, :prerelease_pattern) do
      :error -> {:ok, @default_prerelease_pattern}
      {:ok, %Regex{} = r} -> {:ok, r}
      {:ok, other} -> {:error, {:invalid_prerelease_pattern, other}}
    end
  end

  @valid_homebrew_auth [:token, :deploy_key]

  defp fetch_homebrew(tinfoil, project) do
    merged = merge_homebrew(Keyword.get(tinfoil, :homebrew, []), project)

    cond do
      not merged.enabled ->
        {:ok, merged}

      is_nil(merged.tap) or merged.tap == "" ->
        {:error, :homebrew_enabled_without_tap}

      not valid_tap_format?(merged.tap) ->
        {:error, {:invalid_homebrew_tap, merged.tap}}

      not valid_formula_name?(merged.formula_name) ->
        {:error, {:invalid_formula_name, merged.formula_name}}

      merged.auth not in @valid_homebrew_auth ->
        {:error, {:invalid_homebrew_auth, merged.auth}}

      true ->
        {:ok, merged}
    end
  end

  # Tap must be "owner/repo" format (typically owner/homebrew-name).
  defp valid_tap_format?(tap) when is_binary(tap) do
    Regex.match?(~r|^[a-zA-Z0-9_-]+/[a-zA-Z0-9_-]+$|, tap)
  end

  defp valid_tap_format?(_), do: false

  # Formula names must be valid Ruby identifiers (lowercase, underscores, hyphens).
  defp valid_formula_name?(name) when is_binary(name) do
    Regex.match?(~r/^[a-z][a-z0-9_-]*$/, name)
  end

  defp valid_formula_name?(_), do: false

  defp extract_license(project) do
    case get_in(project, [:package, :licenses]) do
      [first | _] -> first
      _ -> nil
    end
  end

  defp merge_github(user) do
    defaults = %{repo: nil, draft: false}

    defaults
    |> Map.merge(Map.new(user))
    |> Map.update!(:repo, fn
      nil -> infer_github_repo()
      repo -> repo
    end)
  end

  defp merge_homebrew(user, project) do
    defaults = %{
      enabled: false,
      tap: nil,
      formula_name: nil,
      auth: :token,
      token_secret: "HOMEBREW_TAP_TOKEN",
      deploy_key_secret: "HOMEBREW_TAP_DEPLOY_KEY"
    }

    merged = Map.merge(defaults, Map.new(user))

    formula_name =
      merged.formula_name ||
        project
        |> Keyword.fetch!(:app)
        |> to_string()

    %{merged | formula_name: formula_name}
  end

  defp merge_installer(user) do
    defaults = %{enabled: false, install_dir: "~/.local/bin"}
    Map.merge(defaults, Map.new(user))
  end

  @valid_scoop_auth [:token, :deploy_key]

  defp fetch_scoop(tinfoil, project) do
    merged = merge_scoop(Keyword.get(tinfoil, :scoop, []), project)

    cond do
      not merged.enabled ->
        {:ok, merged}

      is_nil(merged.bucket) or merged.bucket == "" ->
        {:error, :scoop_enabled_without_bucket}

      not valid_tap_format?(merged.bucket) ->
        {:error, {:invalid_scoop_bucket, merged.bucket}}

      not valid_scoop_manifest_name?(merged.manifest_name) ->
        {:error, {:invalid_scoop_manifest_name, merged.manifest_name}}

      merged.auth not in @valid_scoop_auth ->
        {:error, {:invalid_scoop_auth, merged.auth}}

      true ->
        {:ok, merged}
    end
  end

  # Scoop manifest names are just filenames -- keep them safe.
  defp valid_scoop_manifest_name?(name) when is_binary(name) do
    Regex.match?(~r/^[A-Za-z][A-Za-z0-9_-]*$/, name)
  end

  defp valid_scoop_manifest_name?(_), do: false

  defp merge_scoop(user, project) do
    defaults = %{
      enabled: false,
      bucket: nil,
      manifest_name: nil,
      auth: :token,
      token_secret: "SCOOP_BUCKET_TOKEN",
      deploy_key_secret: "SCOOP_BUCKET_DEPLOY_KEY"
    }

    merged = Map.merge(defaults, Map.new(user))

    manifest_name =
      merged.manifest_name ||
        project
        |> Keyword.fetch!(:app)
        |> to_string()

    %{merged | manifest_name: manifest_name}
  end

  defp fetch_ci(tinfoil) do
    ci = merge_ci(Keyword.get(tinfoil, :ci, []))

    with {:ok, source} <- macos_source(ci[:macos_source]),
         :ok <- verify_script(ci[:verify]),
         :ok <- runner_overrides(ci[:runners], :runners, &is_atom/1),
         :ok <- runner_overrides(ci[:verify_runners], :verify_runners, &is_binary/1) do
      {:ok, Map.put(ci, :macos_source, source)}
    end
  end

  defp macos_source(nil), do: {:ok, nil}

  defp macos_source(source) when is_list(source) do
    if Keyword.keyword?(source) do
      script = source[:script]
      prefix = Keyword.get(source, :prefix, "tinfoil-beam")

      if script_path?(script) and runner_label?(prefix) and not String.starts_with?(prefix, ".") do
        {:ok, %{script: script, prefix: prefix}}
      else
        {:error, {:invalid_ci_option, :macos_source}}
      end
    else
      {:error, {:invalid_ci_option, :macos_source}}
    end
  end

  defp macos_source(_), do: {:error, {:invalid_ci_option, :macos_source}}

  defp verify_script(nil), do: :ok

  defp verify_script(path) do
    if script_path?(path), do: :ok, else: {:error, {:invalid_ci_option, :verify}}
  end

  defp script_path?(path) when is_binary(path) do
    Path.type(path) == :relative and ".." not in Path.split(path) and
      Regex.match?(~r/\A[A-Za-z0-9_][A-Za-z0-9_\/.-]*\z/, path)
  end

  defp script_path?(_), do: false

  defp runner_overrides(nil, _key, _key_type), do: :ok

  defp runner_overrides(overrides, key, key_type) do
    if is_map(overrides) and
         Enum.all?(overrides, fn {name, label} ->
           key_type.(name) and runner_label?(label)
         end) do
      :ok
    else
      {:error, {:invalid_ci_option, key}}
    end
  end

  defp runner_label?(value) when is_binary(value),
    do: Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, value)

  defp runner_label?(_), do: false

  defp merge_ci(user) do
    defaults = %{
      provider: :github_actions,
      elixir_version: infer_elixir_version(),
      otp_version: infer_otp_version()
    }

    merged = Map.merge(defaults, Map.new(user))

    # The official Elixir image for Alpine builds, matching the pinned
    # versions unless the project names its own image.
    Map.put_new(
      merged,
      :alpine_image,
      "elixir:#{merged.elixir_version}-otp-#{merged.otp_version}-alpine"
    )
  end

  # The running Elixir version as "MAJOR.MINOR", for erlef/setup-beam.
  #
  # This deliberately does NOT read the project's `:elixir` requirement.
  # A requirement like `~> 1.17` is a compatibility statement about
  # consumers -- the oldest Elixir a library supports -- not a
  # declaration of what to build the release with. For a library the two
  # routinely differ by several minor versions.
  #
  # Taking the floor from the requirement while taking OTP from
  # `System.otp_release/0` produced pairs that existed nowhere: not on
  # the developer's machine, not at the project's floor, not in CI.
  # Elixir 1.17 + OTP 29 was the reported case, and setup-beam cannot
  # resolve it. Reading both from the running system keeps them
  # self-consistent by construction.
  #
  # Users who need a different pin set `ci: [elixir_version: ...]`
  # explicitly, which still wins over everything here.
  @fallback_elixir_version "1.19"

  defp infer_elixir_version do
    case Regex.run(~r/^(\d+\.\d+)/, System.version()) do
      [_, version] -> version
      _ -> @fallback_elixir_version
    end
  end

  # Read OTP major version from the running system. System.otp_release/0
  # returns a string like "28", which maps directly to erlef/setup-beam's
  # otp-version input.
  @fallback_otp_version "28"

  defp infer_otp_version do
    case System.otp_release() do
      rel when is_binary(rel) and rel != "" -> rel
      _ -> @fallback_otp_version
    end
  rescue
    _ -> @fallback_otp_version
  end

  @doc false
  @spec infer_github_repo() :: String.t() | nil
  def infer_github_repo do
    case System.cmd("git", ["remote", "get-url", "origin"], stderr_to_stdout: true) do
      {output, 0} ->
        output
        |> String.trim()
        |> parse_git_remote()

      _ ->
        nil
    end
  rescue
    ErlangError -> nil
  end

  defp parse_git_remote("git@github.com:" <> rest) do
    rest |> String.trim_trailing(".git") |> String.trim_trailing("/")
  end

  defp parse_git_remote("https://github.com/" <> rest) do
    rest |> String.trim_trailing(".git") |> String.trim_trailing("/")
  end

  defp parse_git_remote("ssh://git@github.com/" <> rest) do
    rest |> String.trim_trailing(".git") |> String.trim_trailing("/")
  end

  defp parse_git_remote(_), do: nil

  defp format_error(:missing_tinfoil_config),
    do: "no :tinfoil key found in mix.exs project/0"

  defp format_error(:tinfoil_config_not_keyword_list),
    do: ":tinfoil config in mix.exs must be a keyword list"

  defp format_error(:missing_targets),
    do: ":tinfoil config must include a :targets list"

  defp format_error(:empty_targets),
    do: ":tinfoil :targets list is empty; specify at least one target"

  defp format_error(:targets_not_a_list),
    do: ":tinfoil :targets must be a list of target atoms"

  defp format_error({:unknown_targets, bad}) do
    "unknown tinfoil targets: #{inspect(bad)}. " <>
      "Valid targets: #{inspect(Target.builtin())} (plus any :extra_targets you declare)"
  end

  defp format_error(:archive_name_not_string),
    do: ":tinfoil :archive_name must be a string template"

  defp format_error({:archive_name_missing_target_token, name}),
    do:
      ":tinfoil :archive_name #{inspect(name)} is missing the `{target}` token. " <>
        "Without it every target produces the same filename and archives collide."

  defp format_error({:invalid_archive_format, format}),
    do:
      ":tinfoil :archive_format #{inspect(format)} is not supported. " <>
        "Valid formats: #{inspect(@valid_archive_formats)}"

  defp format_error({:invalid_trigger, trigger}),
    do:
      ":tinfoil :trigger #{inspect(trigger)} is not supported. " <>
        "Valid triggers: #{inspect(@valid_triggers)}"

  defp format_error(:homebrew_enabled_without_tap),
    do:
      ":tinfoil :homebrew is enabled but :tap is missing or empty. " <>
        "Set `homebrew: [enabled: true, tap: \"owner/homebrew-tap\"]` or disable homebrew."

  defp format_error({:invalid_homebrew_tap, tap}),
    do:
      ":tinfoil :homebrew :tap #{inspect(tap)} is not valid. " <>
        "Expected \"owner/repo\" format (e.g. \"owner/homebrew-tap\")."

  defp format_error({:invalid_formula_name, name}),
    do:
      ":tinfoil :homebrew :formula_name #{inspect(name)} is not a valid Homebrew formula name. " <>
        "Use lowercase letters, digits, hyphens, and underscores (e.g. \"my-cli\")."

  defp format_error({:invalid_homebrew_auth, auth}),
    do:
      ":tinfoil :homebrew :auth #{inspect(auth)} is not supported. " <>
        "Valid values: #{inspect(@valid_homebrew_auth)}."

  defp format_error({:invalid_pack_option, key, value, expected}),
    do: ":tinfoil :#{key} #{inspect(value)} is not valid. Expected #{expected}."

  defp format_error({:extra_target_bad_toolchain, name, toolchain}),
    do:
      ":tinfoil :extra_targets #{inspect(name)} has toolchain #{inspect(toolchain)}. " <>
        "Valid toolchains: #{inspect(Target.toolchains())}."

  defp format_error({:extra_targets_not_map, v}),
    do: ":tinfoil :extra_targets must be a map, got: #{inspect(v)}"

  defp format_error({:extra_target_name_not_atom, name}),
    do: ":tinfoil :extra_targets key #{inspect(name)} must be an atom"

  defp format_error({:extra_target_shadows_builtin, name}),
    do:
      ":tinfoil :extra_targets #{inspect(name)} collides with a built-in target. " <>
        "Pick a different name or remove it."

  defp format_error({:extra_target_spec_not_map, name}),
    do: ":tinfoil :extra_targets #{inspect(name)} spec must be a map"

  defp format_error({:extra_target_missing_keys, name, missing}),
    do:
      ":tinfoil :extra_targets #{inspect(name)} is missing required keys: #{inspect(missing)}. " <>
        "Each extra target needs :runner, :triple, :archive_ext and :os_family " <>
        "(and optionally :toolchain)."

  defp format_error({:invalid_prerelease_pattern, value}),
    do:
      ":tinfoil :prerelease_pattern must be a Regex (e.g. ~r/-(rc|beta)/), got: #{inspect(value)}"

  defp format_error(:scoop_enabled_without_bucket),
    do:
      ":tinfoil :scoop is enabled but :bucket is missing or empty. " <>
        "Set `scoop: [enabled: true, bucket: \"owner/scoop-bucket\"]` or disable scoop."

  defp format_error({:invalid_scoop_bucket, bucket}),
    do:
      ":tinfoil :scoop :bucket #{inspect(bucket)} is not valid. " <>
        "Expected \"owner/repo\" format (e.g. \"owner/scoop-bucket\")."

  defp format_error({:invalid_scoop_manifest_name, name}),
    do:
      ":tinfoil :scoop :manifest_name #{inspect(name)} is not a valid Scoop manifest name. " <>
        "Use letters, digits, hyphens, and underscores starting with a letter."

  defp format_error({:invalid_scoop_auth, auth}),
    do:
      ":tinfoil :scoop :auth #{inspect(auth)} is not supported. " <>
        "Valid values: #{inspect(@valid_scoop_auth)}."

  defp format_error({:invalid_extra_artifacts, v}),
    do:
      ":tinfoil :extra_artifacts must be a list of path strings or " <>
        "%{source: ..., dest: ...} maps. Got: #{inspect(v)}"

  defp format_error({:invalid_extra_artifact, v}),
    do:
      "invalid :extra_artifacts entry: #{inspect(v)}. Each entry must be " <>
        "a path string or `%{source: \"...\", dest: \"...\"}`."

  defp format_error(other), do: "invalid tinfoil config: #{inspect(other)}"
end
