defmodule Mix.Tasks.Tinfoil.PackTest do
  # Sets TINFOIL_PACKER_PATH, so it cannot run alongside other tests.
  use ExUnit.Case, async: false

  alias Mix.Tasks.Tinfoil.Pack

  describe "release_name/2" do
    test "prefers --name, then the first release, then the app" do
      assert Pack.release_name([app: :demo], "other") == "other"
      assert Pack.release_name([app: :demo, releases: [cli: [], svc: []]], nil) == "cli"
      assert Pack.release_name([app: :demo], nil) == "demo"
    end
  end

  describe "pack_options/2" do
    test "uses the :tinfoil config, with CLI start flags replacing :start" do
      project = [tinfoil: [start: [application: :demo], min_macos: "14.0"]]

      assert Pack.pack_options(project, []) == [start: [application: :demo], min_macos: "14.0"]

      assert Keyword.get(Pack.pack_options(project, entry: "Demo.CLI"), :start) == [
               entry: "Demo.CLI"
             ]

      assert Keyword.get(Pack.pack_options(project, service: "mix"), :start) == [service: :mix]
    end

    test "rejects conflicting or unknown start flags" do
      assert_raise Mix.Error, ~r/only one of/, fn ->
        Pack.pack_options([], entry: "A", application: "b")
      end

      assert_raise Mix.Error, ~r/mix or relx/, fn ->
        Pack.pack_options([], service: "systemd")
      end
    end
  end

  @tag :tmp_dir
  test "loads the download dependency when the pack task is already on the code path", %{
    tmp_dir: tmp
  } do
    File.write!(Path.join(tmp, "mix.exs"), """
    defmodule PackFixture.MixProject do
      use Mix.Project
      def project, do: [app: :pack_fixture, version: "0.1.0", deps: [{:req, path: "req"}]]
    end
    """)

    File.mkdir_p!(Path.join(tmp, "req/lib"))

    File.write!(Path.join(tmp, "req/mix.exs"), """
    defmodule ReqFixture.MixProject do
      use Mix.Project
      def project, do: [app: :req, version: "0.1.0"]
    end
    """)

    File.write!(Path.join(tmp, "req/lib/req.ex"), """
    defmodule Req.Response do
      defstruct [:status, :body]
    end

    defmodule Req do
      def get(_opts), do: {:ok, %Req.Response{status: 404}}
    end
    """)

    env = [
      {"MIX_ENV", "prod"},
      {"MIX_ARCHIVES", Path.join(tmp, "archives")},
      {"MIX_PATH", Path.dirname(:code.which(Pack))},
      {"TINFOIL_PACKER_PATH", nil},
      {"TINFOIL_PACKER_BASE_URL", "https://example.invalid"}
    ]

    {output, status} =
      System.cmd("mix", ["tinfoil.pack", "--release", "assembled"],
        cd: tmp,
        env: env,
        stderr_to_stdout: true
      )

    assert status == 1, output
    assert output =~ "failed with HTTP 404"
  end

  describe "run/1 with a local packer" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp} do
      log = Path.join(tmp, "args.log")
      packer = Path.join(tmp, "tinfoil")
      File.write!(packer, "#!/bin/sh\nprintf '%s\\n' \"$@\" > #{log}\nexit ${FAKE_STATUS:-0}\n")
      File.chmod!(packer, 0o755)

      System.put_env("TINFOIL_PACKER_PATH", packer)

      on_exit(fn ->
        System.delete_env("TINFOIL_PACKER_PATH")
        System.delete_env("FAKE_STATUS")
      end)

      Mix.shell(Mix.Shell.Process)
      on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

      %{log: log}
    end

    test "packs a given release with the start flag", %{tmp_dir: tmp, log: log} do
      output = Path.join(tmp, "dist/demo")
      Mix.Task.reenable("tinfoil.install")
      Pack.run(["--release", "rel/demo", "--entry", "Demo.CLI", "-o", output])

      assert File.read!(log) |> String.split("\n", trim: true) ==
               ["pack", "rel/demo", "--output", output, "--entry", "Demo.CLI"]

      assert File.dir?(Path.dirname(output))
      assert_received {:mix_shell, :info, ["* packed " <> _]}
    end

    test "raises when the packer fails", %{tmp_dir: tmp} do
      System.put_env("FAKE_STATUS", "3")
      Mix.Task.reenable("tinfoil.install")

      assert_raise Mix.Error, ~r/status 3/, fn ->
        Pack.run(["--release", "rel/demo", "-o", Path.join(tmp, "out")])
      end
    end
  end
end
