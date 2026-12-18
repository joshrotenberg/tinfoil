defmodule RustlerDemo.Native do
  use Rustler, otp_app: :rustler_demo

  def answer(), do: :erlang.nif_error(:nif_not_loaded)
end

defmodule RustlerDemo.CLI do
  def main([]) do
    42 = RustlerDemo.Native.answer()
    IO.puts("rustler=42")
  end
end
