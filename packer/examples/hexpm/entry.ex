defmodule HexpmTinfoil.CLI do
  @moduledoc false

  # v0.3.10 only recognizes Burrito as a standalone executable. Keep its
  # standalone defaults in this fixture, outside the generic Rust launcher.
  def main(argv) do
    System.delete_env("__BURRITO")
    System.delete_env("__BURRITO_BIN_PATH")
    System.argv(standalone_args(argv))
    {:ok, _} = Application.ensure_all_started(:hexpm_mcp, :permanent)
    Process.sleep(:infinity)
  end

  defp standalone_args(["init" | args] = argv) do
    if option?(args, ["--binary"]),
      do: argv,
      else: ["init", "--binary", System.fetch_env!("TINFOIL_BIN_PATH") | args]
  end

  defp standalone_args(args) do
    if option?(args, ["--transport", "-t"]), do: args, else: ["--transport", "stdio" | args]
  end

  defp option?(args, names) do
    args
    |> Enum.take_while(&(&1 != "--"))
    |> Enum.any?(fn arg -> hd(String.split(arg, "=", parts: 2)) in names end)
  end
end
