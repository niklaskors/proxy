#!/usr/bin/env bash
# One-time setup of the Lima "bridge" VM defined in lima.yaml:
#
# 1. socket_vmnet, which Lima needs for the bridged NIC, installed root-owned
#    at /opt/socket_vmnet/bin/socket_vmnet (Lima refuses a user-writable one,
#    such as Homebrew's copy).
# 2. Lima's sudoers entry (/private/etc/sudoers.d/lima), so starting the VM
#    can launch socket_vmnet without a password prompt.
# 3. The instance itself: limactl create --name=bridge lima.yaml, then start.
#
# Steps 1 and 2 use sudo. Each step is skipped when already done.
#
# Usage: scripts/setup-vm.sh   (BRIDGE_INTERFACE=en7 to bridge another interface)

set -euo pipefail

VM_NAME="${LIMA_VM:-bridge}"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOCKET_VMNET=/opt/socket_vmnet/bin/socket_vmnet
SUDOERS=/private/etc/sudoers.d/lima
NETWORKS_YAML="${HOME}/.lima/_config/networks.yaml"

log() { printf '%s\n' "$*" >&2; }
die() { log "error: $*"; exit 1; }

command -v limactl >/dev/null || die "limactl not found — brew install lima"

# 1. socket_vmnet
if [[ -x "$SOCKET_VMNET" ]]; then
  log "socket_vmnet: ${SOCKET_VMNET}"
else
  command -v brew >/dev/null || die "brew not found; install socket_vmnet to ${SOCKET_VMNET} yourself"
  brew list socket_vmnet >/dev/null 2>&1 || brew install socket_vmnet
  src="$(brew --prefix socket_vmnet)/bin/socket_vmnet"
  log "installing ${src} → ${SOCKET_VMNET} (sudo)"
  sudo install -d -o root -g wheel -m 755 /opt/socket_vmnet /opt/socket_vmnet/bin
  sudo install -o root -g wheel -m 755 "$src" "$SOCKET_VMNET"
fi

# networks.yaml: Lima writes its default (bridged → en0) the first time it is
# needed; write it now so BRIDGE_INTERFACE can change the interface first.
if [[ ! -f "$NETWORKS_YAML" ]]; then
  limactl sudoers >/dev/null 2>&1 || true # makes Lima write its default config
fi
[[ -f "$NETWORKS_YAML" ]] || die "Lima did not write ${NETWORKS_YAML}"
# Lima's default points at whatever socket_vmnet it finds first — Homebrew's
# user-owned copy, which it then refuses. Use the root-owned one.
if ! grep -qE "^  socketVMNet: \"?${SOCKET_VMNET}\"?\$" "$NETWORKS_YAML"; then
  sed -i '' -E "s|^(  socketVMNet:).*|\\1 \"${SOCKET_VMNET}\"|" "$NETWORKS_YAML"
  log "networks.yaml: socketVMNet → ${SOCKET_VMNET}"
fi
if [[ -n "${BRIDGE_INTERFACE:-}" ]]; then
  # the "interface:" line inside the "bridged:" block
  awk -v ifc="$BRIDGE_INTERFACE" '
    /^  [a-z]+:/ { in_bridged = ($1 == "bridged:") }
    in_bridged && /^    interface:/ { sub(/interface:.*/, "interface: " ifc) }
    { print }' "$NETWORKS_YAML" >"${NETWORKS_YAML}.tmp" && mv "${NETWORKS_YAML}.tmp" "$NETWORKS_YAML"
  log "bridging ${BRIDGE_INTERFACE} (${NETWORKS_YAML})"
fi

# 2. sudoers (regenerated each run so it matches the current networks.yaml)
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
limactl sudoers >"$tmp"
if sudo test -f "$SUDOERS" && sudo cmp -s "$tmp" "$SUDOERS"; then
  log "sudoers: ${SUDOERS} up to date"
else
  log "installing ${SUDOERS} (sudo)"
  sudo install -o root -g wheel -m 440 "$tmp" "$SUDOERS"
fi

# Extra CAs for the guest: networks that intercept TLS (Zscaler, …) re-sign
# with a corporate CA that macOS trusts via the System keychain, but the VM
# doesn't. Export the CA certificates from there (CA_CERTS=<pem> to use a file
# instead, CA_CERTS=none for none). Rewritten on every run; Lima reads the file
# at each VM start.
export_system_cas() {
  local pem cert
  pem="$(security find-certificate -a -p /Library/Keychains/System.keychain 2>/dev/null)" || return 0
  # one cert at a time; keep those with basicConstraints CA:TRUE
  while IFS= read -r -d $'\x1e' cert; do
    [[ -n "$cert" ]] || continue
    if printf '%s\n' "$cert" | openssl x509 -noout -text 2>/dev/null | grep -q 'CA:TRUE'; then
      printf '%s\n' "$cert"
    fi
  done < <(printf '%s\n' "$pem" | awk '/-----END CERTIFICATE-----/ { print; printf "\x1e"; next } { print }')
}

CA_FILE="${HOME}/.lima/_config/${VM_NAME}-ca-certs.pem"
case "${CA_CERTS:-system}" in
  none)   : >"$CA_FILE" ;;
  system) export_system_cas >"$CA_FILE" ;;
  *)      [[ -f "$CA_CERTS" ]] || die "CA_CERTS: no such file ${CA_CERTS}"
          cp "$CA_CERTS" "$CA_FILE" ;;
esac
log "guest CA certs: $(grep -c 'BEGIN CERTIFICATE' "$CA_FILE" || true) in ${CA_FILE}"

# 3. the instance
if limactl list -q 2>/dev/null | grep -qx "$VM_NAME"; then
  log "instance '${VM_NAME}' already exists"
else
  log "creating instance '${VM_NAME}' from ${REPO_DIR}/lima.yaml"
  limactl create --tty=false --name="$VM_NAME" \
    --set ".caCerts.files = [\"${CA_FILE}\"]" "${REPO_DIR}/lima.yaml"
fi
[[ "$(limactl list --format '{{.Status}}' "$VM_NAME")" == Running ]] || limactl start "$VM_NAME"

ip="$(limactl shell "$VM_NAME" -- ip -4 -o addr show lima0 2>/dev/null | awk '{ print $4 }' | head -n1)"
log "vm '${VM_NAME}' running; lima0: ${ip:-(no address yet)}"
log "next: proxy up"
