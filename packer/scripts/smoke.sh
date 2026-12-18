#!/bin/bash
set -euo pipefail
trap 'echo "Smoke test failed at line $LINENO" >&2' ERR
cd "$(dirname "$0")/.."
platform=$(uname -s)
work=$(mktemp -d /tmp/tinfoil-smoke.XXXXXXXX)
trap 'rm -r "$work"' EXIT
cargo test --workspace --locked
cargo build --release --workspace --locked

(cd examples/demo && MIX_ENV=prod mix release --overwrite)
mkdir -p dist
tool="$PWD/target/release/tinfoil"
release=examples/demo/_build/prod/rel/demo
# Packaging and running the release must work without Cargo or Mix on PATH.
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
"$tool" pack "$release" --entry Demo.CLI -o dist/demo
# A release tarred with the host's tar must yield the same verified payload.
tar -czf "$work/renamed.tgz" -C "$(dirname "$release")" demo
"$tool" pack "$work/renamed.tgz" --entry Demo.CLI -o "$work/from-archive"
"$tool" inspect dist/demo > "$work/from-directory.info"
"$tool" inspect "$work/from-archive" | cmp - "$work/from-directory.info"

if [[ $platform == Linux ]]; then
  # Exercise pack on one fixed input. The unstripped control must stay intact.
  sha256sum "$release"/erts-*/bin/beam.smp > "$work/original"
  "$tool" pack "$release" --entry Demo.CLI --strip-debug -o "$work/lean"
  sha256sum --check "$work/original"
  TINFOIL_CACHE_DIR="$work/lean-cache" "$work/lean" info > "$work/lean-info"
  readelf -SW "$work"/lean-cache/*/erts-*/bin/beam.smp > "$work/sections"
  if grep -E '[[:space:]]\.z?debug_' "$work/sections"; then
    echo 'pack left debug sections in beam.smp' >&2
    exit 1
  fi
  readelf -SW "$release"/erts-*/bin/beam.smp > "$work/input-sections"
  if grep -Eq '[[:space:]]\.z?debug_' "$work/input-sections"; then
    [[ $(stat -c %s "$work/lean") -lt $(stat -c %s dist/demo) ]]
  fi
fi

# The OTP default must encode the same entry as an explicit application.
# Only the CLI entry runs here, since demo has no OTP callback to shut down the VM.
"$tool" pack "$release" -o "$work/implicit"
"$tool" pack "$release" --application demo -o "$work/explicit"
"$tool" inspect "$work/implicit" > "$work/implicit.info"
grep -Fxq 'entry=otp:demo' "$work/implicit.info"
"$tool" inspect "$work/explicit" | cmp - "$work/implicit.info"
reject_entry() {
  local diagnostic=$1
  shift
  if "$tool" pack "$release" "$@" -o "$work/rejected" 2>"$work/error"; then
    echo "packer accepted invalid entry options: $*" >&2
    exit 1
  fi
  grep -Fq -- "$diagnostic" "$work/error"
  [[ ! -e "$work/rejected" ]]
}
reject_entry 'cannot be used with' --application demo --entry Demo.CLI
reject_entry 'use --application' --entry otp:demo
reject_entry 'expected a module' --entry 'Demo.CLI.main([])'
reject_entry 'invalid OTP application name' --application 'bad-name'

# A damaged installation must fail before publishing a bundle.
cp "$tool" "$work/tinfoil"
cp "$tool" "$work/tinfoil-launcher"
if "$work/tinfoil" pack "$release" --entry Demo.CLI -o "$work/bad" 2>"$work/error"; then
  echo 'packer accepted itself as a launcher' >&2
  exit 1
fi
grep -q 'expected a matching tinfoil-launcher build' "$work/error"
[[ ! -e "$work/bad" ]]
# Check rejection of links in a throwaway copy, then change the same release in place.
cp -R "$release" "$work/demo"
ln -s bin/demo "$work/demo/link"
if "$tool" pack "$work/demo" --entry Demo.CLI -o "$work/linked" 2>"$work/error"; then
  echo 'packer accepted a symlink' >&2
  exit 1
