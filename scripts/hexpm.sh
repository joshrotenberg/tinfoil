#!/bin/bash
# Package the tagged application's Mix tarball and exercise the optional CLI entry.
set -euo pipefail
cd "$(dirname "$0")/.."
repo=${1:-"$HOME/Code/github.com/joshrotenberg/hexpm-mcp"}
repo=$(cd "$repo" && pwd -P)
here=$PWD
work=$(mktemp -d /tmp/tinfoil-hexpm.XXXXXXXX)
trap 'rm -r "$work"' EXIT
python=$(command -v python3)
mkdir -p dist "$work/src" "$work/consumer" "$work/run/home"
cargo build --workspace --locked --release
tool="$here/target/release/tinfoil"
platform=$(uname -s)
flags=()
allow=()
if [[ $platform == Darwin ]]; then
  flags=(--min-macos "${TINFOIL_MIN_MACOS:-$(sw_vers -productVersion)}")
  allow=(--allow "${TINFOIL_OPENSSL_PREFIX:-$(brew --prefix openssl@4)}")
fi
commit=48fe80e58903beadc8ee28913080d2783b01de99
[[ $(git -C "$repo" rev-parse 'v0.3.10^{commit}') == "$commit" ]] || {
  echo 'Unexpected hexpm-mcp v0.3.10 commit' >&2
  exit 1
}
git -C "$repo" archive "$commit" | tar -x -C "$work/src"
tarball=hexpm_mcp-0.3.10.tar.gz
(
  cd "$work/src"
  unset BURRITO_TARGET SNODO_PATH CHEER_PATH TINFOIL_PATH MIX_BUILD_PATH MIX_DEPS_PATH
  export MIX_ENV=prod
  if [[ -d "$repo/deps" ]]; then
    cp -R "$repo/deps" .
  fi
  mix deps.get --only prod --check-locked
  # Ask Mix for a tarball of the upstream app, with its stock OTP entry.
  mv mix.exs "$work/original-mix.exs"
  sed 's/^      \[:assemble\]$/      [:assemble, :tar]/' "$work/original-mix.exs" > mix.exs
  mix release --overwrite
  mv "_build/prod/$tarball" "$work/consumer/"

  # A separate release exercises the fixture's standalone CLI defaults.
  mv "$work/original-mix.exs" mix.exs
  cp "$here/examples/hexpm/entry.ex" lib/hexpm_tinfoil_cli.ex
  mix release --overwrite
  if [[ $platform == Darwin && -z ${TINFOIL_OPENSSL_PREFIX:-} ]]; then
    # The Mix convenience command can discover Homebrew OpenSSL on its own.
    "$tool" build --no-deps-get --entry HexpmTinfoil.CLI "${flags[@]}" -o "$work/run/project"
  fi
)
rel="$work/src/_build/prod/rel/hexpm_mcp"
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
# This executable is the one uploaded to the separate runtime runner.
(cd "$work/consumer" && "$here/scripts/build-fixture.sh" "$tool" "$here/dist/hexpm_mcp" \
  pack "$tarball" "${allow[@]}" "${flags[@]}")
"$tool" native inspect "$rel" > "$work/plan"
if [[ $platform == Darwin ]]; then
  grep -q 'include legacy provider' "$work/plan"
  if "$tool" native repair "$rel" -o "$work/disallowed" 2>"$work/refusal"; then
    echo "unexpectedly bundled external files without permission" >&2
    exit 1
  fi
  grep -q 'outside allowed roots' "$work/refusal"
  [[ ! -e "$work/disallowed" ]]
fi
# Exercise both standalone repair and pack's automatic staging on the original.
fixed="$work/hexpm_mcp"
"$tool" native repair "$rel" "${allow[@]}" -o "$fixed"
"$tool" native verify "$fixed" "${flags[@]}"
"$tool" pack "$fixed" --entry HexpmTinfoil.CLI "${flags[@]}" -o "$work/run/staged"
"$tool" pack "$rel" --entry HexpmTinfoil.CLI "${allow[@]}" "${flags[@]}" -o "$work/run/direct"
"$tool" native inspect "$rel" | cmp - "$work/plan"
if [[ $platform == Darwin ]]; then
  mv "$fixed/native/legacy.dylib" "$work/removed-provider"
  if "$tool" native verify "$fixed" >"$work/provider-log" 2>&1; then
    echo 'missing provider went undetected' >&2
    exit 1
  fi
  grep -q 'missing bundled OpenSSL legacy provider' "$work/provider-log"
fi
cp dist/hexpm_mcp "$work/run/"
cd "$work/run"
for file in staged direct hexpm_mcp; do
  if [[ $platform == Darwin ]]; then codesign --verify --strict "$file"; fi
  "$tool" inspect "$file" > "$file.info"
done
grep -Fxq 'entry=otp:hexpm_mcp' hexpm_mcp.info
grep -Fxq 'entry=HexpmTinfoil.CLI' direct.info
cmp staged.info direct.info
cat hexpm_mcp.info
# Fail closed if an accidental HTTP fallback is selected in this test.
isolated() {
  env -i PATH="$PATH" HOME="$PWD/home" TINFOIL_CACHE_DIR="$PWD/cache" HEXPM_MCP_PORT=-1 "$@"
}
probe() { isolated "$python" "$here/scripts/check_hexpm.py" "$@"; }
if [[ -f ./project ]]; then probe ./project; fi
probe ./hexpm_mcp --transport stdio
isolated HEXPM_SHUTDOWN=SIGINT "$python" "$here/scripts/check_hexpm.py" ./hexpm_mcp --transport stdio
[[ $(isolated ./hexpm_mcp --version) == 'hexpm_mcp 0.3.10' ]]
probe ./direct
probe ./direct --transport stdio
probe ./direct -- -t
for sig in SIGTERM SIGINT; do
  isolated HEXPM_SHUTDOWN="$sig" "$python" "$here/scripts/check_hexpm.py" ./direct -t stdio
done
[[ $(isolated ./direct --version) == 'hexpm_mcp 0.3.10' ]]
isolated ./direct --help > help.out
grep -q -- '--transport' help.out
status=0
isolated ./direct --transport bogus > usage.out 2>&1 || status=$?
[[ $status == 2 ]]
# Dry run only. No host command runs and no user settings are touched.
isolated ./direct init --dry-run --host codex --codex-bin /usr/bin/true --output json > plan.out
"$python" - <<'PY'
from pathlib import Path
import json
plan = json.loads(Path("plan.out").read_text())
assert plan["status"] == "planned" and not Path(plan["install_dir"]).exists()
assert Path(plan["binary"]["source"]).samefile("direct")
PY
# Explicit CLI choices take precedence over the standalone defaults.
isolated ./direct init --binary "$PWD/hexpm_mcp" --dry-run --host codex --codex-bin /usr/bin/true --output json > override.out
"$python" -c 'import json, pathlib; assert pathlib.Path(json.load(open("override.out"))["binary"]["source"]).samefile("hexpm_mcp")'
if [[ ${HEXPM_LIVE:-0} == 1 ]]; then
  isolated HEXPM_LIVE=1 "$python" "$here/scripts/check_hexpm.py" ./hexpm_mcp --transport stdio
fi
echo "PASS hexpm-mcp Mix release tarball, OTP startup, CLI, init dry run and stdio"
