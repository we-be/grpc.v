# shellcheck shell=bash
# Sourced by TLS interop suites; certificates belong to the private run directory.
ensure_certs() {
  : "${tmp:?private run directory required}"
  [ -f "$tmp/certs"/server.crt ] && return
  mkdir -p "$tmp/certs"
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$tmp/certs"/server.key -out "$tmp/certs"/server.crt \
    -subj "/CN=localhost" \
    -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" 2>/dev/null
  echo "generated $tmp/certs/server.{crt,key}"
}
