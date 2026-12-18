defmodule Tinfoil.PackerTest do
  use ExUnit.Case, async: true

  alias Tinfoil.Packer

  describe "triple_for/2" do
    test "maps each supported host to its archive" do
      assert Packer.triple_for({:unix, :darwin}, "aarch64-apple-darwin24.0.0") ==
               {:ok, "aarch64-apple-darwin"}

      assert Packer.triple_for({:unix, :darwin}, "x86_64-apple-darwin23.1.0") ==
               {:ok, "x86_64-apple-darwin"}

      assert Packer.triple_for({:unix, :linux}, "x86_64-pc-linux-gnu") ==
               {:ok, "x86_64-unknown-linux-musl"}

      assert Packer.triple_for({:unix, :linux}, "aarch64-unknown-linux-musl") ==
               {:ok, "aarch64-unknown-linux-musl"}

      assert Packer.triple_for({:win32, :nt}, "x86_64-pc-windows-msvc") ==
               {:ok, "x86_64-pc-windows-msvc"}
    end

    test "rejects hosts with no prebuilt archive" do
      assert {:error, msg} = Packer.triple_for({:unix, :linux}, "riscv64-unknown-linux-gnu")
      assert msg =~ "TINFOIL_PACKER_PATH"
      assert {:error, _} = Packer.triple_for({:unix, :freebsd}, "x86_64-unknown-freebsd14.0")
    end

    test "the host resolves to a pinned archive on CI machines" do
      assert {:ok, triple} = Packer.host_triple()
      assert Map.has_key?(Packer.checksums(), triple)
    end
  end

  describe "pack_args/4" do
    test "passes the release, output and an entry module" do
      assert Packer.pack_args("rel/demo", "dist/demo", [start: [entry: Demo.CLI]], :linux) ==
               ["pack", "rel/demo", "--output", "dist/demo", "--entry", "Demo.CLI"]
    end

    test "accepts an application, a service and Erlang module names" do
      assert ["pack", _, _, _, "--application", "demo"] =
               Packer.pack_args("r", "o", [start: [application: :demo]], :linux)

      assert ["pack", _, _, _, "--service", "relx"] =
               Packer.pack_args("r", "o", [start: [service: :relx]], :linux)

      assert ["pack", _, _, _, "--entry", "demo_cli"] =
               Packer.pack_args("r", "o", [start: [entry: :demo_cli]], :linux)
    end

    test "omits a start option so the packer picks the default" do
      assert Packer.pack_args("r", "o", [], :darwin) == ["pack", "r", "--output", "o"]
    end

    test "repeats --allow for each directory" do
      args = Packer.pack_args("r", "o", [allow: ["/opt/a", "/opt/b"]], :linux)
      assert Enum.take(args, -4) == ["--allow", "/opt/a", "--allow", "/opt/b"]
    end

    test "passes OS-specific flags only on the OS that accepts them" do
      opts = [min_macos: "14.0", strip_debug: true]

      assert Enum.take(Packer.pack_args("r", "o", opts, :darwin), -2) == ["--min-macos", "14.0"]
      assert List.last(Packer.pack_args("r", "o", opts, :linux)) == "--strip-debug"
      assert Packer.pack_args("r", "o", opts, :windows) == ["pack", "r", "--output", "o"]
    end

    test "rejects an unknown start" do
      assert_raise ArgumentError, ~r/invalid :start/, fn ->
        Packer.pack_args("r", "o", [start: [service: :systemd]], :linux)
      end
    end
  end

  describe "install/1" do
    @tag :tmp_dir
    test "downloads, verifies and unpacks both binaries", %{tmp_dir: tmp} do
      archive = fake_archive(["tinfoil", "tinfoil-launcher"])
      dir = Path.join(tmp, "tinfoil-9.9.9")

      assert {:ok, ^dir} = install(archive, dir, self())

      assert_received {:requested,
                       "/packer-v9.9.9/tinfoil-9.9.9-x86_64-unknown-linux-musl.tar.gz"}

      for bin <- ["tinfoil", "tinfoil-launcher"] do
        path = Path.join(dir, bin)
        assert File.read!(path) == "#!/bin/sh\necho #{bin}\n"
        assert Bitwise.band(File.stat!(path).mode, 0o111) != 0
      end
    end

    @tag :tmp_dir
    test "refuses an archive whose checksum does not match", %{tmp_dir: tmp} do
      dir = Path.join(tmp, "tinfoil-9.9.9")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "tinfoil"), "previous install")

      assert {:error, msg} =
               install(fake_archive(["tinfoil", "tinfoil-launcher"]), dir, self(),
                 checksum: String.duplicate("0", 64)
               )

      assert msg =~ "checksum mismatch"
      assert File.read!(Path.join(dir, "tinfoil")) == "previous install"
    end

    @tag :tmp_dir
    test "refuses an archive without the launcher", %{tmp_dir: tmp} do
      dir = Path.join(tmp, "tinfoil-9.9.9")
      assert {:error, msg} = install(fake_archive(["tinfoil"]), dir, self())
      assert msg =~ "missing tinfoil-launcher"
      refute File.exists?(dir)
    end

    @tag :tmp_dir
    test "reports an HTTP error", %{tmp_dir: tmp} do
      assert {:error, msg} =
               Packer.install(
                 version: "9.9.9",
                 triple: "x86_64-unknown-linux-musl",
                 checksums: %{"x86_64-unknown-linux-musl" => String.duplicate("0", 64)},
                 dir: Path.join(tmp, "d"),
                 base_url: "https://example.invalid",
                 req_options: [plug: fn conn -> Plug.Conn.send_resp(conn, 404, "") end]
               )

      assert msg =~ "HTTP 404"
    end

    test "refuses a triple with no pinned checksum" do
      assert {:error, msg} = Packer.install(triple: "sparc-sun-solaris", checksums: %{})
      assert msg =~ "no pinned checksum"
    end
  end

  test "pins a checksum for each of the five targets" do
    assert Map.keys(Packer.checksums()) |> Enum.sort() == [
             "aarch64-apple-darwin",
             "aarch64-unknown-linux-musl",
             "x86_64-apple-darwin",
             "x86_64-pc-windows-msvc",
             "x86_64-unknown-linux-musl"
           ]

    for {_, sha} <- Packer.checksums(), do: assert(sha =~ ~r/\A[0-9a-f]{64}\z/)
  end

  defp fake_archive(names) do
    files = for name <- names, do: {String.to_charlist(name), "#!/bin/sh\necho #{name}\n"}
    path = Path.join(System.tmp_dir!(), "tinfoil-fake-#{System.unique_integer([:positive])}.tgz")
    :ok = :erl_tar.create(String.to_charlist(path), files, [:compressed])
    body = File.read!(path)
    File.rm!(path)
    body
  end

  defp install(archive, dir, test_pid, opts \\ []) do
    sha =
      Keyword.get(opts, :checksum, :crypto.hash(:sha256, archive) |> Base.encode16(case: :lower))

    Packer.install(
      version: "9.9.9",
      triple: "x86_64-unknown-linux-musl",
      checksums: %{"x86_64-unknown-linux-musl" => sha},
      dir: dir,
      base_url: "https://example.invalid",
      req_options: [
        plug: fn conn ->
          send(test_pid, {:requested, conn.request_path})
          Plug.Conn.send_resp(conn, 200, archive)
        end
      ]
    )
  end
end
