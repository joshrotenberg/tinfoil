#!/bin/bash
# Assemble ordinary releases and run both bundled service launchers.
set -euo pipefail
if [[ $# -gt 1 || ($# == 1 && $1 != --build-only) ]]; then
  echo "usage: $0 [--build-only]" >&2
  exit 2
fi
cd "$(dirname "$0")/.."
cargo build --workspace --release --locked
(cd examples/mix_service && MIX_ENV=prod mix release --overwrite)
(cd examples/rebar_service && rebar3 as prod release)
tool="$PWD/target/release/tinfoil"
mix_release="$PWD/examples/mix_service/_build/prod/rel/mix_service"
relx_release="$PWD/examples/rebar_service/_build/prod/rel/rebar_service"
openssl_prefix=${TINFOIL_OPENSSL_PREFIX:-$(brew --prefix openssl@4)}
work=$(mktemp -d /private/tmp/tinfoil-service.XXXXXXXX)
trap 'rm -r "$work"' EXIT
min_macos=${TINFOIL_MIN_MACOS:-$(sw_vers -productVersion)}
mkdir -p dist
"$tool" pack --service mix "$mix_release" --min-macos "$min_macos" -o dist/mix_service
"$tool" pack --service relx --allow "$openssl_prefix" "$relx_release" --min-macos "$min_macos" -o dist/rebar_service

# Verify the hook under a different release directory name and catch a missing
# hook in either launcher. Keep the input release intact.
"$tool" native repair "$relx_release" --allow "$openssl_prefix" -o "$work/repaired"
"$tool" native verify "$work/repaired" --min-macos "$min_macos"
versioned_name=rebar_service-0.1.0
cp "$relx_release/bin/$versioned_name" "$work/repaired/bin/$versioned_name"
if "$tool" native verify "$work/repaired" >"$work/error" 2>&1; then
  echo "verification accepted a missing Relx OpenSSL hook" >&2
  exit 1
fi
grep -Fq "missing OpenSSL environment hook in bin/$versioned_name" "$work/error"

"$tool" inspect dist/mix_service | grep -Fx 'protocol=mix-start'
"$tool" inspect dist/rebar_service | grep -Fx 'protocol=relx-foreground'
if "$tool" pack --service mix --entry Demo.CLI "$mix_release" --min-macos "$min_macos" -o "$work/conflict" 2>"$work/error"; then
  echo "service mode accepted a CLI entry point" >&2
  exit 1
fi
grep -Fq 'cannot be used with' "$work/error"

if [[ $# == 0 ]]; then
  ./scripts/service-portable.sh dist
fi
