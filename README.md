# proxy

Chrome on the host, network identity of the Lima `bridge` VM.

- `scripts/start-vm.sh` — boots the Lima VM (`~/.lima/bridge`, Alpine, bridged
  networking via `lima0`) and exposes two proxies on the host over one ssh
  connection: **SOCKS5 on `127.0.0.1:1080`** (an SSH dynamic forward) and
  **HTTP/HTTPS on `127.0.0.1:3128`** (tinyproxy in the VM, forwarded with `-L`;
  HTTPS goes through it with `CONNECT`). Connections — including DNS — egress
  from the VM's bridged interface, so the LAN sees the VM's MAC/DHCP identity,
  not the host's.
- `scripts/attach-chrome.ts` — launches host Chrome with the dedicated
  `~/.chrome-bridged` profile through that SOCKS proxy, with a DevTools
  (CDP) endpoint on `127.0.0.1:9222`.

## Install

```sh
ln -s "$PWD/bin/proxy.ts" ~/.local/bin/proxy   # any directory on your PATH
```

The link must point at `bin/proxy.ts` inside the clone (not a copy of it): it runs the scripts in `scripts/`.
Node 22.18 or newer runs it directly, so no `npm install` is needed.

### The VM

`lima.yaml` defines the `bridge` VM: Alpine, no host mounts, and one bridged NIC (`lima0`) via
socket_vmnet. Create it once (needs `brew install lima`; asks for your password via sudo):

```sh
scripts/setup-vm.sh                        # bridges en0
BRIDGE_INTERFACE=en7 scripts/setup-vm.sh   # …or another host interface
```

It installs socket_vmnet root-owned at `/opt/socket_vmnet/bin` (Lima won't use Homebrew's
user-writable copy) and Lima's sudoers entry (`/private/etc/sudoers.d/lima`), then runs
`limactl create --name=bridge lima.yaml` and starts the VM. Each step is skipped when already done, so
rerun it after changing the bridged interface in `~/.lima/_config/networks.yaml`.

On a network that intercepts TLS (Zscaler and the like) the VM has to trust the interception CA, or
`apk` can't install anything. `setup-vm.sh` exports the CA certificates of the macOS System keychain
(where MDM puts corporate CAs) to `~/.lima/_config/bridge-ca-certs.pem` and gives them to the VM;
`CA_CERTS=<file.pem>` uses a file instead, `CA_CERTS=none` none.

`lima.yaml` also works around three quirks of Alpine's cloud image, each commented there: cloud-init
locks Lima's user, which Alpine's PAM-less sshd treats as "no logins at all"; sshd refuses TCP
forwarding by default; and `dhcpcd` ignores the route metrics that make `lima0` the default route,
which would send traffic out through Lima's NAT, i.e. the host.

## Usage

```sh
proxy               # start VM + tunnel (same as proxy up)
proxy chrome        # attach Chrome through the tunnel
proxy status        # vm / tunnel / bridged-ip state
proxy down          # stop the tunnel (VM keeps running)
proxy restart       # down, renew the VM's DHCP lease, up — after switching networks

proxy shell                         # subshell whose traffic uses the tunnel; exit to leave
proxy shell curl https://ifconfig.me   # one command through the tunnel
eval "$(proxy env)"                 # this shell uses the tunnel
eval "$(proxy env --unset)"         # …and stops using it
proxy on / proxy off                # the same, once ~/.zshrc has: eval "$(proxy init)"
```

Open a URL directly: `proxy chrome https://ifconfig.me`

`shell` and `env` set `HTTPS_PROXY` / `HTTP_PROXY` (and lowercase) to the HTTP proxy
`http://127.0.0.1:3128`, which clients without SOCKS support need (Claude Code, npm, Node), and `ALL_PROXY`
to `socks5h://127.0.0.1:1080`. Either way hostnames are resolved in the VM, so DNS doesn't leak. They also
set `NODE_USE_ENV_PROXY=1`, so Node's `fetch` uses the proxy, and `PROXY_ACTIVE` for your prompt. Programs
that ignore these variables, such as `ssh`, still go out directly.

### Autostart

```sh
proxy autostart enable    # start VM + tunnel at login, and now
proxy autostart status
proxy autostart disable   # stop the tunnel (VM keeps running) and remove the agent
```

This installs a LaunchAgent (`~/Library/LaunchAgents/com.user.proxy.plist`, log in
`~/Library/Logs/proxy.log`) that runs `scripts/start-vm.sh serve`: the VM is started and the tunnel
kept in the foreground, so launchd restarts it when it drops (after sleep or a network change).
A watchdog also covers the case where ssh stays up but nothing gets out of the VM (lima0 still holds
the lease of the previous network): when the Mac's default gateway changes it renews the VM's lease,
and every `WATCHDOG_INTERVAL` seconds (20) it fetches `PROBE_URL` through the HTTP proxy; after
`WATCHDOG_FAILS` (2) failures in a row it renews the lease and resets the VM's DNS, and if that
doesn't help it exits so launchd restarts the tunnel.

Some networks' DHCP servers don't answer the VM at all (it ends up with only a link-local address).
For those, put an address in `~/.lima/bridge/static`, one network per line: the Mac's default gateway
on that network, then the address and prefix for `lima0`. It is used when no lease arrives within
`STATIC_DHCP_TIMEOUT` seconds (10) and nothing else on the LAN answers for it; the gateway and DNS
servers are the Mac's.

```
192.168.0.1 192.168.30.77/19
```

`proxy down` stops it until `proxy up` or the next login. It runs at login, not at boot, since the VM is your
user's. Overrides such as `SOCKS_PORT` set when enabling are kept in the agent.

The `npm run vm`, `vm:status`, `vm:down` and `chrome` scripts still work too.

### System proxy

```sh
proxy system on       # macOS proxy → the VM, for the active network service
proxy system status
proxy system off
```

Sets the HTTP, HTTPS (`127.0.0.1:3128`) and SOCKS (`127.0.0.1:1080`) proxies of the network service
carrying the default route (e.g. Wi-Fi; `PROXY_SERVICE` picks another), with local addresses bypassed.
Apps that use the system proxy — Safari, Chrome, the cmux browser, most native apps — then go through the
VM; terminal tools still go by the environment variables above. While it is on, those apps have no internet
when the tunnel is down, and a switch to another network service (e.g. Ethernet) isn't covered.

## Environment overrides

| Variable             | Default                | Used by            |
| -------------------- | ---------------------- | ------------------ |
| `LIMA_VM`            | `bridge`               | `start-vm.sh`, `setup-vm.sh` |
| `BRIDGE_INTERFACE`   | `en0` (Lima's default) | `setup-vm.sh`      |
| `CA_CERTS`           | System keychain CAs    | `setup-vm.sh`      |
| `SOCKS_PORT`         | `1080`                 | both               |
| `HTTP_PORT`          | `3128`                 | `start-vm.sh`, `proxy` |
| `SOCKS_BIND` / `SOCKS_HOST` | `127.0.0.1`     | both               |
| `VM_DNS`             | LAN gateway on `lima0` | `start-vm.sh`      |
| `PROXY_SERVICE`      | service of the default route | `proxy system` |
| `CHROME_BIN`         | autodetected           | `attach-chrome.ts` |
| `CHROME_PROFILE`     | `~/.chrome-bridged`    | `attach-chrome.ts` |
| `CHROME_DEBUG_PORT`  | `9222`                 | `attach-chrome.ts` |
