defmodule Mix.Tasks.Tinfoil.Install do
  @shortdoc "Download the pinned Tinfoil packer for this machine"

  @moduledoc """
  Download the prebuilt Tinfoil packer that this version of tinfoil
  pins, verify its SHA-256, and unpack it into `_build/tinfoil-<version>/`.

  `mix tinfoil.pack` calls this for you. Run it on its own in CI to
  fetch the packer before the build, or to cache `_build/tinfoil-*`.

  ## Examples

      mix tinfoil.install
      mix tinfoil.install --force

  ## Flags

    * `--force` - download again even if the packer is installed

  When `TINFOIL_PACKER_PATH` is set, nothing is downloaded and the
  task checks that the file exists.
  """

  use Mix.Task

  alias Tinfoil.Packer

  @impl Mix.Task
  def run(argv) do
    {opts, _, _} = OptionParser.parse(argv, switches: [force: :boolean])

    cond do
      local_path() ->
        check_local(local_path())

      Packer.installed?() and not Keyword.get(opts, :force, false) ->
        :ok

      true ->
        install()
    end
  end

  defp local_path do
    case System.get_env("TINFOIL_PACKER_PATH") do
      path when is_binary(path) and path != "" -> path
      _ -> nil
    end
  end

  defp check_local(path) do
    if File.regular?(path) do
      Mix.shell().info("* using the packer at #{path} (TINFOIL_PACKER_PATH)")
    else
      Mix.raise("TINFOIL_PACKER_PATH is #{path}, but no file is there")
    end
  end

  defp install do
    # When Mix finds this task in an archive, the project's dependencies
    # may not be loaded yet. The download uses the project's copy of Req.
    Mix.Task.run("deps.loadpaths")
    Mix.shell().info("* downloading the Tinfoil packer #{Packer.version()}")

    case Packer.install() do
      {:ok, dir} -> Mix.shell().info([:green, "* installed ", :reset, dir])
      {:error, message} -> Mix.raise(message)
    end
  end
end
