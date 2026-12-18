defmodule Tinfoil.BuildTest do
  # Sets TINFOIL_PACKER_PATH, so it cannot run alongside other tests.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO, only: [with_io: 1]

  alias Tinfoil.{Build, Config, Target}

  # Build.run emits progress via Mix.shell().info. with_io keeps that
  # noise out of the ExUnit output while still letting us assert on the
  # underlying return value.
  defp capture(fun) do
    {result, _output} = with_io(fun)
    result
  end

  defp build_config(tinfoil) do
    project = [
      app: :my_cli,
      version: "1.2.3",
      description: "A test CLI",
      package: [licenses: ["MIT"]],
      tinfoil: tinfoil
    ]

    {:ok, config} = Config.load(project)
    %{config | github: %{config.github | repo: "owner/my_cli"}}
  end

  # A shell script standing in for the packer. It logs its arguments and
  # writes the file named after --output, like the real packer does.
  defp fake_packer(tmp, status \\ 0) do
    log = Path.join(tmp, "packer.log")
    path = Path.join(tmp, "tinfoil")

    File.write!(path, """
    #!/bin/sh
    printf '%s\\n' "$@" > "$TINFOIL_FAKE_PACKER_LOG"
    while [ $# -gt 0 ]; do
      if [ "$1" = "--output" ]; then printf 'packed' > "$2"; fi
      shift
    done
    exit #{status}
    """)

    File.chmod!(path, 0o755)
    # The log path goes through the environment: tmp_dir paths keep
    # characters from the test name, which the script must not parse.
    System.put_env("TINFOIL_PACKER_PATH", path)
    System.put_env("TINFOIL_FAKE_PACKER_LOG", log)

    on_exit(fn ->
      System.delete_env("TINFOIL_PACKER_PATH")
      System.delete_env("TINFOIL_FAKE_PACKER_LOG")
    end)

    log
  end

  defp run_build(config, tmp, target) do
    release = Path.join(tmp, "rel/my_cli")
    File.mkdir_p!(release)

    capture(fn ->
      File.cd!(tmp, fn ->
        Build.run(config,
          target: target,
          skip_release: true,
          output_dir: "_tinfoil",
          release_path: release,
          stage_dir: Path.join(tmp, "stage")
        )
      end)
    end)
  end

  describe "run/2 with skip_release" do
    @tag :tmp_dir
    test "packs the release and archives the executable with a sha256", %{tmp_dir: tmp} do
      log = fake_packer(tmp)
      config = build_config(targets: [:darwin_arm64], start: [entry: MyCli.CLI])

      result = run_build(config, tmp, :darwin_arm64)

      assert result.target == :darwin_arm64
      assert result.binary == Path.join(tmp, "stage/my_cli")

      assert File.read!(log) |> String.split("\n", trim: true) ==
               ["pack", Path.join(tmp, "rel/my_cli"), "--output", result.binary] ++
                 ["--entry", "MyCli.CLI"]

      archive_path = Path.join([tmp, "_tinfoil", "my_cli-1.2.3-aarch64-apple-darwin.tar.gz"])
      assert File.exists?(archive_path)
      assert result.archive == "_tinfoil/my_cli-1.2.3-aarch64-apple-darwin.tar.gz"

      sidecar = archive_path <> ".sha256"
      assert File.read!(sidecar) =~ "my_cli-1.2.3-aarch64-apple-darwin.tar.gz"
      assert result.sha256 == String.slice(File.read!(sidecar), 0, 64)
    end

    @tag :tmp_dir
    test "Alpine targets allow the image library paths and strip debug info", %{tmp_dir: tmp} do
      log = fake_packer(tmp)
      config = build_config(targets: [:linux_x86_64], allow: ["/opt/vendor/lib"])

      run_build(config, tmp, :linux_x86_64)
      args = File.read!(log) |> String.split("\n", trim: true)

      assert Enum.drop(args, 4) ==
               ["--allow", "/lib", "--allow", "/usr/lib", "--allow", "/opt/vendor/lib"] ++
                 ["--strip-debug"]
    end

    @tag :tmp_dir
    test "raises when the packer fails", %{tmp_dir: tmp} do
      fake_packer(tmp, 2)
      config = build_config(targets: [:darwin_arm64])

      assert_raise RuntimeError, ~r/status 2/, fn -> run_build(config, tmp, :darwin_arm64) end
    end

    @tag :tmp_dir
    test "raises when no release is assembled", %{tmp_dir: tmp} do
      fake_packer(tmp)
      config = build_config(targets: [:darwin_arm64])

      capture(fn ->
        assert_raise RuntimeError, ~r/no assembled release/, fn ->
          Build.run(config,
            target: :darwin_arm64,
            skip_release: true,
            release_path: Path.join(tmp, "missing")
          )
        end
      end)
    end
  end

  describe "pack_options/2" do
    test "leaves setup-beam targets as configured" do
      config = build_config(targets: [:darwin_arm64], min_macos: "14.0")
      assert Build.pack_options(config, Target.spec!(:darwin_arm64)) == [min_macos: "14.0"]
    end

    test "an explicit strip_debug: false wins on Alpine" do
      config = build_config(targets: [:linux_arm64], strip_debug: false)
      assert Build.pack_options(config, Target.spec!(:linux_arm64))[:strip_debug] == false
    end
  end

  test "release_name/1 prefers the first release, then the app" do
    assert Build.release_name(app: :demo, releases: [cli: [], svc: []]) == "cli"
    assert Build.release_name(app: :demo) == "demo"
  end

  test "release_args/2 names the release only when :releases is declared" do
    assert Build.release_args([app: :demo, releases: [cli: []]], "cli") == ["cli", "--overwrite"]
    # Mix rejects a release name when the project has no :releases list.
    assert Build.release_args([app: :demo], "demo") == ["--overwrite"]
    assert Build.release_args([app: :demo, releases: []], "demo") == ["--overwrite"]
  end
end
