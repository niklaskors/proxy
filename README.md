# proxy

Chrome on the host, network identity of the Lima `bridge` VM.

- `scripts/start-vm.sh` — boots the Lima VM (`~/.lima/bridge`, Alpine, bridged
  networking via `lima0`) and exposes a **SOCKS5 proxy on the host**
  (`127.0.0.1:1080`) implemented as an SSH dynamic forward. Connections —
  including DNS — egress from the VM's bridged interface, so the LAN sees the
  VM's MAC/DHCP identity, not the host's.
- `scripts/attach-chrome.ts` — launches host Chrome with the dedicated
  `~/.chrome-bridged` profile through that SOCKS proxy, with a DevTools
  (CDP) endpoint on `127.0.0.1:9222`.

## Install

```sh
ln -s "$PWD/bin/proxy.ts" ~/.local/bin/proxy   # any directory on your PATH
```

The link must point at `bin/proxy.ts` inside the clone (not a copy of it): it runs the scripts in `scripts/`.
Node 22.18 or newer runs it directly, so no `npm install` is needed.

## Usage

```sh
proxy               # start VM + socks5 tunnel (same as proxy up)
proxy chrome        # attach Chrome through the tunnel
proxy status        # vm / tunnel / bridged-ip state
proxy down          # stop the tunnel (VM keeps running)

proxy shell                         # subshell whose traffic uses the tunnel; exit to leave
proxy shell curl https://ifconfig.me   # one command through the tunnel
eval "$(proxy env)"                 # this shell uses the tunnel
eval "$(proxy env --unset)"         # …and stops using it
```

Open a URL directly: `proxy chrome https://ifconfig.me`

### Autostart

```sh
proxy autostart enable    # start VM + tunnel at login, and now
proxy autostart status
proxy autostart disable   # stop the tunnel (VM keeps running) and remove the agent
```

This installs a LaunchAgent (`~/Library/LaunchAgents/com.user.proxy.plist`, log in
`~/Library/Logs/proxy.log`) that runs `scripts/start-vm.sh serve`: the VM is started and the tunnel
kept in the foreground, so launchd restarts it when it drops (after sleep or a network change).
`proxy down` stops it until `proxy up` or the next login. It runs at login, not at boot, since the VM is your
user's. Overrides such as `SOCKS_PORT` set when enabling are kept in the agent.

`shell` and `env` set `ALL_PROXY` / `HTTPS_PROXY` / `HTTP_PROXY` (and lowercase) to
`socks5h://127.0.0.1:1080`, so DNS is resolved in the VM too, plus `PROXY_ACTIVE` for your prompt. Only
programs that honour those variables use the tunnel (curl, git, brew, pip, …); others, such as `ssh` or
Node's `fetch`, still go out directly.

The `npm run vm`, `vm:status`, `vm:down` and `chrome` scripts still work too.

## Environment overrides

| Variable             | Default                | Used by            |
| -------------------- | ---------------------- | ------------------ |
| `LIMA_VM`            | `bridge`               | `start-vm.sh`      |
| `SOCKS_PORT`         | `1080`                 | both               |
| `SOCKS_BIND` / `SOCKS_HOST` | `127.0.0.1`     | both               |
| `VM_DNS`             | LAN gateway on `lima0` | `start-vm.sh`      |
| `CHROME_BIN`         | autodetected           | `attach-chrome.ts` |
| `CHROME_PROFILE`     | `~/.chrome-bridged`    | `attach-chrome.ts` |
| `CHROME_DEBUG_PORT`  | `9222`                 | `attach-chrome.ts` |
