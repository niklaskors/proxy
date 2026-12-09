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
#   scripts/start-vm.sh renew    # renew the VM's DHCP lease on lima0 (after a network change)
#   scripts/start-vm.sh restart  # down, renew, up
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
# Whether traffic gets through the tunnel, for `proxy env` / `proxy on`, which
# only see that the ports listen: "ok", or "down: <reason>". Written by the serve
# watchdog and lease renewals; absent when nothing watches the tunnel.
STATE_FILE="${LIMA_DIR}/proxy.state"

log() { printf '%s\n' "$*" >&2; }
die() { log "error: $*"; exit 1; }

set_state() { printf '%s\n' "$*" >"$STATE_FILE"; }
state_is_down() { [[ "$(cat "$STATE_FILE" 2>/dev/null)" == down:* ]]; }
# Record why the proxy is down, then die with the same reason.
die_down() { set_state "down: $*"; die "$*"; }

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

# Make the VM resolve DNS via the LAN's resolvers on lima0 instead of Lima's
# internal forwarder (192.168.5.x), which would leak lookups through the host
# resolver and defeat the bridged identity. Use the DNS servers from lima0's
# DHCP lease: the gateway isn't always a resolver (offices often hand out
# public ones). Fall back to the gateway when the lease names none.
ensure_vm_dns() {
  local gw dns
  gw="$(lima0_gateway)" || return 0
  [[ -n "$gw" ]] || return 0
  dns="${VM_DNS:-$(limactl shell "$VM_NAME" -- sudo dhcpcd -U -4 lima0 2>/dev/null |
    sed -n "s/^domain_name_servers='\{0,1\}\([^']*\)'\{0,1\}$/\1/p")}"
  local from=dhcp
  # No lease (static address): the Mac is on the same LAN, so use its resolvers.
  if [[ -z "$dns" && "$gw" == "$(host_gateway)" ]]; then
    dns="$(host_dns)"
    from="static, the mac's dhcp servers"
  fi
  if [[ -z "$dns" ]]; then
    dns="$gw"
    from=gateway
  fi
  local conf
  conf="$(printf 'nameserver %s\n' $dns)"
  limactl shell "$VM_NAME" -- sudo sh -c "
    [ \"\$(cat /etc/resolv.conf)\" = '${conf}' ] || printf '%s\n' '${conf}' > /etc/resolv.conf"
  log "vm dns via ${dns// /, } (lima0 ${from})"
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

# Watchdog settings for serve: probe the whole path (ssh forward, tinyproxy, VM
# DNS and egress over lima0) through the local HTTP proxy every interval.
WATCHDOG_INTERVAL="${WATCHDOG_INTERVAL:-20}"
WATCHDOG_FAILS="${WATCHDOG_FAILS:-2}" # consecutive failed probes before recovering
PROBE_URL="${PROBE_URL:-http://connectivitycheck.gstatic.com/generate_204}"

ts() { date '+%Y-%m-%d %H:%M:%S'; }

probe() {
  [[ "$(curl -s -o /dev/null -m 8 -x "http://${SOCKS_BIND}:${HTTP_PORT}" -w '%{http_code}' "$PROBE_URL")" == 204 ]]
}

host_gateway() {
  route -n get default 2>/dev/null | awk '/gateway:/ { print $2; exit }'
}

# The DNS servers from the Mac's own DHCP lease, space-separated, or nothing.
host_dns() {
  local dev
  dev="$(route -n get default 2>/dev/null | awk '/interface:/ { print $2; exit }')"
  [[ -n "$dev" ]] || return 0
  ipconfig getpacket "$dev" 2>/dev/null |
    sed -n 's/^domain_name_server (ip_mult): {\(.*\)}$/\1/p' | tr -d ','
}

# Renew lima0's lease and redo DNS/tinyproxy; in a subshell, since die exits.
recover_vm() {
  ( renew_lease && ensure_vm_dns && ensure_http_proxy ) || log "$(ts) recovery step failed"
}

# Foreground mode for launchd (proxy autostart): start the VM, then keep the
# tunnel in the foreground and watch it. The pidfile holds this shell's pid, so
# `down` sends it TERM and it exits 0 (launchd leaves it stopped). If ssh dies
# (sleep, VM gone) or the proxy stays broken after a lease renewal, it exits 1
# and launchd starts it again.
#
# ssh can stay up while nothing gets out of the VM: after the Mac joins another
# network, lima0 keeps the old lease until it expires. So the watchdog renews
# the lease when the Mac's default gateway changes, and when probes through the
# proxy keep failing.
serve() {
  ensure_vm_running
  ( renew_lease ) || true
  ensure_vm_dns
  ensure_http_proxy
  if port_listening "$SOCKS_PORT" || port_listening "$HTTP_PORT"; then
    stop_tunnel
    sleep 1
    port_listening "$SOCKS_PORT" && die "${SOCKS_BIND}:${SOCKS_PORT} is in use by something else"
    port_listening "$HTTP_PORT" && die "${SOCKS_BIND}:${HTTP_PORT} is in use by something else"
  fi
  log "$(ts) serving tunnel: socks5 ${SOCKS_BIND}:${SOCKS_PORT}, http ${SOCKS_BIND}:${HTTP_PORT} → ${SSH_HOST}"
  ssh "${TUNNEL_ARGS[@]}" &
  local pid=$! sleeper=""
  echo "$$" >"$SSH_PIDFILE"
  trap 'kill "$pid" $sleeper 2>/dev/null; rm -f "$SSH_PIDFILE" "$STATE_FILE"; exit 0' TERM INT

  local fails=0 gw last_gw
  last_gw="$(host_gateway)"
  while kill -0 "$pid" 2>/dev/null; do
    # background sleep + wait, so TERM (proxy down) is handled right away
    sleep "$WATCHDOG_INTERVAL" & sleeper=$!
    wait "$sleeper" 2>/dev/null || true
    sleeper=""
    kill -0 "$pid" 2>/dev/null || break

    gw="$(host_gateway)"
    if [[ -z "$gw" ]]; then
      fails=0 # the Mac is offline; nothing to fix in the VM
      continue
    fi
    if [[ "$gw" != "$last_gw" ]]; then
      log "$(ts) host network changed (gateway ${last_gw:-none} → ${gw}), renewing the vm lease"
      last_gw="$gw"
      recover_vm
      fails=0
      continue
    fi

    if probe; then
      ((fails > 0)) && log "$(ts) proxy reachable again"
      set_state ok
      fails=0
      continue
    fi
    fails=$((fails + 1))
    log "$(ts) probe through the proxy failed (${fails}/${WATCHDOG_FAILS})"
    ((fails < WATCHDOG_FAILS)) && continue

    # keep a more specific reason from a failed lease renewal
    state_is_down || set_state "down: requests through the proxy fail"
    log "$(ts) proxy is down, renewing the vm lease"
    recover_vm
    if probe; then
      log "$(ts) proxy reachable again"
      set_state ok
      fails=0
      continue
    fi
    log "$(ts) still down after renewing, restarting the tunnel"
    kill "$pid" 2>/dev/null || true
    break
  done
  wait "$pid" 2>/dev/null || true
  rm -f "$SSH_PIDFILE"
  die "$(ts) ssh tunnel exited"
}

stop_tunnel() {
  if [[ -f "$SSH_PIDFILE" ]]; then
    local pid
    pid="$(cat "$SSH_PIDFILE")"
    if kill "$pid" 2>/dev/null; then
      # wait for the forwards to close, so a following `up` doesn't see the old tunnel
      local i
      for i in $(seq 1 20); do
        port_listening "$SOCKS_PORT" || port_listening "$HTTP_PORT" || break
        sleep 0.25
      done
      log "stopped tunnel (pid ${pid})"
    else
      log "tunnel (pid ${pid}) was not running"
    fi
    rm -f "$SSH_PIDFILE"
  else
    log "no tunnel pidfile — nothing to stop"
  fi
}

DHCP_TIMEOUT="${DHCP_TIMEOUT:-30}" # seconds to wait for a lease on lima0
STATIC_DHCP_TIMEOUT="${STATIC_DHCP_TIMEOUT:-10}" # the same, when STATIC_FILE has an address for this network

# The router lima0's default route goes through, or nothing. Only a `via`
# route counts: without a lease dhcpcd adds a link-local one ("default dev
# lima0 scope link"), which has no gateway and leads nowhere.
lima0_gateway() {
  limactl shell "$VM_NAME" -- ip -4 route show default dev lima0 2>/dev/null |
    awk '{ for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit } }'
}

# Whether lima0's gateway answers ARP, i.e. it is on the LAN lima0 is on now.
# ARP rather than ping: routers that drop ICMP still answer it.
lima0_gateway_reachable() {
  limactl shell "$VM_NAME" -- sudo arping -c 2 -w 3 -I lima0 "$1" 2>/dev/null |
    grep -q 'Received [1-9]'
}

# Addresses for networks whose DHCP server doesn't answer the VM, one per line:
#   <the Mac's default gateway on that network> <address for lima0>/<prefix>
STATIC_FILE="${LIMA_DIR}/static"

# The static address configured for the network the Mac is on now, or nothing.
static_address() {
  local gw
  gw="$(host_gateway)"
  [[ -n "$gw" && -f "$STATIC_FILE" ]] || return 0
  awk -v gw="$gw" '$1 == gw && $2 ~ /\// { print $2; exit }' "$STATIC_FILE"
}

# Give lima0 the static address for this network; the gateway is the Mac's.
use_static_address() {
  local addr="$1" gw
  gw="$(host_gateway)"
  limactl shell "$VM_NAME" -- sudo sh -c "
    if arping -D -c 2 -w 3 -I lima0 '${addr%/*}' >/dev/null 2>&1; then
      ip addr add '${addr}' brd + dev lima0 &&
        ip route replace default via '${gw}' dev lima0 src '${addr%/*}' metric 100
    else
      exit 3
    fi" >/dev/null 2>&1 ||
    die_down "lima0 got no dhcp lease and the static address ${addr} (${STATIC_FILE}) is in use or couldn't be set"
  log "no dhcp lease on lima0, using the static address ${addr} from ${STATIC_FILE}"
}

# After the Mac joins another network, lima0 keeps the old lease (address and
# gateway) until it expires, so nothing leaves the VM. A rebind (dhcpcd -n) does
# not fix that: it asks to keep the old address, which the new LAN's server
# usually ignores rather than refuses, so the stale lease stays. Release it and
# discover a new one, then check that the new gateway actually answers.
#
# The VM's boot starts dhcpcd for lima0 with -4, and that instance has its own
# pidfile: a plain `dhcpcd -k lima0` doesn't find it ("dhcpcd is not running"),
# so the stale lease stayed and a second dhcpcd was started next to it. Release
# both kinds, drop what is left (static addresses), and start it as the boot does.
renew_lease() {
  [[ "$(vm_state)" == Running ]] || { log "vm '${VM_NAME}' is not running — it gets a fresh lease when it boots"; return 0; }
  log "renewing the dhcp lease on lima0…"
  limactl shell "$VM_NAME" -- sudo sh -c '
    dhcpcd -4 -k lima0; dhcpcd -k lima0
    for i in $(seq 1 20); do ls /run/dhcpcd/lima0*.pid >/dev/null 2>&1 || break; sleep 0.25; done
    ip -4 addr flush dev lima0 scope global
    dhcpcd -4 -b lima0' >/dev/null 2>&1 || true
  local static timeout="$DHCP_TIMEOUT"
  static="$(static_address)"
  # with a static address to fall back on, a server that answers does so quickly
  [[ -n "$static" ]] && timeout="$STATIC_DHCP_TIMEOUT"
  local i gw=""
  for i in $(seq 1 $((timeout * 2))); do
    gw="$(lima0_gateway)"
    [[ -n "$gw" ]] && break
    sleep 0.5
  done
  if [[ -z "$gw" && -n "$static" ]]; then
    use_static_address "$static"
    gw="$(lima0_gateway)"
  fi
  [[ -n "$gw" ]] ||
    die_down "lima0 got no dhcp lease within ${timeout}s — this network's dhcp server doesn't answer the vm (only a link-local address); a static address can be set in ${STATIC_FILE}"
  lima0_gateway_reachable "$gw" ||
    die_down "lima0 got gateway ${gw} but it doesn't answer — the lease doesn't match this network"
  # a fresh lease; the watchdog's next probe says whether traffic gets through
  rm -f "$STATE_FILE"
  log "lima0: $(bridged_ip), gateway ${gw}"
}

# lima0's address; the link-local one dhcpcd adds without a lease only if it is all there is.
bridged_ip() {
  require_instance
  limactl shell "$VM_NAME" -- ip -4 -o addr show lima0 2>/dev/null |
    awk '{ print $4 }' | sort -t. -k1,1n | awk '$1 !~ /^169\.254\./ { print; found = 1; exit } { ll = $1 } END { if (!found && ll) print ll }'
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
  echo "proxy:  $(cat "$STATE_FILE" 2>/dev/null || echo "unknown (no watchdog result)")"
}

main() {
  require_instance
  case "${1:-up}" in
    # without serve nothing watches the tunnel, so drop any old watchdog result
    up)     ensure_vm_running; ensure_vm_dns; ensure_http_proxy; ensure_tunnel; rm -f "$STATE_FILE" ;;
    serve)  serve ;;
    down)   stop_tunnel; rm -f "$STATE_FILE" ;;
    renew)  renew_lease ;;
    restart) stop_tunnel; ensure_vm_running; renew_lease; ensure_vm_dns; ensure_http_proxy; ensure_tunnel; rm -f "$STATE_FILE" ;;
    status) status ;;
    ip)     bridged_ip ;;
    *)      die "usage: $0 [up|serve|down|renew|restart|status|ip]" ;;
  esac
}

main "$@"