fi
grep -q 'unsupported link' "$work/error"
unlink "$work/demo/link"
echo "same version, changed content" > "$work/demo/probe"
"$tool" pack "$work/demo" --entry Demo.CLI -o "$work/updated"
mv "$work/demo" "$work/release-input"
cp dist/demo "$work"
cd "$work"
mkdir home
cache="$(pwd -P)/cache"
run() {
  env -i HOME="$PWD/home" TINFOIL_CACHE_DIR="$cache" PATH=/usr/bin:/bin:/usr/sbin:/sbin "$@"
}

for file in demo updated; do
  if [[ $platform == Darwin ]]; then codesign --verify --strict "$file"; fi
  "$tool" inspect "$file" > "$file.info"
  grep -qx 'release=demo' "$file.info"
  grep -qx 'entry=Demo.CLI' "$file.info"
  grep -Eq '^archive_bytes=[1-9][0-9]*$' "$file.info"
  grep -Eq '^sha256=[0-9a-f]{64}$' "$file.info"
done
digest=$(sed -n 's/^sha256=//p' demo.info)
root="$cache/$digest"
updated=$(sed -n 's/^sha256=//p' updated.info)
[[ -n "$updated" && "$updated" != "$digest" ]]
if [[ $platform == Darwin ]]; then
  cp demo resigned
  codesign -f -s - -i tinfoil.resigned resigned
  codesign --verify --strict resigned
  "$tool" inspect resigned | cmp - demo.info
  env -i HOME="$(pwd -P)/home" PATH="$PATH" ./resigned info > default.out
  grep -Fxq "root=$(pwd -P)/home/Library/Caches/tinfoil-spike/$digest" default.out
  inode_of() { stat -f %i "$1"; }
else
  env -i HOME="$PWD/home" PATH="$PATH" ./demo info > default.out
  grep -Fxq "root=$PWD/home/.cache/tinfoil-spike/$digest" default.out
  env -i HOME="$PWD/home" XDG_CACHE_HOME="$PWD/xdg" PATH="$PATH" ./demo info > xdg.out
  grep -Fxq "root=$PWD/xdg/tinfoil-spike/$digest" xdg.out
  inode_of() { stat -c %i "$1"; }
fi

# Concurrent cold launches must converge on a single complete extraction.
[[ ! -e "$cache" ]]
run ./demo info > first.out & first=$!
run ./demo info > second.out & second=$!
wait "$first"
wait "$second"
cmp first.out second.out
grep -Fxq "root=$root" first.out
grep -Eq '^otp=[0-9]+$' first.out
inode=$(inode_of "$root/bin/demo")

run ./demo echo --transport stdio 'two words' '' --flag > argv.out
printf 'arg=%s\n' --transport stdio 'two words' '' --flag | cmp - argv.out
[[ $(printf 'from pipe\n' | run ./demo stdin) == 'from pipe' ]]
status=0
run ./demo exit 23 || status=$?
[[ $status == 23 ]]
[[ $(inode_of "$root/bin/demo") == "$inode" ]]
run ./updated info > updated.out
grep -Fxq "root=$cache/$updated" updated.out
[[ -f "$cache/$updated/probe" && ! -e "$root/probe" ]]

# Damage a copy of the compressed release. Never execute the modified executable.
perl -0777 -pe 'my $i = rindex($_, "TFOIL001"); die "missing footer" if $i < 64;
  substr($_, $i - 64, 1) ^= "\x01"' demo > damaged
if "$tool" inspect damaged >/dev/null 2>&1; then
  echo 'inspect accepted corrupted payload' >&2
  exit 1
fi
echo "PASS: stock launcher, CLI behavior and cache reuse for $digest"
