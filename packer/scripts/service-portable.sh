#!/bin/bash
# Test only the service bundle artifacts, with no BEAM toolchain on PATH.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
dist=${1:-dist}
work=$(mktemp -d /private/tmp/tinfoil-service.XXXXXXXX)
trap 'rm -r "$work"' EXIT
mkdir "$work/run here"
# Generate a test certificate and key outside the bundle.
cat > "$work/certificate.cnf" <<'CONF'
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = localhost
[ext]
subjectAltName = DNS:localhost
CONF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -config "$work/certificate.cnf" -out "$work/certificate.pem" -keyout "$work/key.pem" \
  >"$work/certificate.log" 2>&1

profile='(version 1) (allow default)
  (deny file-read* (subpath "/opt/homebrew") (subpath "/usr/local"))'
canary=/opt/homebrew/bin/brew
/bin/cat "$canary" >/dev/null
if /usr/bin/sandbox-exec -p "$profile" /bin/cat "$canary" >"$work/error" 2>&1; then
  echo "sandbox allowed Homebrew reads" >&2
  exit 1
fi
grep -Fq 'Operation not permitted' "$work/error"
for bundle in mix_service rebar_service; do
  codesign --verify --strict "$dist/$bundle"
  cp "$dist/$bundle" "$work/run here/$bundle executable"
done
if "$work/run here/mix_service executable" stop >"$work/error" 2>&1; then
  echo "service bundle accepted an unexpected launcher argument" >&2
  exit 1
fi
grep -Fq 'service bundles take no arguments' "$work/error"

/usr/bin/python3 "$(dirname "$0")/check_services.py" "$work" "$profile"
