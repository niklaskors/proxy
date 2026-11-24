#!/usr/bin/env bash
# Start the Lima "bridge" VM and expose two proxies to it on the host:
#
# - SOCKS5 on 127.0.0.1:1080, an SSH dynamic forward (-D). Connections, and DNS
#   because clients use socks5h semantics, egress from the VM's bridged
#   interface (lima0), i.e. the VM's own MAC/DHCP identity on the LAN.
# - HTTP on 127.0.0.1:3128 (also HTTPS, via CONNECT), tinyproxy in the VM
#   reached through the same ssh connection (-L). For clients that don't speak
#   SOCKS, such as Claude Code and Node; the VM resolves hostnames here too.
#
# Usage:
#   scripts/start-vm.sh up       # start VM + tunnel (default)
#   scripts/start-vm.sh serve    # same, tunnel in the foreground (for launchd)
#   scripts/start-vm.sh down     # stop the tunnel (VM keeps running)
#   scripts/start-vm.sh status   # show VM / tunnel / bridged-IP state
#   scripts/start-vm.sh ip       # print the VM's bridged-interface IP

set -euo pipefail

VM_NAME="${LIMA_VM:-bridge}"
SOCKS_BIND="${SOCKS_BIND:-127.0.0.1}"
SOCKS_PORT="${SOCKS_PORT:-1080}"
HTTP_PORT="${HTTP_PORT:-3128}"
VM_HTTP_PORT=8888 # tinyproxy, listening on the VM's loopback only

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
    die "no ssh config at ${SSH_CONFIG} — instance '${VM_NAME}' not created yet — run scripts/setup-vm.sh"
}

port_listening() {
  nc -z "$SOCKS_BIND" "${1:-$SOCKS_PORT}" >/dev/null 2>&1
}

tunnel_up() {
  port_listening "$SOCKS_PORT" && port_listening "$HTTP_PORT"
}

# Own connection rather than Lima's ControlMaster: forwards added to the shared
# master outlive our ssh process, so `down` could never close them.
TUNNEL_ARGS=(
  -F "$SSH_CONFIG" "$SSH_HOST"
  -N
  -D "${SOCKS_BIND}:${SOCKS_PORT}"
  -L "${SOCKS_BIND}:${HTTP_PORT}:127.0.0.1:${VM_HTTP_PORT}"
  -o ControlMaster=no
  -o ControlPath=none
  -o ExitOnForwardFailure=yes
  -o ServerAliveInterval=30
  -o ServerAliveCountMax=3
)

ensure_vm_running() {
  local state
  state="$(vm_state)"
  case "$state" in
    Running) log "vm '${VM_NAME}' is running" ;;
    "")      die "instance '${VM_NAME}' is not registered — create it first: scripts/setup-vm.sh" ;;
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

# tinyproxy in the VM, on its loopback only (the ssh -L forward reaches it).
# No ConnectPort lines, so CONNECT (HTTPS) works to any port; no Via header, so
# the proxy doesn't announce itself.
TINYPROXY_CONF="# managed by proxy/scripts/start-vm.sh
User tinyproxy
Group tinyproxy
Port ${VM_HTTP_PORT}
Listen 127.0.0.1
Allow 127.0.0.1
Timeout 600
MaxClients 100
DisableViaHeader Yes
Syslog On
LogLevel Warning"

ensure_http_proxy() {
  limactl shell "$VM_NAME" -- sudo sh -c "
    set -e
    command -v tinyproxy >/dev/null || apk add -q tinyproxy
    if [ \"\$(cat /etc/tinyproxy/tinyproxy.conf 2>/dev/null)\" != '${TINYPROXY_CONF}' ]; then
      printf '%s\n' '${TINYPROXY_CONF}' > /etc/tinyproxy/tinyproxy.conf
      rc-service tinyproxy restart >/dev/null 2>&1 || true
    fi
    rc-update add tinyproxy default >/dev/null 2>&1 || true
    rc-service tinyproxy status >/dev/null 2>&1 || rc-service tinyproxy start >/dev/null
  " || die "could not start tinyproxy in vm '${VM_NAME}'"
  log "vm http proxy (tinyproxy) on its 127.0.0.1:${VM_HTTP_PORT}"
}

ensure_tunnel() {
  if tunnel_up; then
    log "tunnel already up: socks5 ${SOCKS_BIND}:${SOCKS_PORT}, http ${SOCKS_BIND}:${HTTP_PORT}"
    return
  fi
  # an older tunnel without the http forward
  port_listening "$SOCKS_PORT" && { stop_tunnel; sleep 1; }
  log "starting tunnel → ${SSH_HOST}…"
  ssh "${TUNNEL_ARGS[@]}" >>"$SSH_LOG" 2>&1 &
  local pid=$!
  echo "$pid" >"$SSH_PIDFILE"
  local i
  for i in $(seq 1 30); do
    if tunnel_up; then
      log "tunnel ready: socks5 ${SOCKS_BIND}:${SOCKS_PORT}, http ${SOCKS_BIND}:${HTTP_PORT} (pid ${pid})"
      return
    fi
    kill -0 "$pid" 2>/dev/null || die "ssh tunnel exited — see ${SSH_LOG}"
    sleep 0.5
  done
  die "timed out waiting for the tunnel on ${SOCKS_BIND}:${SOCKS_PORT} / ${HTTP_PORT}"
}

# Foreground mode for launchd (proxy autostart): start the VM, then keep the
# tunnel in the foreground. The pidfile holds this shell's pid, so `down` sends
# it TERM and it exits 0 (launchd leaves it stopped); if ssh dies on its own
# (sleep, network change) it exits 1 and launchd starts it again.
serve() {
  ensure_vm_running
  ensure_vm_dns
  ensure_http_proxy
  if port_listening "$SOCKS_PORT" || port_listening "$HTTP_PORT"; then
    stop_tunnel
    sleep 1
    port_listening "$SOCKS_PORT" && die "${SOCKS_BIND}:${SOCKS_PORT} is in use by something else"
    port_listening "$HTTP_PORT" && die "${SOCKS_BIND}:${HTTP_PORT} is in use by something else"
  fi
  log "serving tunnel: socks5 ${SOCKS_BIND}:${SOCKS_PORT}, http ${SOCKS_BIND}:${HTTP_PORT} → ${SSH_HOST}"
  ssh "${TUNNEL_ARGS[@]}" &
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
      log "stopped tunnel (pid ${pid})"
    else
      log "tunnel (pid ${pid}) was not running"
    fi
    rm -f "$SSH_PIDFILE"
  else
    log "no tunnel pidfile — nothing to stop"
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
  if port_listening "$SOCKS_PORT"; then
    echo "socks5: listening on ${SOCKS_BIND}:${SOCKS_PORT}"
  else
    echo "socks5: down"
  fi
  if port_listening "$HTTP_PORT"; then
    echo "http:   listening on ${SOCKS_BIND}:${HTTP_PORT}"
  else
    echo "http:   down"
  fi
  local ip
  ip="$(bridged_ip || true)"
  echo "vm ip:  ${ip:-(lima0 has no address)}"
}

main() {
  require_instance
  case "${1:-up}" in
    up)     ensure_vm_running; ensure_vm_dns; ensure_http_proxy; ensure_tunnel ;;
    serve)  serve ;;
    down)   stop_tunnel ;;
    status) status ;;
    ip)     bridged_ip ;;
    *)      die "usage: $0 [up|serve|down|status|ip]" ;;
  esac
}

main "$@"
