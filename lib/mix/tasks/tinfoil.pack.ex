defmodule Mix.Tasks.Tinfoil.Pack do
  @shortdoc "Assemble the release and pack it into one executable"

  @moduledoc """
  Pack this project's release into a single executable for the
  current machine.

  The task runs `mix release`, then hands the assembled release to the
  Tinfoil packer, which bundles it with ERTS and a small launcher. The
  release must include ERTS built for this machine (the Mix default).
  Run it once per target, on a matching machine. The packer does not
  cross-compile.

  ## Examples

      MIX_ENV=prod mix tinfoil.pack
      MIX_ENV=prod mix tinfoil.pack --entry MyCli.CLI -o dist/my_cli
      mix tinfoil.pack --release _build/prod/my_cli-0.1.0.tar.gz

  ## Flags

    * `--entry`        - module whose `main/1` receives the arguments
    * `--application`  - OTP application to start
    * `--service`      - `mix` or `relx`: run the release's foreground
                         boot command instead
    * `--output`, `-o` - executable path (default `dist/<release>`,
                         plus `.exe` on Windows)
    * `--name`         - release name (default: the first entry in
                         `:releases`, else the app name)
    * `--release`      - pack this assembled release directory or
                         tarball and skip `mix release`
    * `--skip-release` - skip `mix release` and pack
                         `_build/<env>/rel/<name>`

  ## Configuration

  The `:tinfoil` key in `mix.exs` can set the same choices:

      tinfoil: [
        start: [entry: MyCli.CLI],
        min_macos: "14.0",
        strip_debug: true,
        allow: ["/opt/vendor/lib"]
      ]

  `--entry`, `--application` and `--service` replace `:start`. See
  `Tinfoil.Packer.pack_args/4` for what each key does.
  """

  use Mix.Task

  alias Tinfoil.Packer

  @switches [
    entry: :string,
    application: :string,
    service: :string,
    output: :string,
    name: :string,
    release: :string,
    skip_release: :boolean
  ]

  @impl Mix.Task
  def run(argv) do
    {opts, _, _} = OptionParser.parse(argv, switches: @switches, aliases: [o: :output])
    project = Mix.Project.config()
    name = release_name(project, opts[:name])

    Mix.Task.run("tinfoil.install", [])

    release = opts[:release] || assemble(name, opts)
    output = opts[:output] || Path.join("dist", name <> Packer.exe_suffix())
    File.mkdir_p!(Path.dirname(Path.expand(output)))

    args = Packer.pack_args(release, output, pack_options(project, opts), Packer.host_os())

    case Packer.run(args) do
      0 -> Mix.shell().info([:green, "* packed ", :reset, output])
      status -> Mix.raise("tinfoil pack exited with status #{status}")
    end
  end

  @doc false
  def release_name(project, nil) do
    case Keyword.get(project, :releases, []) do
      [{name, _} | _] -> to_string(name)
      _ -> to_string(Keyword.fetch!(project, :app))
    end
  end

  def release_name(_project, name), do: name

  @doc false
  def pack_options(project, opts) do
    config = Keyword.get(project, :tinfoil, [])

    case cli_start(opts) do
      nil -> config
      start -> Keyword.put(config, :start, start)
    end
  end

  defp cli_start(opts) do
    case Keyword.take(opts, [:entry, :application, :service]) do
      [] -> nil
      [entry: mod] -> [entry: mod]
      [application: app] -> [application: app]
      [service: "mix"] -> [service: :mix]
      [service: "relx"] -> [service: :relx]
      [service: kind] -> Mix.raise("--service must be mix or relx, got #{inspect(kind)}")
      _ -> Mix.raise("pass only one of --entry, --application and --service")
    end
  end

  defp assemble(name, opts) do
    unless opts[:skip_release] do
      if Mix.env() != :prod do
        Mix.shell().info([
          :yellow,
          "warning: packing a #{Mix.env()} release. Use MIX_ENV=prod for an artifact you ship.",
          :reset
        ])
      end

      Mix.Task.run("release", [name, "--overwrite"])
    end

    path = Path.join([Mix.Project.build_path(), "rel", name])

    unless File.dir?(path) do
      Mix.raise("no assembled release at #{path}. Run `mix release #{name}` or pass --release.")
    end

    path
  end
end
