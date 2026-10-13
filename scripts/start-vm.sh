#!/usr/bin/env bash
# Start the Lima "bridge" VM and expose a SOCKS5 proxy to it on the host.
#
# The proxy is an SSH dynamic forward (-D): a SOCKS5 listener on the host whose
# connections — including DNS, because clients use socks5h semantics — egress
# from the VM's bridged interface (lima0), i.e. the VM's own MAC/DHCP identity
# on the LAN.
#
# Usage:
#   scripts/start-vm.sh up       # start VM + SOCKS tunnel (default)
#   scripts/start-vm.sh serve    # same, tunnel in the foreground (for launchd)
#   scripts/start-vm.sh down     # stop the SOCKS tunnel (VM keeps running)
#   scripts/start-vm.sh status   # show VM / tunnel / bridged-IP state
#   scripts/start-vm.sh ip       # print the VM's bridged-interface IP

set -euo pipefail

VM_NAME="${LIMA_VM:-bridge}"
SOCKS_BIND="${SOCKS_BIND:-127.0.0.1}"
SOCKS_PORT="${SOCKS_PORT:-1080}"

LIMA_DIR="${HOME}/.lima/${VM_NAME}"
SSH_CONFIG="${LIMA_DIR}/ssh.config"
SSH_HOST="lima-${VM_NAME}"
SSH_PIDFILE="${LIMA_DIR}/socks.pid"
SSH_LOG="${LIMA_DIR}/socks.log"

log() { printf '%s\n' "$*" >&2; }
die() { log "error: $*"; exit 1; }

vm_state() {
  limactl list 2>/dev/null | awk -v vm="$VM_NAME" '$1 == vm { print $2 }'
}

require_instance() {
  [[ -f "$SSH_CONFIG" ]] ||
    die "no ssh config at ${SSH_CONFIG} — instance '${VM_NAME}' not created yet"
}

port_listening() {
  nc -z "$SOCKS_BIND" "$SOCKS_PORT" >/dev/null 2>&1
}

ensure_vm_running() {
  local state
  state="$(vm_state)"
  case "$state" in
    Running) log "vm '${VM_NAME}' is running" ;;
    "")      die "instance '${VM_NAME}' is not registered — create it first (limactl create/start <lima.yaml>)" ;;
    *)       log "starting vm '${VM_NAME}' (state: ${state})…"
             limactl start "$VM_NAME"
             ;;
  esac
}

# Make the VM resolve DNS via the LAN gateway on lima0 instead of Lima's
# internal forwarder (192.168.5.3), which would leak lookups through the host
# resolver and defeat the bridged identity.
ensure_vm_dns() {
  local gw dns
  gw="$(limactl shell "$VM_NAME" -- ip -4 route show default 2>/dev/null |
    awk '/dev lima0/ { print $3; exit }')" || return 0
  [[ -n "$gw" ]] || return 0
  dns="${VM_DNS:-$gw}"
  limactl shell "$VM_NAME" -- sudo sh -c "
    grep -q '^nameserver ${dns}\$' /etc/resolv.conf ||
      printf 'nameserver %s\n' '${dns}' > /etc/resolv.conf"
  log "vm dns via ${dns} (lan gateway)"
}

ensure_tunnel() {
  if port_listening; then
    log "socks5 proxy already listening on ${SOCKS_BIND}:${SOCKS_PORT}"
    return
  fi
  log "starting socks5 tunnel ${SOCKS_BIND}:${SOCKS_PORT} → ${SSH_HOST}…"
  ssh -F "$SSH_CONFIG" "$SSH_HOST" \
    -N \
    -D "${SOCKS_BIND}:${SOCKS_PORT}" \
    -o ControlMaster=no \
    -o ControlPath=none \
    -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    >>"$SSH_LOG" 2>&1 &
  local pid=$!
  echo "$pid" >"$SSH_PIDFILE"
  local i
  for i in $(seq 1 30); do
    if port_listening; then
      log "socks5 proxy ready on ${SOCKS_BIND}:${SOCKS_PORT} (pid ${pid})"
      return
    fi
    kill -0 "$pid" 2>/dev/null || die "ssh tunnel exited — see ${SSH_LOG}"
    sleep 0.5
  done
  die "timed out waiting for socks5 proxy on ${SOCKS_BIND}:${SOCKS_PORT}"
}

# Foreground mode for launchd (proxy autostart): start the VM, then keep the
# tunnel in the foreground. The pidfile holds this shell's pid, so `down` sends
# it TERM and it exits 0 (launchd leaves it stopped); if ssh dies on its own
# (sleep, network change) it exits 1 and launchd starts it again.
serve() {
  ensure_vm_running
  ensure_vm_dns
  if port_listening; then
    stop_tunnel
    sleep 1
    port_listening && die "${SOCKS_BIND}:${SOCKS_PORT} is in use by something else"
  fi
  log "serving socks5 tunnel ${SOCKS_BIND}:${SOCKS_PORT} → ${SSH_HOST}"
  ssh -F "$SSH_CONFIG" "$SSH_HOST" \
    -N \
    -D "${SOCKS_BIND}:${SOCKS_PORT}" \
    -o ControlMaster=no \
    -o ControlPath=none \
    -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 &
  local pid=$!
  echo "$$" >"$SSH_PIDFILE"
  trap 'kill "$pid" 2>/dev/null; rm -f "$SSH_PIDFILE"; exit 0' TERM INT
  wait "$pid" || true
  rm -f "$SSH_PIDFILE"
  die "ssh tunnel exited"
}

stop_tunnel() {
  if [[ -f "$SSH_PIDFILE" ]]; then
    local pid
    pid="$(cat "$SSH_PIDFILE")"
    if kill "$pid" 2>/dev/null; then
      log "stopped socks5 tunnel (pid ${pid})"
    else
      log "socks5 tunnel (pid ${pid}) was not running"
    fi
    rm -f "$SSH_PIDFILE"
  else
    log "no socks5 tunnel pidfile — nothing to stop"
  fi
}

bridged_ip() {
  require_instance
  limactl shell "$VM_NAME" -- ip -4 -o addr show lima0 2>/dev/null |
    awk '{ print $4 }' | head -n1
}

status() {
  local state
  state="$(vm_state)"
  echo "vm:     ${VM_NAME} (${state:-not registered})"
  if port_listening; then
    echo "socks5: listening on ${SOCKS_BIND}:${SOCKS_PORT}"
  else
    echo "socks5: down"
  fi
  local ip
  ip="$(bridged_ip || true)"
  echo "vm ip:  ${ip:-(lima0 has no address)}"
}

main() {
  require_instance
  case "${1:-up}" in
    up)     ensure_vm_running; ensure_vm_dns; ensure_tunnel ;;
    serve)  serve ;;
    down)   stop_tunnel ;;
    status) status ;;
    ip)     bridged_ip ;;
    *)      die "usage: $0 [up|serve|down|status|ip]" ;;
  esac
}

main "$@"
