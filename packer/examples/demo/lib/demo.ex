defmodule Demo.CLI do
  def main(args), do: System.halt(run(args))

  defp run(["echo" | args]) do
    Enum.each(args, &IO.puts("arg=#{&1}"))
    0
  end

  defp run(["info"]) do
    IO.puts("root=#{:code.root_dir()}")
    IO.puts("otp=#{:erlang.system_info(:otp_release)}")
    0
  end

  defp run(["exit", status]) do
    case Integer.parse(status) do
      {code, ""} when code in 0..255 -> code
      _ -> usage()
    end
  end

  defp run(["stdin"]) do
    case IO.read(:stdio, :line) do
      :eof -> 0
      {:error, _} -> 1
      line -> IO.write(line) && 0
    end
  end

  defp run(_), do: usage()

  defp usage do
    IO.puts(:stderr, "usage: demo echo [args...] | info | exit STATUS | stdin")
    64
  end
end
