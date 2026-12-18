defmodule Tinfoil.Packer do
  @moduledoc """
  Installs and runs the prebuilt Tinfoil packer.

  The packer is a Rust program that turns an assembled BEAM release
  into one executable. It lives in this repository under `packer/` and
  is released as `packer-v*` tags. Each archive holds two files that
  must stay together: `tinfoil` and `tinfoil-launcher`.

  This module pins one packer version and the SHA-256 of each archive,
  the same way the `esbuild` and `tailwind` packages pin their
  binaries. `install/1` downloads the archive for the host into
  `_build/tinfoil-<version>/`, verifies it, and unpacks it. `run/2`
  calls the installed binary.

  Set `TINFOIL_PACKER_PATH` to the path of a `tinfoil` binary to skip
  the download, for example while working on the packer itself. Set
  `TINFOIL_PACKER_BASE_URL` to download from a mirror. The URL must
  serve the same archive names.
  """

  @version "0.1.0"
  @base_url "https://github.com/joshrotenberg/tinfoil/releases/download"

  # From checksums-sha256.txt of the packer-v0.1.0 release.
  @checksums %{
    "aarch64-apple-darwin" => "ca7ab5df200743d0124bf0589cb7bddd8bc2284dd7954ec0ce4a6eeef09cdc6a",
    "x86_64-apple-darwin" => "ea4a337ab3a1869b9d5e1216ebfd2cb2a7d231ec9badec9a7ac0cda4824bd6b7",
    "aarch64-unknown-linux-musl" =>
      "98a9eb97f8c67e19e2e50dd0f73e333a7460f28c9b16c988517980067e0ba310",
    "x86_64-unknown-linux-musl" =>
      "7713ad33f162ab22e8e7af7ff2ffc76ee794b3e5edb779d21ff54c156c0af1eb",
    "x86_64-pc-windows-msvc" => "52d080f869d59b91dac92bde3883d6425b41d31f5960c2fa9f85004761d53172"
  }

  @typedoc """
  Options for `install/1`. All of them exist for tests and mirrors.

    * `:version` - packer version (default: the pinned version)
    * `:triple` - target triple (default: `host_triple/0`)
    * `:checksums` - map of triple to SHA-256 (default: the pinned map)
    * `:dir` - install directory (default: `install_dir/1`)
    * `:base_url` - download base (default: `TINFOIL_PACKER_BASE_URL` or GitHub)
    * `:req_options` - extra options passed to `Req.get/2`
  """
  @type install_opts :: [
          version: String.t(),
          triple: String.t(),
          checksums: %{String.t() => String.t()},
          dir: Path.t(),
          base_url: String.t(),
          req_options: keyword()
        ]

  @doc "The pinned packer version."
  @spec version() :: String.t()
  def version, do: @version

  @doc "The pinned SHA-256 of each archive, by target triple."
  @spec checksums() :: %{String.t() => String.t()}
  def checksums, do: @checksums

  @doc """
  The target triple of the packer archive for this machine.

  Linux always maps to the musl archive. Its binaries are statically
  linked, so they also run on glibc hosts.
  """
  @spec host_triple() :: {:ok, String.t()} | {:error, String.t()}
  def host_triple do
    triple_for(:os.type(), to_string(:erlang.system_info(:system_architecture)))
  end

  @doc false
  @spec triple_for({atom(), atom()}, String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def triple_for({:unix, :darwin}, arch) do
    case cpu(arch) do
      :aarch64 -> {:ok, "aarch64-apple-darwin"}
      :x86_64 -> {:ok, "x86_64-apple-darwin"}
      _ -> unsupported(arch)
    end
  end

  def triple_for({:unix, :linux}, arch) do
    case cpu(arch) do
      :aarch64 -> {:ok, "aarch64-unknown-linux-musl"}
      :x86_64 -> {:ok, "x86_64-unknown-linux-musl"}
      _ -> unsupported(arch)
    end
  end

  def triple_for({:win32, _}, arch) do
    case cpu(arch) do
      :x86_64 -> {:ok, "x86_64-pc-windows-msvc"}
      _ -> unsupported(arch)
    end
  end

  def triple_for(_os, arch), do: unsupported(arch)

  defp cpu(arch) do
    cond do
      String.starts_with?(arch, "aarch64") or String.starts_with?(arch, "arm64") -> :aarch64
      String.starts_with?(arch, "x86_64") or String.starts_with?(arch, "amd64") -> :x86_64
      # Windows reports "win32" for 64-bit builds of OTP.
      arch == "win32" and :erlang.system_info(:wordsize) == 8 -> :x86_64
      true -> :unknown
    end
  end

  defp unsupported(arch),
    do:
      {:error,
       "no prebuilt Tinfoil packer for #{arch}. Set TINFOIL_PACKER_PATH to a local build."}

  @doc """
  The directory the pinned packer is installed into:
  `_build/tinfoil-<version>/`, beside the per-environment build directories.
  """
  @spec install_dir(String.t()) :: Path.t()
  def install_dir(version \\ @version) do
    Path.join(Path.dirname(Mix.Project.build_path()), "tinfoil-#{version}")
  end

  @doc """
  Path to the `tinfoil` binary that `run/2` calls.
  `TINFOIL_PACKER_PATH` wins when set.
  """
  @spec bin_path(Path.t()) :: Path.t()
  def bin_path(dir \\ install_dir()) do
    case System.get_env("TINFOIL_PACKER_PATH") do
      path when is_binary(path) and path != "" -> path
      _ -> Path.join(dir, "tinfoil" <> exe_suffix())
    end
  end

  @doc "True when both the packer and its launcher are present."
  @spec installed?(Path.t()) :: boolean()
  def installed?(dir \\ install_dir()) do
    case System.get_env("TINFOIL_PACKER_PATH") do
      path when is_binary(path) and path != "" ->
        File.regular?(path)

      _ ->
        File.regular?(Path.join(dir, "tinfoil" <> exe_suffix())) and
          File.regular?(Path.join(dir, "tinfoil-launcher" <> exe_suffix()))
    end
  end

  @doc """
  Download, verify, and unpack the packer archive. Returns the install
  directory. An existing install is replaced only after the new archive
  has been verified and unpacked.
  """
  @spec install(install_opts()) :: {:ok, Path.t()} | {:error, String.t()}
  def install(opts \\ []) do
    version = Keyword.get(opts, :version, @version)
    dir = Keyword.get(opts, :dir, install_dir(version))
    checksums = Keyword.get(opts, :checksums, @checksums)

    with {:ok, triple} <- fetch_triple(opts),
         {:ok, expected} <- fetch_checksum(checksums, triple),
         archive = archive_name(version, triple),
         {:ok, body} <- download(url(opts, version, archive), opts),
         :ok <- verify(body, expected, archive),
         :ok <- unpack(body, dir) do
      {:ok, dir}
    end
  end

  @doc "The archive file name for a version and triple."
  @spec archive_name(String.t(), String.t()) :: String.t()
  def archive_name(version, triple), do: "tinfoil-#{version}-#{triple}.tar.gz"

  defp fetch_triple(opts) do
    case Keyword.fetch(opts, :triple) do
      {:ok, triple} -> {:ok, triple}
      :error -> host_triple()
    end
  end

  defp fetch_checksum(checksums, triple) do
    case Map.fetch(checksums, triple) do
      {:ok, sha} -> {:ok, String.downcase(sha)}
      :error -> {:error, "no pinned checksum for the #{triple} packer archive"}
    end
  end

  defp url(opts, version, archive) do
    base =
      Keyword.get_lazy(opts, :base_url, fn ->
        System.get_env("TINFOIL_PACKER_BASE_URL") || @base_url
      end)

    "#{String.trim_trailing(base, "/")}/packer-v#{version}/#{archive}"
  end

  defp download(url, opts) do
    {:ok, _} = Application.ensure_all_started(:req)

    req_opts =
      [url: url, raw: true, retry: :transient, max_retries: 3]
      |> Keyword.merge(Keyword.get(opts, :req_options, []))

    case Req.get(req_opts) do
      {:ok, %Req.Response{status: 200, body: body}} when is_binary(body) ->
        {:ok, body}

      {:ok, %Req.Response{status: status}} ->
        {:error, "downloading #{url} failed with HTTP #{status}"}

      {:error, exception} ->
        {:error, "downloading #{url} failed: #{Exception.message(exception)}"}
    end
  end

  defp verify(body, expected, archive) do
    actual = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)

    if actual == expected do
      :ok
    else
      {:error, "checksum mismatch for #{archive}: expected #{expected}, got #{actual}"}
    end
  end

  defp unpack(body, dir) do
    staging = dir <> ".tmp-#{System.unique_integer([:positive])}"
    File.rm_rf!(staging)
    File.mkdir_p!(staging)

    try do
      case :erl_tar.extract({:binary, body}, [:compressed, {:cwd, String.to_charlist(staging)}]) do
        :ok ->
          finish_unpack(staging, dir)

        {:error, reason} ->
          {:error, "unpacking the packer archive failed: #{inspect(reason)}"}
      end
    after
      File.rm_rf(staging)
    end
  end

  defp finish_unpack(staging, dir) do
    bins = ["tinfoil" <> exe_suffix(), "tinfoil-launcher" <> exe_suffix()]

    case Enum.reject(bins, &File.regular?(Path.join(staging, &1))) do
      [] ->
        Enum.each(bins, &File.chmod!(Path.join(staging, &1), 0o755))
        File.rm_rf!(dir)
        File.mkdir_p!(Path.dirname(dir))
        File.rename!(staging, dir)
        :ok

      missing ->
        {:error, "the packer archive is missing #{Enum.join(missing, " and ")}"}
    end
  end

  @doc """
  Run the packer with `args`, streaming its output to the shell.
  Returns the exit status.
  """
  @spec run([String.t()], keyword()) :: non_neg_integer()
  def run(args, opts \\ []) do
    bin = Keyword.get_lazy(opts, :bin, &bin_path/0)
    {_, status} = System.cmd(bin, args, into: IO.stream(:stdio, :line), stderr_to_stdout: true)
    status
  end

  @doc """
  Build the argument list for `tinfoil pack`.

  `opts` takes the `:tinfoil` keys that shape the executable:

    * `:start` - one of `[entry: Module]`, `[application: :app]` or
      `[service: :mix | :relx]`. Omit it to let the packer start the
      OTP application that shares the release's name.
    * `:allow` - directories the packer may copy native libraries from
    * `:min_macos` - oldest macOS the bundle must support (macOS only)
    * `:strip_debug` - strip debug sections from `beam.smp` (Linux only)

  `os` is the host family, `:darwin`, `:linux` or `:windows`. Options
  that the packer only accepts on another OS are left out.
  """
  @spec pack_args(Path.t(), Path.t(), keyword(), :darwin | :linux | :windows) :: [String.t()]
  def pack_args(release, output, opts, os) do
    ["pack", release, "--output", output] ++
      start_args(Keyword.get(opts, :start, [])) ++
      Enum.flat_map(List.wrap(Keyword.get(opts, :allow, [])), &["--allow", to_string(&1)]) ++
      os_args(opts, os)
  end

  defp start_args([]), do: []
  defp start_args(entry: mod), do: ["--entry", module_name(mod)]
  defp start_args(application: app), do: ["--application", to_string(app)]
  defp start_args(service: kind) when kind in [:mix, :relx], do: ["--service", to_string(kind)]

  defp start_args(other) do
    raise ArgumentError,
          "invalid :start #{inspect(other)}. Use [entry: Module], [application: :app] " <>
            "or [service: :mix | :relx]."
  end

  defp module_name(mod) when is_binary(mod), do: mod

  defp module_name(mod) when is_atom(mod) do
    case Atom.to_string(mod) do
      "Elixir." <> name -> name
      name -> name
    end
  end

  defp os_args(opts, :darwin) do
    case Keyword.get(opts, :min_macos) do
      nil -> []
      version -> ["--min-macos", to_string(version)]
    end
  end

  defp os_args(opts, :linux) do
    if Keyword.get(opts, :strip_debug, false), do: ["--strip-debug"], else: []
  end

  defp os_args(_opts, :windows), do: []

  @doc "The host OS family as `pack_args/4` expects it."
  @spec host_os() :: :darwin | :linux | :windows
  def host_os do
    case :os.type() do
      {:unix, :darwin} -> :darwin
      {:win32, _} -> :windows
      _ -> :linux
    end
  end

  @doc false
  def exe_suffix do
    if match?({:win32, _}, :os.type()), do: ".exe", else: ""
  end
end
