#!/bin/bash
# Exercise a self-contained C NIF, followed by a Rust NIF with two external libraries.
set -euo pipefail
trap 'echo "Native fixture failed at line $LINENO" >&2' ERR
cd "$(dirname "$0")/.."
platform=$(uname -s)
case "$platform" in
  Darwin) suffix=dylib; flags=(--min-macos "${TINFOIL_MIN_MACOS:-$(sw_vers -productVersion)}") ;;
  Linux) suffix=so; flags=() ;;
  *) echo "Unsupported fixture platform: $platform" >&2; exit 1 ;;
esac
work=$(mktemp -d /tmp/tinfoil-native.XXXXXXXX)
libs="$(pwd -P)/examples/rustler/_build/external"
cleanup() {
  local name
  for name in libtinfoil_{bridge,leaf}."$suffix"; do
    if [[ -f "$work/$name" ]]; then mv "$work/$name" "$libs/$name"; fi
  done
  rm -r "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p dist "$work/run/home"
cargo build --workspace --release --locked
tool="$PWD/target/release/tinfoil"
out="$PWD/dist"
build_fixture="$PWD/scripts/build-fixture.sh"
export MIX_ENV=prod
unset MIX_BUILD_PATH MIX_DEPS_PATH EXQLITE_USE_SYSTEM EXQLITE_SYSTEM_CFLAGS EXQLITE_SYSTEM_LDFLAGS

run_bundle() {
  local name=$1 expected=$2 cache="$work/cache $1"
  if [[ $platform == Darwin ]]; then codesign --verify --strict "dist/$name"; fi
  cp "dist/$name" "$work/run/renamed $name"
  (
    cd "$work/run"
    env -i HOME="$PWD/home" PATH=/usr/bin:/bin:/usr/sbin:/sbin TINFOIL_CACHE_DIR="$cache" \
      "./renamed $name" > "$name.out"
    grep -Fx "$expected" "$name.out"
  )
  local digest
  digest=$("$tool" inspect "dist/$name" | sed -n 's/^sha256=//p')
  [[ $digest =~ ^[0-9a-f]{64}$ ]]
  extracted="$cache/$digest"
  [[ -d "$extracted" ]]
  "$tool" native verify "$extracted" "${flags[@]}"
}

(cd examples/exqlite && mix deps.get --only prod --check-locked && mix release --overwrite)
sql=examples/exqlite/_build/prod/rel/exqlite_demo
"$tool" native inspect "$sql" > "$work/sql-plan"
if [[ $platform == Darwin ]]; then
  grep 'sqlite3_nif.so' "$work/sql-plan"
  grep -F ', 0 external binaries,' "$work/sql-plan"
  grep -E '^Minimum macOS: [0-9]+\.[0-9]+' "$work/sql-plan"
  # Every supported arm64 release is newer than 10.15. Reject the claim before publishing.
  if "$tool" pack "$sql" --entry ExqliteDemo.CLI --min-macos 10.15 -o "$work/too-old" 2>"$work/version-error"; then
    echo 'packer accepted an incompatible deployment target' >&2
    exit 1
  fi
  grep -Fq 'exceeds requested macOS 10.15' "$work/version-error"
  [[ ! -e "$work/too-old" ]]
else
  patchelf --print-needed "$sql"/lib/exqlite-*/priv/sqlite3_nif.so > "$work/sql-imports"
  if grep -F 'libsqlite3.so' "$work/sql-imports"; then
    echo 'Exqlite unexpectedly depends on system SQLite' >&2
    exit 1
  fi
fi
(cd examples/exqlite && "$build_fixture" "$tool" "$out/exqlite_demo" build --no-deps-get "${flags[@]}")
run_bundle exqlite_demo 'exqlite rows=2 sum=42'

# Check the two ELF imports independently of Tinfoil's inspector.
check_elf_import() {
  local file=$1 dependency=$2 runpath=$3
  LC_ALL=C readelf -d "$file" > "$work/dynamic"
  grep -F '(NEEDED)' "$work/dynamic" | grep -F "[$dependency]"
  grep -F '(RUNPATH)' "$work/dynamic" | grep -F "[$runpath]"
}

TINFOIL_FIXTURE_LIBS="$libs" examples/rustler/build.sh
rust=examples/rustler/_build/prod/rel/rustler_demo
"$tool" native inspect "$rust" > "$work/rust-plan"
if [[ $platform == Darwin ]]; then
  grep -F ', 2 external binaries,' "$work/rust-plan"
  grep '^copy .*libtinfoil_' "$work/rust-plan"
  grep -F "rewrite $libs/libtinfoil_bridge.dylib -> @loader_path/" "$work/rust-plan"
  grep -F 'rewrite @rpath/libtinfoil_leaf.dylib -> @loader_path/libtinfoil_leaf.dylib' "$work/rust-plan"
  grep -Fx "  remove rpath $libs" "$work/rust-plan"
else
  check_elf_import "$rust"/lib/rustler_demo-*/priv/native/rustler_demo.so libtinfoil_bridge.so "$libs"
  check_elf_import "$libs/libtinfoil_bridge.so" libtinfoil_leaf.so "$libs"
  for name in libtinfoil_{bridge,leaf}.so; do
    grep -F "copy $libs/$name -> native/$name" "$work/rust-plan"
  done
  if "$tool" pack "$rust" --entry RustlerDemo.CLI -o "$work/unapproved" 2>"$work/error"; then
    echo 'packer accepted private libraries without --allow' >&2
    exit 1
  fi
  grep -F 'outside allowed roots' "$work/error"
  [[ ! -e "$work/unapproved" ]]
fi
(cd examples/rustler && TINFOIL_FIXTURE_LIBS="$libs" "$build_fixture" "$tool" "$out/rustler_demo" build \
    --no-deps-get --allow "$libs" "${flags[@]}")
"$tool" native inspect "$rust" > "$work/rust-plan-after"
cmp "$work/rust-plan" "$work/rust-plan-after"
# The input release must still require both originals. The bundle must need neither.
mv "$libs/libtinfoil_leaf.$suffix" "$work/"
if "$tool" native inspect "$rust" >"$work/missing" 2>&1; then
  echo 'scanner accepted a missing transitive library' >&2
  exit 1
fi
grep -Fq "libtinfoil_leaf.$suffix" "$work/missing"
echo 'PASS: missing transitive library rejected'
mv "$libs/libtinfoil_bridge.$suffix" "$work/"
run_bundle rustler_demo 'rustler=42'
if [[ $platform == Darwin ]]; then
  bridge="$extracted/native/libtinfoil_bridge.dylib"
  otool -L "$bridge" > "$work/bridge-imports"
  grep -F '@loader_path/libtinfoil_leaf.dylib (' "$work/bridge-imports"
  otool -l "$bridge" > "$work/bridge-commands"
  if grep -q 'cmd LC_RPATH' "$work/bridge-commands"; then
    echo 'bundled bridge retains a build-time rpath' >&2
    exit 1
  fi
  for file in "$bridge" "$extracted/native/libtinfoil_leaf.dylib"; do
    codesign --verify --strict "$file"
  done
else
  check_elf_import "$extracted"/lib/rustler_demo-*/priv/native/rustler_demo.so \
    libtinfoil_bridge.so "\$ORIGIN/../../../../native"
  check_elf_import "$extracted/native/libtinfoil_bridge.so" libtinfoil_leaf.so "\$ORIGIN"
  [[ -f "$extracted/native/libtinfoil_leaf.so" ]]
fi
echo 'PASS: Exqlite and Rustler with a two-hop dependency chain'
