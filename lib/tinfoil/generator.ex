defmodule Tinfoil.Generator do
  @moduledoc """
  Renders tinfoil's EEx templates into the target project.

  The generator is the mechanical half of `mix tinfoil.init` and
  `mix tinfoil.generate`: it takes a `%Tinfoil.Config{}` and writes
  (or returns) the files that make up the generated release pipeline:

    * `.github/workflows/release.yml`
    * `scripts/install.sh`            (if installer enabled)
    * `.tinfoil/formula.rb.eex`       (if homebrew enabled)
  """

  alias Tinfoil.Config

  # Templates are compiled into this module at build time via
  # `EEx.function_from_file/5` — that's the only distribution shape
  # that's bulletproof across hex deps, path deps, packed releases, AND
  # local mix archives (archives only bundle ebin/, so neither a
  # source `lib/` path nor `priv/` would be available at runtime).
  #
  # We recompile this module when any template changes so edits during
  # development don't require a manual `touch`.
  @templates_dir Path.expand("../../priv/templates", __DIR__)
  @external_resource Path.join(@templates_dir, "release.yml.eex")
  @external_resource Path.join(@templates_dir, "formula.rb.eex")
  @external_resource Path.join(@templates_dir, "install.sh.eex")
  @external_resource Path.join(@templates_dir, "install.ps1.eex")
  @external_resource Path.join(@templates_dir, "scoop.json.eex")
  @external_resource Path.join(@templates_dir, "cli.ex.eex")

  require EEx

  EEx.function_from_file(
    :defp,
    :render_release_yml,
    Path.join(@templates_dir, "release.yml.eex"),
    [
      :assigns
    ]
  )

  EEx.function_from_file(:defp, :render_formula_rb, Path.join(@templates_dir, "formula.rb.eex"), [
    :assigns
  ])

  EEx.function_from_file(:defp, :render_install_sh, Path.join(@templates_dir, "install.sh.eex"), [
    :assigns
  ])

  EEx.function_from_file(
    :defp,
    :render_install_ps1,
    Path.join(@templates_dir, "install.ps1.eex"),
    [
      :assigns
    ]
  )

  EEx.function_from_file(:defp, :render_scoop_json, Path.join(@templates_dir, "scoop.json.eex"), [
    :assigns
  ])

  EEx.function_from_file(:defp, :render_cli_ex, Path.join(@templates_dir, "cli.ex.eex"), [
    :assigns
  ])

  @type generated :: %{path: Path.t(), contents: String.t(), executable: boolean()}

  @doc """
  Return the list of generated files as `{path, contents, executable?}`
  tuples relative to the project root, without touching the filesystem.
  """
  @spec render(Config.t()) :: [generated()]
  def render(%Config{} = config) do
    files = [
      %{
        path: ".github/workflows/release.yml",
        contents: render_workflow(config),
        executable: false
      }
    ]

    files =
      if config.homebrew.enabled do
        files ++
          [
            %{
              path: ".tinfoil/formula.rb.eex",
              contents: render_formula(config),
              executable: false
            }
          ]
      else
        files
      end

    files =
      if config.installer.enabled do
        files ++
          [
            %{
              path: "scripts/install.sh",
              contents: render_installer(config),
              executable: true
            },
            %{
              path: "scripts/install.ps1",
              contents: render_installer_powershell(config),
              # .ps1 doesn't need a Unix executable bit; PowerShell's
              # own execution policy gates whether it runs.
              executable: false
            }
          ]
      else
        files
      end

    files
  end

  @doc """
  Write all generated files into `root` (defaults to the current
  working directory). Returns `{written, skipped}` where each is a
  list of relative paths.

  Existing files are overwritten unless `force: false` is passed and
  the existing file differs from the generated contents (in which
  case it is skipped and reported).
  """
  @spec write!(Config.t(), keyword()) :: %{written: [Path.t()], skipped: [Path.t()]}
  def write!(%Config{} = config, opts \\ []) do
    root = Keyword.get(opts, :root, File.cwd!())
    force = Keyword.get(opts, :force, true)

    config
    |> render()
    |> Enum.reduce(%{written: [], skipped: []}, &write_one(&1, root, force, &2))
    |> Map.update!(:written, &Enum.reverse/1)
    |> Map.update!(:skipped, &Enum.reverse/1)
  end

  defp write_one(file, root, force, acc) do
    target = Path.join(root, file.path)
    File.mkdir_p!(Path.dirname(target))

    if skip?(target, force, file.contents) do
      %{acc | skipped: [file.path | acc.skipped]}
    else
      File.write!(target, file.contents)
      if file.executable, do: File.chmod!(target, 0o755)
      %{acc | written: [file.path | acc.written]}
    end
  end

  defp skip?(target, force, contents) do
    File.exists?(target) and not force and File.read!(target) != contents
  end

  ## ───────────── individual template renderers ─────────────

  @doc false
  @spec render_workflow(Config.t()) :: String.t()
  def render_workflow(%Config{} = config) do
    plan = Tinfoil.Plan.build(config)
    verify_runners = config.ci[:verify_runners] || %{}
    build_entries = Tinfoil.Plan.build_entries(plan)

    entries =
      Enum.map(build_entries, fn entry ->
        Map.put(entry, :verify_runner, Map.get(verify_runners, entry.runner, entry.runner))
      end)

    min_macos = Keyword.get(config.pack, :min_macos, "")
    [macos_major | _] = String.split(min_macos, ".")

    assigns = [
      tinfoil_version: tinfoil_version(),
      app: config.app,
      build_entries: entries,
      macos_cache_key: "macos" <> String.replace(macos_major, ~r/[^0-9]/, ""),
      min_macos: min_macos,
      ci: config.ci,
      trigger: config.trigger,
      attach: attach?(config.trigger),
      tag_flag: tag_flag(config.trigger),
      checkout_ref: checkout_ref(config.trigger),
      release_tag: release_tag(config.trigger),
      github: config.github,
      homebrew: config.homebrew,
      scoop: config.scoop,
      attestations: config.attestations
    ]

    String.trim_trailing(render_release_yml(assigns)) <> "\n"
  end

  # Whichever trigger is in play, the question the workflow needs
  # answered is "does something else own the GitHub Release?". Both
  # non-default triggers mean yes, so tinfoil uploads to it rather than
  # creating one.
  defp attach?(:tag_push), do: false
  defp attach?(_), do: true

  # For a `workflow_call` run the ref is the *caller's* -- usually the
  # branch release-please pushed to -- so GITHUB_REF_NAME is "main", not
  # the tag. Every task that needs the tag has to be told it explicitly.
  #
  # `inputs.tag` covers a direct call or dispatch; the
  # `github.event.release.tag_name` fallback covers being called from a
  # workflow that itself fired on a release event.
  @tag_expr "${{ inputs.tag || github.event.release.tag_name }}"
  @checkout_expr "${{ inputs.preview && github.sha || inputs.tag || github.event.release.tag_name }}"

  defp release_tag(:workflow_call), do: @tag_expr
  defp release_tag(_), do: nil

  defp tag_flag(:workflow_call), do: ~s( --tag "$TINFOIL_RELEASE_TAG")
  defp tag_flag(_), do: ""

  # Same reason: checkout would otherwise take the caller's ref and build
  # whatever is on that branch now, which is not necessarily the commit
  # the tag points at. An empty `ref:` is what actions/checkout already
  # defaults to, so the other triggers omit the key entirely.
  defp checkout_ref(:workflow_call), do: @checkout_expr
  defp checkout_ref(_), do: nil

  @doc false
  @spec render_formula(Config.t()) :: String.t()
  def render_formula(%Config{} = config) do
    repo = config.github.repo || "OWNER/REPO"

    assigns = [
      tinfoil_version: tinfoil_version(),
      app: config.app,
      formula_name: config.homebrew.formula_name,
      formula_class: formula_class(config.homebrew.formula_name),
      description: config.description || "#{config.app} CLI",
      homepage: config.homepage_url || "https://github.com/#{repo}",
      license: config.license || "MIT",
      base_url: "https://github.com/#{repo}/releases",
      targets: config.targets
    ]

    render_formula_rb(assigns)
  end

  @doc false
  @spec render_installer(Config.t()) :: String.t()
  def render_installer(%Config{} = config) do
    repo = config.github.repo || "OWNER/REPO"

    assigns = [
      tinfoil_version: tinfoil_version(),
      app: config.app,
      repo: repo,
      install_dir: config.installer.install_dir,
      raw_url: "https://raw.githubusercontent.com/#{repo}/main/scripts/install.sh"
    ]

    render_install_sh(assigns)
  end

  @doc false
  @spec render_installer_powershell(Config.t()) :: String.t()
  def render_installer_powershell(%Config{} = config) do
    repo = config.github.repo || "OWNER/REPO"

    assigns = [
      tinfoil_version: tinfoil_version(),
      app: config.app,
      repo: repo,
      install_dir: config.installer.install_dir,
      raw_ps_url: "https://raw.githubusercontent.com/#{repo}/main/scripts/install.ps1"
    ]

    render_install_ps1(assigns)
  end

  @doc false
  @spec render_scoop(keyword()) :: String.t()
  def render_scoop(assigns), do: render_scoop_json(assigns)

  @doc """
  Render a stub `lib/<app>/cli.ex` with the `main/1` that the packed
  executable calls (`start: [entry: <App>.CLI]`). Gives a fresh project
  something runnable before the user writes their real command tree.
  """
  @spec render_cli(atom()) :: String.t()
  def render_cli(app) when is_atom(app) do
    assigns = [
      app: app,
      app_module: app_module(app)
    ]

    render_cli_ex(assigns)
  end

  @doc """
  Return the CamelCase module name for an app atom (`:my_cli` -> `"MyCli"`).
  """
  @spec app_module(atom()) :: String.t()
  def app_module(app) when is_atom(app) do
    app
    |> Atom.to_string()
    |> Macro.camelize()
  end

  ## ───────────── internals ─────────────

  defp tinfoil_version do
    case Application.spec(:tinfoil, :vsn) do
      nil -> "dev"
      vsn -> to_string(vsn)
    end
  end

  # Turn "my_cli" / "my-cli" into "MyCli" for the formula class name.
  defp formula_class(name) do
    name
    |> to_string()
    |> String.split(~r/[-_]/)
    |> Enum.map_join("", &String.capitalize/1)
  end
end
