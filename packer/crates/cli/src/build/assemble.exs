# Loaded from the CLI's private staging directory. Running a Mix task instead
# of "mix run" avoids starting the app or evaluating config/runtime.exs.
defmodule Mix.Tasks.Tinfoil.Assemble do
  use Mix.Task

  def run([stage, override, deps | names]) do
    config = Mix.Project.config()
    releases = Keyword.keys(config[:releases] || [])

    if names == [] and length(releases) > 1 and !config[:default_release] do
      Mix.raise("Multiple releases. Select one with --release NAME: #{Enum.join(releases, ", ")}")
    end

    if deps == "fetch" do
      locked = if File.regular?(config[:lockfile] || "mix.lock"), do: ["--check-locked"], else: []
      Mix.Task.run("deps.get", ["--only", "prod"] ++ locked)
    end

    root = Path.join(stage, "payload")
    Mix.Task.run("release", names ++ ["--path", root, "--overwrite", "--quiet"])

    # Read the release that was actually assembled, even if :path is configured
    # or the release and project app have different names.
    data = Path.join(root, "releases/start_erl.data")

    unless File.regular?(data),
      do: Mix.raise("Mix must assemble a release with ERTS in the requested staging directory")

    [_, version] = data |> File.read!() |> String.split()
    dir = Path.join([root, "releases", version])
    [rel] = dir |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".rel"))
    name = Path.rootname(rel, ".rel")
    entry = entry(root, config, override)
    File.write!(Path.join(stage, "result"), [name, "\n", entry])
  end

  defp entry(root, _config, "otp:" <> app = entry) do
    file = app_file(root, app) || Mix.raise("Missing --application #{app} in release")
    {_, spec, _} = read_app(file)

    unless spec[:mod],
      do: Mix.raise("Application #{app} has no OTP callback. Use --entry Module instead.")

    entry
  end

  defp entry(root, _config, module) when module != "", do: check_main(root, module)

  defp entry(root, config, "") do
    if module = get_in(config, [:escript, :main_module]) do
      if config[:language] == :erlang or
           not String.starts_with?(Atom.to_string(module), "Elixir.") do
        Mix.raise("Only Elixir escript main modules are supported by the Mix adapter")
      end

      main = check_main(root, inspect(module))

      case Keyword.get(config[:escript], :app, config[:app]) do
        nil ->
          main

        app ->
          unless app_file(root, app),
            do: Mix.raise("Missing escript application #{app} in release")

          "escript:#{app}:#{main}"
      end
    else
      # Only consider this project (or the included umbrella children). A
      # dependency exporting main/1 must never become the program by accident.
      apps = if config[:app], do: [config[:app]], else: Map.keys(Mix.Project.apps_paths())

      specs = for app <- apps, file = app_file(root, app), do: read_app(file)

      case for({app, spec, _} <- specs, spec[:mod], do: app) do
        [app] ->
          "otp:#{app}"

        [] ->
          infer_main(specs)

        apps ->
          Mix.raise("Select an OTP application with --application: #{Enum.join(apps, ", ")}")
      end
    end
  end

  defp read_app(file) do
    {:ok, [{:application, app, spec}]} = :file.consult(String.to_charlist(file))
    {app, spec, Path.dirname(file)}
  end

  defp app_file(root, app) do
    lib = Path.join(root, "lib")
    filename = "#{app}.app"

    Enum.find_value(File.ls!(lib), fn dir ->
      file = Path.join([lib, dir, "ebin", filename])
      if File.regular?(file), do: file
    end)
  end

  defp check_main(root, module) do
    lib = Path.join(root, "lib")

    if !Enum.any?(File.ls!(lib), fn app ->
         main?(Path.join([lib, app, "ebin", "Elixir.#{module}.beam"]))
       end),
       do: Mix.raise("Expected #{module}.main/1 in the assembled release")

    module
  end

  defp infer_main(specs) do
    candidates =
      for {_, spec, ebin} <- specs,
          module <- spec[:modules],
          String.starts_with?(Atom.to_string(module), "Elixir."),
          main?(Path.join(ebin, "#{module}.beam")),
          do: inspect(module)

    case candidates do
      [module] ->
        module

      [] ->
        Mix.raise(
          "No OTP callback or main/1 found. Add an application callback or a CLI module with main/1."
        )

      many ->
        Mix.raise("Multiple main/1 modules. Select one with --entry: #{Enum.join(many, ", ")}")
    end
  end

  # Inspect exports without loading the module or executing @on_load handlers.
  defp main?(path) do
    case :beam_lib.chunks(String.to_charlist(path), [:exports]) do
      {:ok, {_, [exports: exports]}} -> {:main, 1} in exports
      _ -> false
    end
  end
end

Mix.CLI.main()
