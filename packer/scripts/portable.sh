#!/bin/bash
# Run the downloaded bundles without the build machine or source checkout.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
if [[ $# -lt 1 || $# -gt 2 ]]; then
  echo "usage: $0 BUNDLE_DIRECTORY [CHECK_HEXPM_PY]" >&2
  exit 2
fi
dist=$1
probe=${2:-"$(dirname "$0")/check_hexpm.py"}
platform=$(uname -s)
work=$(mktemp -d /tmp/tinfoil-portable.XXXXXXXX)
trap 'rm -r "$work"' EXIT
cp "$probe" "$work/check_hexpm.py"
for app in hexpm_mcp exqlite_demo rustler_demo; do
  cp "$dist/$app" "$work/$app"
  chmod 755 "$work/$app"
  if [[ $platform == Darwin ]]; then codesign --verify --strict "$work/$app"; fi
done
cd "$work"

sandbox=()
if [[ $platform == Darwin ]]; then
  profile='(version 1) (allow default)
    (deny file-read* (subpath "/opt/homebrew") (subpath "/usr/local"))'
  sandbox=(/usr/bin/sandbox-exec -p "$profile")

  # A missing file, missing sandbox, or broken profile must never count as a denial.
  canary=/opt/homebrew/bin/brew
  /bin/cat "$canary" >/dev/null
  if "${sandbox[@]}" /bin/cat "$canary" >/dev/null 2>denial; then
    echo "FAIL: sandbox allowed reads from $canary" >&2
    exit 1
  fi
  if ! grep -Fq "$canary: Operation not permitted" denial; then
    cat denial >&2
    exit 1
  fi
  echo "PASS: sandbox denied a confirmed readable file at $canary"
elif [[ $platform == Linux ]]; then
  [[ $(uname -m) == x86_64 ]]
  for tool in erl elixir mix cargo cc patchelf tinfoil; do
    if command -v "$tool"; then
      echo "FAIL: unexpected build tool or runtime on PATH: $tool" >&2
      exit 1
    fi
  done
  echo 'PASS: no system Erlang, Elixir, Mix, Cargo, C compiler, patchelf or Tinfoil'
else
  echo "Unsupported platform: $platform" >&2
  exit 1
fi

run_clean() {
  local name=$1
  shift
  mkdir "$work/$name home"
  env -i PATH="$PATH" HOME="$work/$name home" TINFOIL_CACHE_DIR="$work/$name cache" "$@"
}

check_nif() {
  local name=$1 expected=$2
  run_clean "$name" "${sandbox[@]}" "./$name" > "$name.out"
  printf '%s\n' "$expected" | diff -u - "$name.out"
  echo "PASS: $name returned $expected"
}
check_nif exqlite_demo 'exqlite rows=2 sum=42'
check_nif rustler_demo 'rustler=42'
# On macOS, keep the observer outside the sandbox to inspect the BEAM process.
run_clean hexpm_mcp HEXPM_LIVE=1 HEXPM_MCP_PORT=-1 /usr/bin/python3 ./check_hexpm.py \
  "${sandbox[@]}" ./hexpm_mcp --transport stdio
