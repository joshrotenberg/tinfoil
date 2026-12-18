#!/bin/bash
# Exercise the installed CLI from dependency-free Mix projects outside the workspace.
set -euo pipefail
trap 'echo "Build test failed at line $LINENO" >&2' ERR
cd "$(dirname "$0")/.."
cargo build --workspace --release --locked
tool="$PWD/target/release/tinfoil"
work=$(mktemp -d /tmp/tinfoil-build.XXXXXXXX)
trap 'rm -r "$work"' EXIT
unset MIX_ENV MIX_TARGET MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH MIX_EXS TINFOIL_RUNTIME_PROBE
mkdir -p "$work/home" "$work/OTP project/lib" "$work/CLI project/lib"

reject() {
  local diagnostic=$1
  shift
  if "$tool" build "$@" >"$work/error" 2>&1; then
    echo "Unexpected build success with arguments: $*" >&2
    exit 1
  fi
  grep -Fq -- "$diagnostic" "$work/error" || { cat "$work/error" >&2; exit 1; }
}

run() {
  env -i HOME="$work/home" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    TINFOIL_CACHE_DIR="$work/cache" TINFOIL_RUNTIME_PROBE=started "$@"
}

cd "$work"
reject mix.exs
cd "$work/OTP project"
cat > mix.exs <<'EX'
defmodule Service.MixProject do
  use Mix.Project
  def project do
    [app: :service, version: "0.1.0"] ++
      cond do
        File.exists?("default") -> [default_release: :red, releases: [red: [path: "out"], blue: []]]
        File.exists?("multiple") -> [releases: [red: [], blue: []]]
        true -> []
      end
  end
  def application, do: [mod: {Service, []}]
end
EX
mkdir config
cat > config/runtime.exs <<'EX'
import Config
config :service, probe: System.fetch_env!("TINFOIL_RUNTIME_PROBE")
EX
cat > lib/service.ex <<'EX'
defmodule Service do
  use Application
  @environment Mix.env()
  def start(_, _) do
    "started" = Application.fetch_env!(:service, :probe)
    IO.puts("otp #{@environment} #{Enum.join(System.argv(), "|")}")
    System.halt(0)
  end
end
EX
MIX_ENV=dev "$tool" build > "$work/first-output"
[[ $(cat "$work/first-output") == dist/service && -x dist/service ]]
[[ $(run ./dist/service --flag "two words") == 'otp prod --flag|two words' ]]

# A release can have a different name from its OTP application.
touch multiple
reject --release
"$tool" build --release blue --application service -o "dist/chosen app"
"$tool" inspect "dist/chosen app" > "$work/info"
grep -Fxq 'protocol=mix-eval' "$work/info"
grep -Fxq 'release=blue' "$work/info"
grep -Fxq 'entry=otp:service' "$work/info"
[[ $(run "./dist/chosen app" hello) == 'otp prod hello' ]]
touch default
mkdir out
echo sentinel > out/keep
"$tool" build --no-deps-get
[[ $(run ./dist/red default) == 'otp prod default' ]]
[[ $(cat out/keep) == sentinel && ! -e out/bin ]]
reject 'Missing --application' --application nonexistent

cd "$work/CLI project"
cat > mix.exs <<'EX'
defmodule Tool.MixProject do
  use Mix.Project
  def project do
    [app: :tool, version: "0.1.0", escript: [main_module: Tool.CLI]]
  end
end
EX
cat > lib/tool.ex <<'EX'
defmodule Tool.CLI do
  def main(args) do
    started = List.keymember?(Application.started_applications(), :tool, 0)
    IO.puts("escript #{started} #{Enum.join(args, "|")}")
  end
end
defmodule Tool.Other do
  def main(_args), do: IO.puts("override")
end
EX
"$tool" build
"$tool" inspect dist/tool > "$work/info"
grep -Fxq 'entry=escript:tool:Tool.CLI' "$work/info"
[[ $(run ./dist/tool --flag '' ok) == 'escript true --flag||ok' ]]
"$tool" build --entry Tool.Other -o "dist/other"
[[ $(run ./dist/other) == override ]]
echo 'unrelated' > dist/existing
reject 'refusing to replace' -o dist/existing
[[ $(cat dist/existing) == unrelated ]]
reject 'main/1' --entry Tool.Invalid
reject 'use --application' --entry otp:tool
reject 'expected a module' --entry 'Tool.CLI.main([])'
reject 'invalid OTP application name' --application 'bad-name'
reject 'no OTP callback' --application tool
sed -i.bak 's/main_module: Tool.CLI/main_module: Tool.CLI, app: nil/' mix.exs
"$tool" build --no-deps-get
[[ $(run ./dist/tool skip) == 'escript false skip' ]]
sed -i.bak 's/, escript: .*\]\]/]/' mix.exs
reject 'Multiple main/1'
sed -i.bak '/^defmodule Tool.Other/,$d' lib/tool.ex
"$tool" build --no-deps-get
[[ $(run ./dist/tool inferred) == 'escript false inferred' ]]

# Even with an assembled release on disk, a compiler failure must stop publication.
MIX_ENV=prod mix release --overwrite
cp dist/tool "$work/previous"
echo 'raise "deliberate compile failure"' > lib/broken.ex
reject 'deliberate compile failure'
cmp dist/tool "$work/previous"
# A release from an umbrella must only consider the children it includes.
cd "$work"
mix new garden --umbrella >/dev/null
cd garden
(cd apps && mix new daisy --sup >/dev/null && mix new maple --sup >/dev/null)
cat > mix.exs <<'EX'
defmodule Garden.MixProject do
  use Mix.Project
  def project do
    [apps_path: "apps", version: "0.1.0",
     releases: [garden_cli: [applications: [daisy: :permanent]]]]
  end
end
EX
"$tool" build
"$tool" inspect dist/garden_cli > "$work/info"
grep -Fxq 'entry=otp:daisy' "$work/info"
echo 'PASS: OTP, escript, inferred main, umbrella, release selection and failure safety'
