defmodule Tinfoil.GeneratorTest do
  use ExUnit.Case, async: true

  alias Tinfoil.{Config, Generator}

  defp build_config(extra \\ []) do
    project = [
      app: :my_cli,
      version: "1.2.3",
      description: "A test CLI",
      homepage_url: "https://example.com/my_cli",
      package: [licenses: ["MIT"]],
      tinfoil:
        Keyword.merge(
          [targets: [:darwin_arm64, :darwin_x86_64, :linux_x86_64, :linux_arm64]],
          extra
        )
    ]

    {:ok, config} = Config.load(project)
    # Force a repo so generators don't call git.
    %{config | github: %{config.github | repo: "owner/my_cli"}}
  end

  describe "render/1" do
    test "emits just the workflow when homebrew and installer are disabled" do
      files = Generator.render(build_config())
      paths = Enum.map(files, & &1.path)

      assert paths == [".github/workflows/release.yml"]
    end

    test "emits homebrew files when homebrew is enabled" do
      config = build_config(homebrew: [enabled: true, tap: "owner/homebrew-tap"])
      paths = config |> Generator.render() |> Enum.map(& &1.path)

      assert ".tinfoil/formula.rb.eex" in paths
      assert ".github/workflows/release.yml" in paths
      # The bash update-homebrew.sh was absorbed into mix tinfoil.homebrew.
      refute "scripts/update-homebrew.sh" in paths
    end

    test "emits both installer scripts when installer is enabled" do
      config = build_config(installer: [enabled: true])
      paths = config |> Generator.render() |> Enum.map(& &1.path)

      assert "scripts/install.sh" in paths
      assert "scripts/install.ps1" in paths
    end

    test "install.sh is executable; install.ps1 is not" do
      config =
        build_config(
          installer: [enabled: true],
          homebrew: [enabled: true, tap: "owner/tap"]
        )

      files = Generator.render(config)
      sh = Enum.find(files, &(&1.path == "scripts/install.sh"))
      ps1 = Enum.find(files, &(&1.path == "scripts/install.ps1"))
      workflow = Enum.find(files, &(&1.path == ".github/workflows/release.yml"))

      assert sh.executable
      refute ps1.executable
      refute workflow.executable
    end
  end

  describe "workflow rendering" do
    test "workflow includes every configured target" do
      yaml = build_config() |> Generator.render_workflow()

      # Triples no longer appear in the matrix — that lookup happens inside
      # `mix tinfoil.build`. The matrix just carries target atoms + runners.
      assert yaml =~ "id: darwin_arm64"
      assert yaml =~ "id: darwin_x86_64"
      assert yaml =~ "id: linux_x86_64"
      assert yaml =~ "id: linux_arm64"
      assert yaml =~ "runner: macos-15\n"
      assert yaml =~ "runner: macos-15-intel"
      assert yaml =~ "runner: ubuntu-24.04\n"
      assert yaml =~ "runner: ubuntu-24.04-arm"
    end

    test "Linux targets build inside the Elixir Alpine image" do
      yaml = build_config() |> Generator.render_workflow()

      assert yaml =~ "toolchain: alpine"
      assert yaml =~ "toolchain: setup_beam"
      assert yaml =~ "if: matrix.toolchain == 'alpine'"
      assert yaml =~ ~r/elixir:\d+\.\d+-otp-\d+-alpine sh -euc/
      assert yaml =~ "apk add --no-cache binutils build-base git patchelf"
      refute yaml =~ "zig"
    end

    test "ci alpine_image overrides the Alpine build image" do
      yaml =
        build_config(ci: [alpine_image: "hexpm/elixir:1.18.4-erlang-27.3-alpine-3.21.3"])
        |> Generator.render_workflow()

      assert yaml =~ "hexpm/elixir:1.18.4-erlang-27.3-alpine-3.21.3 sh -euc"
    end

    test "workflow includes attestations step + permissions by default" do
      yaml = build_config() |> Generator.render_workflow()

      assert yaml =~ "id-token: write"
      assert yaml =~ "attestations: write"
      assert yaml =~ ~r|actions/attest-build-provenance@[0-9a-f]{40} # v2|
      assert yaml =~ "subject-path: _tinfoil/*.tar.gz, _tinfoil/*.zip"
    end

    test "attestations: false removes the step + the write permissions" do
      yaml = build_config(attestations: false) |> Generator.render_workflow()

      refute yaml =~ "id-token: write"
      refute yaml =~ "attestations: write"
      refute yaml =~ "attest-build-provenance"
    end

    test "single_runner_per_os keeps targets on different runners apart" do
      yaml =
        build_config(single_runner_per_os: true)
        |> Generator.render_workflow()

      # Every built-in target has its own native runner, so nothing merges.
      assert yaml =~ "id: darwin_arm64"
      assert yaml =~ "id: darwin_x86_64"
      assert yaml =~ ~s(targets: "linux_arm64")
    end

    test "workflow respects configured tool versions" do
      yaml =
        build_config(ci: [elixir_version: "1.17", otp_version: "27"])
        |> Generator.render_workflow()

      assert yaml =~ ~s(elixir-version: "1.17")
      assert yaml =~ ~s(otp-version: "27")
      assert yaml =~ "elixir:1.17-otp-27-alpine"
    end

    test "workflow triggers on tag push by default and creates the release" do
      yaml = build_config() |> Generator.render_workflow()

      assert yaml =~ "on:\n  push:\n    tags: [\"v*\"]"
      refute yaml =~ "release:\n    types: [published]"
      assert yaml =~ "run: mix tinfoil.publish --input-dir artifacts"
      refute yaml =~ "--attach"
      assert yaml =~ "name: Publish GitHub Release"
    end

    test "workflow triggers on release published and attaches when configured" do
      yaml = build_config(trigger: :release_published) |> Generator.render_workflow()

      assert yaml =~ "on:\n  release:\n    types: [published]"
      refute yaml =~ "push:\n    tags:"
      assert yaml =~ "run: mix tinfoil.publish --input-dir artifacts --attach"
      assert yaml =~ "name: Attach assets to GitHub Release"
    end

    test "attach mode drops --draft, which it would never apply" do
      yaml =
        build_config(trigger: :release_published, github: [draft: true])
        |> Generator.render_workflow()

      assert yaml =~ "--attach"
      refute yaml =~ "--draft"
    end

    test "tag push mode still honors the draft flag" do
      yaml = build_config(github: [draft: true]) |> Generator.render_workflow()

      assert yaml =~ "--draft"
      refute yaml =~ "--attach"
    end

    test "workflow_call trigger emits a reusable workflow with a tag input" do
      yaml = build_config(trigger: :workflow_call) |> Generator.render_workflow()

      assert yaml =~ "workflow_call:"
      # Dispatch alongside it makes a failed release re-runnable without
      # retagging.
      assert yaml =~ "workflow_dispatch:"
      refute yaml =~ "push:\n    tags:"
      refute yaml =~ "release:\n    types:"
    end

    test "workflow_call attaches, since release-please already made the release" do
      yaml = build_config(trigger: :workflow_call) |> Generator.render_workflow()

      assert yaml =~ "--attach"
      assert yaml =~ "name: Attach assets to GitHub Release"

      assert length(Regex.scan(~r/publish_draft:\n.*\n +type: boolean\n +default: false/, yaml)) ==
               2

      assert yaml =~ "inputs.publish_draft && '--promote' || ''"
      assert yaml =~ "group: tinfoil-release-publish\n      queue: max"
    end

    test "source toolchain and a separate smoke matrix gate both release and preview" do
      yaml =
        build_config(
          trigger: :workflow_call,
          min_macos: "14.0",
          ci: [
            macos_source: [script: "scripts/build_otp.sh", prefix: "project-beam"],
            runners: %{darwin_arm64: "macos-26"},
            verify_runners: %{"macos-26" => "macos-15"},
            verify: "scripts/smoke.sh"
          ]
        )
        |> Generator.render_workflow()

      assert yaml =~ "runner: macos-26\n            toolchain: macos_source"
      assert yaml =~ "TINFOIL_MACOS_PREFIX: ${{ runner.temp }}/project-beam"
      assert yaml =~ ~s(run: bash "$TINFOIL_MACOS_SOURCE" "$TINFOIL_MACOS_PREFIX")
      assert yaml =~ "verify:\n    name: Verify"
      assert yaml =~ "targets: \"darwin_arm64\"\n            runner: macos-15"
      assert yaml =~ ~s(run: bash "$TINFOIL_VERIFY_SCRIPT" assets)
      assert length(Regex.scan(~r/needs: verify/, yaml)) == 2

      [preview, release] =
        yaml |> String.split("\n  preview:\n") |> List.last() |> String.split("\n  release:\n")

      assert preview =~ "--dry-run --require-all"
      refute preview =~ "GITHUB_TOKEN"
      refute preview =~ "contents: write"
      assert release =~ "if: ${{ !inputs.preview }}"
    end

    test "workflow_call passes the tag explicitly to every task that needs it" do
      # GITHUB_REF_NAME is the *caller's* ref on a workflow_call run, so
      # none of these can infer the tag from the environment.
      yaml =
        build_config(
          trigger: :workflow_call,
          homebrew: [enabled: true, tap: "me/homebrew-tap"],
          scoop: [enabled: true, bucket: "me/scoop-bucket"]
        )
        |> Generator.render_workflow()

      for task <- ["tinfoil.build", "tinfoil.publish", "tinfoil.homebrew", "tinfoil.scoop"] do
        assert yaml =~ ~r/mix #{Regex.escape(task)} [^\n]*--tag "\$TINFOIL_RELEASE_TAG"/,
               "#{task} should be given an explicit --tag"
      end

      assert yaml =~ "TINFOIL_RELEASE_TAG: ${{ inputs.tag || github.event.release.tag_name }}"
      assert yaml =~ "-e TINFOIL_RELEASE_TAG"
    end

    # #116: build was the one task left reading GITHUB_REF_NAME, and it runs
    # first, so every matrix job failed its version check against the
    # caller's branch before the release was ever built.
    test "workflow_call gives the build step the tag its version check needs" do
      yaml = build_config(trigger: :workflow_call) |> Generator.render_workflow()

      assert yaml =~
               ~s(mix tinfoil.build --target "$target" --tag "$TINFOIL_RELEASE_TAG")
    end

    test "other triggers leave the build step reading the ref" do
      for trigger <- [:tag_push, :release_published] do
        yaml = build_config(trigger: trigger) |> Generator.render_workflow()

        assert yaml =~ ~s(mix tinfoil.build --target "$target"\n),
               "#{trigger} should not pass --tag to the build"
      end
    end

    test "workflow_call checks out the tag, not the caller's branch" do
      yaml = build_config(trigger: :workflow_call) |> Generator.render_workflow()

      checkouts = yaml |> String.split("\n") |> Enum.count(&(&1 =~ "actions/checkout@"))

      refs =
        yaml
        |> String.split("\n")
        |> Enum.count(&(&1 =~ ~r/ref: "\$\{\{ inputs.preview && github.sha \|\| inputs.tag/))

      assert checkouts > 0
      assert refs == checkouts, "every checkout should pin the tag ref"
    end

    test "other triggers leave checkout on its default ref" do
      for trigger <- [:tag_push, :release_published] do
        yaml = build_config(trigger: trigger) |> Generator.render_workflow()

        refute yaml =~ "ref: \"${{ inputs.tag",
               "#{trigger} should not pin a checkout ref"

        refute yaml =~ "--tag ", "#{trigger} resolves the tag from GITHUB_REF_NAME"
      end
    end

    test "workflow omits homebrew job when disabled" do
      yaml = build_config() |> Generator.render_workflow()
      refute yaml =~ "homebrew:"
      refute yaml =~ "HOMEBREW_TAP_TOKEN"
    end

    test "workflow includes homebrew job with token auth by default" do
      yaml =
        build_config(homebrew: [enabled: true, tap: "owner/homebrew-tap"])
        |> Generator.render_workflow()

      assert yaml =~ "homebrew:"
      assert yaml =~ "HOMEBREW_TAP_TOKEN"
      assert yaml =~ "mix tinfoil.homebrew --input-dir artifacts"
      refute yaml =~ "webfactory/ssh-agent"
    end

    test "workflow includes a scoop job when scoop is enabled" do
      yaml =
        build_config(
          scoop: [enabled: true, bucket: "owner/scoop-bucket", manifest_name: "my_cli"]
        )
        |> Generator.render_workflow()

      assert yaml =~ "scoop:"
      assert yaml =~ "SCOOP_BUCKET_TOKEN"
      assert yaml =~ "mix tinfoil.scoop --input-dir artifacts"
    end

    test "package jobs carry no hardcoded prerelease guard (honored by the task instead)" do
      yaml =
        build_config(
          homebrew: [enabled: true, tap: "owner/homebrew-tap"],
          scoop: [enabled: true, bucket: "owner/scoop-bucket", manifest_name: "my_cli"]
        )
        |> Generator.render_workflow()

      # The prerelease decision now lives in mix tinfoil.homebrew/scoop,
      # which consults the configured :prerelease_pattern. A static
      # `if: !contains(github.ref_name, '-rc')` guard would silently
      # ignore a custom pattern, so it must not be regenerated.
      refute yaml =~ "contains(github.ref_name"
      refute yaml =~ "-rc"
      refute yaml =~ "-beta"
      refute yaml =~ "-alpha"
    end

    test "workflow omits scoop job when scoop is disabled" do
      yaml = build_config() |> Generator.render_workflow()

      refute yaml =~ "Update Scoop bucket"
      refute yaml =~ "SCOOP_BUCKET_TOKEN"
    end

    test "workflow uses deploy key auth when configured" do
      yaml =
        build_config(homebrew: [enabled: true, tap: "owner/homebrew-tap", auth: :deploy_key])
        |> Generator.render_workflow()

      assert yaml =~ "webfactory/ssh-agent"
      assert yaml =~ "HOMEBREW_TAP_DEPLOY_KEY"
      refute yaml =~ "HOMEBREW_TAP_TOKEN"
    end

    test "workflow respects custom token_secret + deploy_key_secret names" do
      token_yaml =
        build_config(
          homebrew: [
            enabled: true,
            tap: "owner/tap",
            auth: :token,
            token_secret: "COMMITTER_TOKEN"
          ]
        )
        |> Generator.render_workflow()

      # Env var name the mix task reads is fixed; only the secret reference
      # mapped into it is configurable.
      assert token_yaml =~ "HOMEBREW_TAP_TOKEN: ${{ secrets.COMMITTER_TOKEN }}"
      refute token_yaml =~ "secrets.HOMEBREW_TAP_TOKEN"

      key_yaml =
        build_config(
          homebrew: [
            enabled: true,
            tap: "owner/tap",
            auth: :deploy_key,
            deploy_key_secret: "TAP_DEPLOY_KEY"
          ]
        )
        |> Generator.render_workflow()

      assert key_yaml =~ "ssh-private-key: ${{ secrets.TAP_DEPLOY_KEY }}"
      refute key_yaml =~ "secrets.HOMEBREW_TAP_DEPLOY_KEY"
    end

    test "workflow delegates build to mix tinfoil.build" do
      yaml = build_config() |> Generator.render_workflow()

      assert yaml =~ ~S(mix tinfoil.build --target "$target")
      assert yaml =~ "for target in"
      assert yaml =~ ~S(tr ',' ' ')
      refute yaml =~ "BURRITO"
      refute yaml =~ "burrito"
    end

    test "workflow delegates publish to mix tinfoil.publish with GITHUB_TOKEN" do
      yaml = build_config() |> Generator.render_workflow()

      assert yaml =~ "mix tinfoil.publish --input-dir artifacts"
      assert yaml =~ "GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}"
      assert yaml =~ "\npermissions:\n  contents: read\n"
      assert yaml =~ "\n    permissions:\n      contents: write\n    concurrency:"
      refute yaml =~ "softprops/action-gh-release"
    end

    test "release workflows build from fresh dependencies and toolchains" do
      for trigger <- [:tag_push, :release_published, :workflow_call] do
        yaml =
          build_config(
            trigger: trigger,
            ci: [macos_source: [script: "scripts/build_otp.sh", prefix: "project-beam"]]
          )
          |> Generator.render_workflow()

        refute yaml =~ "actions/cache"
        refute yaml =~ "cache-hit"
        assert yaml =~ "mix deps.get"
        assert yaml =~ ~s(run: bash "$TINFOIL_MACOS_SOURCE" "$TINFOIL_MACOS_PREFIX")
      end
    end

    test "workflow adds --draft when github.draft is true" do
      yaml =
        build_config(
          targets: [:darwin_arm64],
          github: [draft: true]
        )
        |> Generator.render_workflow()

      assert yaml =~ "mix tinfoil.publish --input-dir artifacts --draft"
    end
  end

  describe "formula rendering" do
    test "renders a Homebrew formula with placeholders" do
      rb =
        build_config(homebrew: [enabled: true, tap: "owner/homebrew-tap"])
        |> Generator.render_formula()

      assert rb =~ ~s(class MyCli < Formula)
      assert rb =~ ~s(desc "A test CLI")
      assert rb =~ ~s(homepage "https://example.com/my_cli")
      assert rb =~ ~s(license "MIT")
      assert rb =~ "__VERSION__"
      assert rb =~ "__SHA256_DARWIN_ARM64__"
      assert rb =~ "__SHA256_LINUX_X86_64__"
      assert rb =~ "on_macos do"
      assert rb =~ "on_linux do"
      assert rb =~ ~s(bin.install "my_cli")
    end

    test "only emits blocks for configured targets" do
      config =
        build_config(
          targets: [:darwin_arm64, :linux_x86_64],
          homebrew: [enabled: true, tap: "owner/homebrew-tap"]
        )

      rb = Generator.render_formula(config)

      assert rb =~ "on_macos do"
      assert rb =~ "on_linux do"
      assert rb =~ "__SHA256_DARWIN_ARM64__"
      assert rb =~ "__SHA256_LINUX_X86_64__"
      refute rb =~ "__SHA256_DARWIN_X86_64__"
      refute rb =~ "__SHA256_LINUX_ARM64__"
    end
  end

  describe "cli rendering" do
    test "renders a CLI module with a main/1 entry point" do
      code = Generator.render_cli(:my_cli)

      assert code =~ "defmodule MyCli.CLI do"
      assert code =~ "def main(argv)"
      refute code =~ "Burrito"
      assert {:ok, _ast} = Code.string_to_quoted(code)
    end

    test "snake_case app atoms become CamelCase module prefixes" do
      assert Generator.app_module(:my_cli) == "MyCli"
      assert Generator.app_module(:cool_app) == "CoolApp"
      assert Generator.app_module(:single) == "Single"
    end
  end

  describe "installer rendering" do
    test "renders install.sh referencing the configured repo" do
      sh =
        build_config(installer: [enabled: true])
        |> Generator.render_installer()

      assert sh =~ ~s(APP="my_cli")
      assert sh =~ ~s(REPO="owner/my_cli")
      assert sh =~ ~s(DEFAULT_INSTALL_DIR="~/.local/bin")
    end

    @tag :tmp_dir
    test "installs to the default location under HOME", %{tmp_dir: tmp} do
      config = build_config(installer: [enabled: true])
      Generator.write!(config, root: tmp)

      {:ok, triple} = Tinfoil.Packer.host_triple()
      artifact = Path.join(tmp, "my_cli")
      File.write!(artifact, "#!/bin/sh\n")
      archive = Tinfoil.Archive.tar_gz(artifact, :my_cli, "my_cli-1.2.3-#{triple}", tmp)
      {_, checksum} = Tinfoil.Archive.sha256(archive)
      File.rename!(checksum, Path.join(tmp, "checksums-sha256.txt"))

      curl = Path.join(tmp, "curl")

      File.write!(curl, """
      #!/bin/sh
      case "$#" in
        2) printf '%s\\n' '{"tag_name":"v1.2.3"}' ;;
        4) cp "$FIXTURE_DIR/${4##*/}" "$3" ;;
        *) exit 1 ;;
      esac
      """)

      File.chmod!(curl, 0o755)
      home = Path.join(tmp, "home")

      env = [
        {"HOME", home},
        {"PATH", "#{tmp}:#{System.fetch_env!("PATH")}"},
        {"FIXTURE_DIR", tmp}
      ]

      {output, status} =
        System.cmd("bash", ["--posix", Path.join(tmp, "scripts/install.sh")],
          env: env,
          stderr_to_stdout: true
        )

      assert status == 0, output
      assert output =~ "Checksum OK."
      assert File.read!(Path.join(home, ".local/bin/my_cli")) == File.read!(artifact)
    end

    test "verifies via the combined checksums-sha256.txt" do
      sh =
        build_config(installer: [enabled: true])
        |> Generator.render_installer()

      # Per-archive .sha256 sidecars are NOT release assets; the combined
      # file is, and the script must look there or it'll always skip
      # verification (see https://github.com/joshrotenberg/tinfoil/issues/...).
      assert sh =~ "checksums-sha256.txt"
      refute sh =~ ".tar.gz.sha256"
    end

    test "renders install.ps1 referencing the configured repo + windows target" do
      ps1 =
        build_config(installer: [enabled: true])
        |> Generator.render_installer_powershell()

      assert ps1 =~ ~s($App = "my_cli")
      assert ps1 =~ ~s($Repo = "owner/my_cli")
      assert ps1 =~ "x86_64-pc-windows-msvc"
      # The .zip URL path, not .tar.gz — Windows releases are zipped.
      assert ps1 =~ ~s($Triple.zip")
      # Checksum verification path matches the sh script's choice.
      assert ps1 =~ "checksums-sha256.txt"
      # Default install dir resolution should reference LOCALAPPDATA.
      assert ps1 =~ "LOCALAPPDATA"
    end
  end

  describe "write!/2" do
    @tag :tmp_dir
    test "writes generated files into root", %{tmp_dir: tmp} do
      config =
        build_config(
          installer: [enabled: true],
          homebrew: [enabled: true, tap: "owner/homebrew-tap"]
        )

      result = Generator.write!(config, root: tmp)

      assert ".github/workflows/release.yml" in result.written
      assert "scripts/install.sh" in result.written
      assert "scripts/install.ps1" in result.written
      assert ".tinfoil/formula.rb.eex" in result.written

      assert File.exists?(Path.join(tmp, ".github/workflows/release.yml"))

      install_path = Path.join(tmp, "scripts/install.sh")
      assert File.exists?(install_path)

      # Executable bit
      %File.Stat{mode: mode} = File.stat!(install_path)
      assert Bitwise.band(mode, 0o100) != 0
    end
  end
end
