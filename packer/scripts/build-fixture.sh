#!/bin/bash
# Arguments after the tool and output are the packaging command and its inputs.
set -euo pipefail
tool=$1
output=$2
shift 2
if [[ $(uname -s) != Linux ]]; then
  exec "$tool" "$@" -o "$output"
fi

# Keep the control and experiment on the same runner with the same OTP and deps.
work=$(mktemp -d /tmp/tinfoil-size.XXXXXXXX)
trap 'rm -r "$work"' EXIT
"$tool" "$@" -o "$work/control"
"$tool" "$@" --strip-debug -o "$output"
# Inspect the actual runtime from each executable in an isolated cache.
args=()
if [[ ${output##*/} == hexpm_mcp ]]; then args=(--version); fi
probe() {
  local executable=$1 label=$2
  env -i HOME="$work" PATH=/usr/bin:/bin TINFOIL_CACHE_DIR="$work/$label-cache" \
    "$executable" "${args[@]}" > "$work/$label.out"
  readelf -SW "$work/$label-cache"/*/erts-*/bin/beam.smp > "$work/$label.sections"
}
probe "$work/control" control
probe "$output" stripped
cmp "$work/control.out" "$work/stripped.out"
debug='[[:space:]]\.z?debug_'
if grep -E "$debug" "$work/stripped.sections"; then
  echo "Debug sections remain in $output" >&2
  exit 1
fi
if grep -Fq ' .symtab ' "$work/control.sections"; then
  grep -Fq ' .symtab ' "$work/stripped.sections"
fi

before=$(stat -c %s "$work/control")
after=$(stat -c %s "$output")
if grep -Eq "$debug" "$work/control.sections" && (( after >= before )); then
  echo "Stripping did not reduce $output" >&2
  exit 1
fi
awk -v name="${output##*/}" -v before="$before" -v after="$after" \
  'BEGIN {printf "%s — %d → %d bytes, %.2f%% smaller with --strip-debug\n", name, before, after, 100*(before-after)/before}' \
  | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
