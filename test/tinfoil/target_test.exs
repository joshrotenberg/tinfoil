defmodule Tinfoil.TargetTest do
  use ExUnit.Case, async: true

  alias Tinfoil.Target

  @extra %{
    linux_riscv64: %{
      runner: "ubuntu-24.04-riscv",
      triple: "riscv64-unknown-linux-musl",
      archive_ext: ".tar.gz",
      os_family: :linux
    }
  }

  describe "builtin/0 and all/1" do
    test "builtin/0 returns just the hardcoded targets" do
      assert Enum.sort(Target.builtin()) ==
               Enum.sort([
                 :darwin_arm64,
                 :darwin_x86_64,
                 :linux_arm64,
                 :linux_x86_64,
                 :windows_x86_64
               ])
    end

    test "all/1 merges extras on top of builtins" do
      assert :linux_riscv64 in Target.all(@extra)
      assert :darwin_arm64 in Target.all(@extra)
    end
  end

  describe "extras" do
    test "spec!/2 resolves user-defined targets" do
      spec = Target.spec!(:linux_riscv64, @extra)
      assert spec.triple == "riscv64-unknown-linux-musl"
      assert Target.toolchain(:linux_riscv64, @extra) == :setup_beam
    end

    test "validate_extras keeps an explicit toolchain" do
      extra = %{linux_riscv64: Map.put(@extra.linux_riscv64, :toolchain, :alpine)}
      assert {:ok, %{linux_riscv64: %{toolchain: :alpine}}} = Target.validate_extras(extra)
    end

    test "validate_extras rejects an unknown toolchain" do
      extra = %{linux_riscv64: Map.put(@extra.linux_riscv64, :toolchain, :zig)}

      assert {:error, {:extra_target_bad_toolchain, :linux_riscv64, :zig}} =
               Target.validate_extras(extra)
    end

    test "validate/2 accepts extras as valid targets" do
      assert Target.validate([:darwin_arm64, :linux_riscv64], @extra) == :ok
    end

    test "validate_extras rejects shadowing a built-in" do
      shadow = %{darwin_arm64: @extra.linux_riscv64}

      assert {:error, {:extra_target_shadows_builtin, :darwin_arm64}} =
               Target.validate_extras(shadow)
    end

    test "validate_extras rejects missing keys" do
      incomplete = %{linux_riscv64: %{runner: "x", triple: "y"}}

      assert {:error, {:extra_target_missing_keys, :linux_riscv64, missing}} =
               Target.validate_extras(incomplete)

      assert :archive_ext in missing
      assert :os_family in missing
    end

    test "validate_extras tolerates nil and empty map" do
      assert Target.validate_extras(nil) == {:ok, %{}}
      assert Target.validate_extras(%{}) == {:ok, %{}}
    end
  end

  describe "spec/1 and spec!/1" do
    test "returns the full spec for a known target" do
      spec = Target.spec!(:darwin_arm64)
      assert spec.runner == "macos-15"
      assert spec.triple == "aarch64-apple-darwin"
      assert spec.toolchain == :setup_beam
      assert spec.os_family == :darwin
    end

    test "spec/1 returns nil for unknown targets" do
      assert Target.spec(:freebsd_x86_64) == nil
    end

    test "spec!/1 raises on unknown targets" do
      assert_raise ArgumentError, ~r/unknown tinfoil target/, fn ->
        Target.spec!(:freebsd_x86_64)
      end
    end
  end

  describe "triple/1" do
    test "returns standard Rust-style triples" do
      assert Target.triple(:darwin_arm64) == "aarch64-apple-darwin"
      assert Target.triple(:darwin_x86_64) == "x86_64-apple-darwin"
      assert Target.triple(:linux_x86_64) == "x86_64-unknown-linux-musl"
      assert Target.triple(:linux_arm64) == "aarch64-unknown-linux-musl"
    end
  end

  describe "toolchain/1" do
    test "Linux builds in Alpine, macOS and Windows use setup-beam" do
      assert Target.toolchain(:linux_x86_64) == :alpine
      assert Target.toolchain(:linux_arm64) == :alpine
      assert Target.toolchain(:darwin_arm64) == :setup_beam
      assert Target.toolchain(:darwin_x86_64) == :setup_beam
      assert Target.toolchain(:windows_x86_64) == :setup_beam
    end
  end

  describe "native runners" do
    test "every built-in target builds on a matching runner" do
      assert Target.runner(:darwin_arm64) == "macos-15"
      assert Target.runner(:darwin_x86_64) == "macos-15-intel"
      assert Target.runner(:linux_x86_64) == "ubuntu-24.04"
      assert Target.runner(:linux_arm64) == "ubuntu-24.04-arm"
      assert Target.runner(:windows_x86_64) == "windows-2025"
    end
  end

  describe "windows_x86_64" do
    test "builds on a Windows runner with a zip archive" do
      spec = Target.spec!(:windows_x86_64)
      assert spec.triple == "x86_64-pc-windows-msvc"
      assert spec.archive_ext == ".zip"
      assert spec.os_family == :windows
    end
  end

  describe "validate/1" do
    test "accepts a list of known targets" do
      assert Target.validate([:darwin_arm64, :linux_x86_64]) == :ok
    end

    test "returns an error tuple listing unknown targets" do
      assert {:error, {:unknown_targets, [:openbsd_x86_64, :freebsd_x86_64]}} =
               Target.validate([:darwin_arm64, :openbsd_x86_64, :freebsd_x86_64])
    end
  end
end
