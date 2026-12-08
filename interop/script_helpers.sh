# shellcheck shell=bash
# Sourced by live interop scripts. Each run owns its binaries and certificate.
V="${V:-v}"
tmp=$(mktemp -d)
SRV=
cleanup() {
  if [ -n "$SRV" ]; then
    kill "$SRV" 2>/dev/null || true
    wait "$SRV" 2>/dev/null || true
  fi
  rm -rf "${tmp:?}"
}
trap cleanup EXIT

# The OS chooses the port so parallel worktrees do not share a default listener.
loopback_addr() {
  python3 - <<'PYPORT'
import socket
with socket.socket() as sock:
    sock.bind(('127.0.0.1', 0))
    print('127.0.0.1:' + str(sock.getsockname()[1]))
PYPORT
}

# Reject an occupied address before launching, including a stale test peer.
require_free() {
  if (exec 3<>"/dev/tcp/${1%:*}/${1##*:}") 2>/dev/null; then
    echo "address already in use: $1" >&2
    return 1
  fi
}
wait_server() {
  local addr=$1 ready=0
  for ((i=0; i<50; i++)); do
    kill -0 "$SRV" 2>/dev/null || { echo "server exited" >&2; return 1; }
    if (exec 3<>"/dev/tcp/${addr%:*}/${addr##*:}") 2>/dev/null; then
      ready=1
      break
    fi
    sleep 0.1
  done
  [ "$ready" -eq 1 ] || { echo "server readiness timed out: $addr" >&2; return 1; }
  kill -0 "$SRV" 2>/dev/null
}
