#!/usr/bin/env -S node --disable-warning=ExperimentalWarning --disable-warning=UNDICI-EHPA
// proxy: host Chrome with the network identity of the Lima "bridge" VM.
// Node >= 22.18 runs this TypeScript directly; see the README.

import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const USAGE = `Usage: proxy [up|down|status|ip]
       proxy chrome [URL...] [CHROME_FLAGS...]
  up       start the VM and the tunnel (default): SOCKS5 on 127.0.0.1:1080 and
           HTTP/HTTPS on 127.0.0.1:3128
  down     stop the tunnel (the VM keeps running)
  restart  stop the tunnel, renew the VM's DHCP lease and start it again; use it after
           switching networks (Wi-Fi, office, VPN) when requests through the proxy fail
  status   show the VM, proxy and bridged-IP state
  ip       print the VM's bridged-interface IP
  chrome   launch host Chrome through the proxy, with DevTools on 127.0.0.1:9222
  shell    open a subshell whose programs use the proxy (exit to leave);
           with a command, run just that: proxy shell curl https://ifconfig.me
  env      print the proxy variables for this shell: eval "$(proxy env)";
           eval "$(proxy env --unset)" clears them
  on, off  this shell uses the proxy, or stops using it; needs eval "$(proxy init)" in ~/.zshrc
  init     print the shell function behind proxy on / proxy off (zsh and bash)
  autostart enable|disable|status
           start the VM and tunnel when you log in, and keep them working: restart the tunnel
           when it drops, and renew the VM's lease when the network changes or requests
           through the proxy fail (a LaunchAgent; enable also starts it now, disable stops it)
  system on|off|status
           set macOS's proxy (HTTP, HTTPS and SOCKS) for the active network service, so apps
           such as Safari, Chrome and the cmux browser go through the VM; while it is on, those
           apps have no internet when the tunnel is down. $PROXY_SERVICE picks the service

shell and env set HTTPS_PROXY / HTTP_PROXY to the HTTP proxy (Claude Code, npm, Node's fetch,
curl, git, brew, …) and ALL_PROXY to SOCKS5; programs that ignore them still go out directly.
Environment overrides are listed in the README.`;

// Node resolves the ~/.local/bin symlink, so this is the clone's scripts/.
const scripts = (name: string) => fileURLToPath(new URL(`../scripts/${name}`, import.meta.url));

const SOCKS_HOST = process.env.SOCKS_BIND ?? process.env.SOCKS_HOST ?? "127.0.0.1";
const SOCKS_PORT = process.env.SOCKS_PORT ?? "1080";
const HTTP_PORT = process.env.HTTP_PORT ?? "3128";
// socks5h: hostnames are resolved in the VM too, so DNS doesn't leak from the host.
const SOCKS_URL = `socks5h://${SOCKS_HOST}:${SOCKS_PORT}`;
// Also for HTTPS (CONNECT); the proxy in the VM resolves hostnames, so no DNS leak here either.
const HTTP_URL = `http://${SOCKS_HOST}:${HTTP_PORT}`;
const NO_PROXY = "localhost,127.0.0.1,::1";
const PROXY_VARS: Record<string, string> = {
  ALL_PROXY: SOCKS_URL,
  all_proxy: SOCKS_URL,
  HTTPS_PROXY: HTTP_URL,
  https_proxy: HTTP_URL,
  HTTP_PROXY: HTTP_URL,
  http_proxy: HTTP_URL,
  NO_PROXY,
  no_proxy: NO_PROXY,
  NODE_USE_ENV_PROXY: "1", // Node >= 24's fetch and http honour the variables only with this
  PROXY_ACTIVE: HTTP_URL,
};

const listening = (port: string) => spawnSync("nc", ["-z", SOCKS_HOST, port]).status === 0;

// The autostart watchdog's verdict ("ok" or "down: <reason>"); see STATE_FILE in start-vm.sh.
const STATE_FILE = path.join(homedir(), ".lima", process.env.LIMA_VM ?? "bridge", "proxy.state");

function requireProxy(): void {
  for (const port of [SOCKS_PORT, HTTP_PORT]) {
    if (!listening(port)) {
      console.error(`proxy: nothing listening on ${SOCKS_HOST}:${port}, run: proxy up`);
      process.exit(1);
    }
  }
  // The ports listen while the VM can't reach anything (e.g. no lease on this network).
  let state = "";
  try {
    state = readFileSync(STATE_FILE, "utf8").trim();
  } catch {}
  if (state.startsWith("down")) {
    console.error(`proxy: the tunnel is up but nothing gets through: ${state.replace(/^down:\s*/, "")}`);
    console.error(`proxy: after switching networks run: proxy restart (log: ${AGENT_LOG})`);
    process.exit(1);
  }
}

// NODE_USE_ENV_PROXY makes Node 22 warn on every start that EnvHttpProxyAgent is experimental;
// silence it via NODE_OPTIONS, added to (and on --unset removed from) whatever is already there.
const QUIET_PROXY_WARNING = "--disable-warning=UNDICI-EHPA";
const SH_ADD_NODE_OPTION = `case " $NODE_OPTIONS " in *" ${QUIET_PROXY_WARNING} "*) ;; *) export NODE_OPTIONS="\${NODE_OPTIONS:+$NODE_OPTIONS }${QUIET_PROXY_WARNING}" ;; esac`;
const SH_REMOVE_NODE_OPTION = `NODE_OPTIONS=" $NODE_OPTIONS "; NODE_OPTIONS="\${NODE_OPTIONS// ${QUIET_PROXY_WARNING} / }"; NODE_OPTIONS="\${NODE_OPTIONS# }"; NODE_OPTIONS="\${NODE_OPTIONS% }"; [ -n "$NODE_OPTIONS" ] || unset NODE_OPTIONS`;

function proxyEnv(): NodeJS.ProcessEnv {
  const opts = process.env.NODE_OPTIONS ?? "";
  const nodeOptions = ` ${opts} `.includes(` ${QUIET_PROXY_WARNING} `) ? opts : `${opts} ${QUIET_PROXY_WARNING}`.trim();
  return { ...process.env, ...PROXY_VARS, NODE_OPTIONS: nodeOptions };
}

const AGENT_LABEL = "com.user.proxy";
const AGENT_PLIST = path.join(homedir(), "Library", "LaunchAgents", `${AGENT_LABEL}.plist`);
const AGENT_LOG = path.join(homedir(), "Library", "Logs", "proxy.log");
const AGENT_TARGET = `gui/${process.getuid?.()}`;
// Overrides set when enabling are kept for the LaunchAgent, which has no shell environment.
const AGENT_ENV_VARS = ["LIMA_VM", "SOCKS_BIND", "SOCKS_PORT", "HTTP_PORT", "VM_DNS", "WATCHDOG_INTERVAL", "WATCHDOG_FAILS", "PROBE_URL"];

const xml = (s: string) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");

function agentPlist(): string {
  const env: Record<string, string> = { PATH: "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" };
  for (const name of AGENT_ENV_VARS) if (process.env[name]) env[name] = process.env[name];
  const envXml = Object.entries(env)
    .map(([k, v]) => `    <key>${xml(k)}</key><string>${xml(v)}</string>`)
    .join("\n");
  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${AGENT_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${xml(scripts("start-vm.sh"))}</string>
    <string>serve</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
${envXml}
  </dict>
  <key>RunAtLoad</key><true/>
  <!-- restart when the tunnel drops (exit 1), not after proxy down (exit 0) -->
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>30</integer>
  <!-- the VM's host agent outlives the script; launchd must not kill it -->
  <key>AbandonProcessGroup</key><true/>
  <key>StandardOutPath</key><string>${xml(AGENT_LOG)}</string>
  <key>StandardErrorPath</key><string>${xml(AGENT_LOG)}</string>
</dict>
</plist>
`;
}

const launchctl = (...args: string[]) => spawnSync("launchctl", args, { encoding: "utf8" });

function autostart(action: string | undefined): never {
  switch (action) {
    case "enable": {
      mkdirSync(path.dirname(AGENT_PLIST), { recursive: true });
      writeFileSync(AGENT_PLIST, agentPlist());
      launchctl("bootout", `${AGENT_TARGET}/${AGENT_LABEL}`);
      const res = launchctl("bootstrap", AGENT_TARGET, AGENT_PLIST);
      if (res.status !== 0) {
        console.error(`proxy: launchctl bootstrap failed: ${res.stderr.trim()}`);
        process.exit(1);
      }
      console.log(`autostart enabled: the VM and tunnel start at login (starting now)`);
      console.log(`agent: ${AGENT_PLIST}\nlog:   ${AGENT_LOG}`);
      process.exit(0);
    }
    case "disable":
      launchctl("bootout", `${AGENT_TARGET}/${AGENT_LABEL}`);
      rmSync(AGENT_PLIST, { force: true });
      console.log("autostart disabled: the tunnel is stopped, the VM keeps running");
      process.exit(0);
    case "status": {
      if (!existsSync(AGENT_PLIST)) {
        console.log("autostart: disabled");
        process.exit(0);
      }
      const out = launchctl("print", `${AGENT_TARGET}/${AGENT_LABEL}`).stdout ?? "";
      const state = out.match(/^\s*state = (.+)$/m)?.[1] ?? "not loaded";
      const pid = out.match(/^\s*pid = (\d+)$/m)?.[1];
      console.log(`autostart: enabled (${state}${pid ? `, pid ${pid}` : ""})`);
      console.log(`log:       ${AGENT_LOG}`);
      process.exit(0);
    }
    default:
      console.error(`proxy: usage: proxy autostart enable|disable|status`);
      process.exit(2);
  }
}

const BYPASS_DOMAINS = ["localhost", "127.0.0.1", "::1", "*.local", "169.254.0.0/16"];

const networksetup = (...args: string[]) => spawnSync("networksetup", args, { encoding: "utf8" });

// The network service (e.g. "Wi-Fi") whose device carries the default route.
function activeService(): string {
  if (process.env.PROXY_SERVICE) return process.env.PROXY_SERVICE;
  const route = spawnSync("route", ["-n", "get", "default"], { encoding: "utf8" }).stdout ?? "";
  const device = route.match(/interface: (\S+)/)?.[1];
  const order = networksetup("-listnetworkserviceorder").stdout ?? "";
  for (const [, service, dev] of order.matchAll(/^\(\d+\) (.+)\n\(Hardware Port: .*, Device: (\S*)\)/gm)) {
    if (device && dev === device) return service;
  }
  console.error(`proxy: no network service for the default route (${device ?? "none"}); set PROXY_SERVICE, e.g. Wi-Fi`);
  process.exit(1);
}

function systemProxy(action: string | undefined): never {
  const service = activeService();
  const run = (...args: string[]) => {
    const res = networksetup(...args);
    if (res.status !== 0 || /error|requires admin/i.test(res.stdout + res.stderr)) {
      console.error(`proxy: networksetup ${args.join(" ")} failed: ${(res.stderr || res.stdout).trim()}`);
      console.error("proxy: changing the system proxy may need an admin, try: sudo proxy system " + action);
      process.exit(1);
    }
  };
  switch (action) {
    case "on":
      requireProxy();
      run("-setwebproxy", service, SOCKS_HOST, HTTP_PORT);
      run("-setsecurewebproxy", service, SOCKS_HOST, HTTP_PORT);
      run("-setsocksfirewallproxy", service, SOCKS_HOST, SOCKS_PORT);
      run("-setproxybypassdomains", service, ...BYPASS_DOMAINS);
      console.log(`system proxy on for ${service}: http/https ${HTTP_URL}, socks ${SOCKS_HOST}:${SOCKS_PORT}`);
      process.exit(0);
    case "off":
      run("-setwebproxystate", service, "off");
      run("-setsecurewebproxystate", service, "off");
      run("-setsocksfirewallproxystate", service, "off");
      console.log(`system proxy off for ${service}`);
      process.exit(0);
    case "status": {
      const get = (flag: string) => {
        const out = networksetup(flag, service).stdout ?? "";
        const field = (name: string) => out.match(new RegExp(`^${name}: (.*)$`, "m"))?.[1] ?? "";
        return field("Enabled") === "Yes" ? `${field("Server")}:${field("Port")}` : "off";
      };
      console.log(`service: ${service}`);
      console.log(`http:    ${get("-getwebproxy")}`);
      console.log(`https:   ${get("-getsecurewebproxy")}`);
      console.log(`socks:   ${get("-getsocksfirewallproxy")}`);
      process.exit(0);
    }
    default:
      console.error("proxy: usage: proxy system on|off|status");
      process.exit(2);
  }
}

const [command = "up", ...rest] = process.argv.slice(2);

let result;
switch (command) {
  case "autostart":
    autostart(rest[0]);
  case "system":
    systemProxy(rest[0]);
  case "shell": {
    requireProxy();
    const [cmd, ...args] = rest.length ? rest : [process.env.SHELL ?? "/bin/zsh"];
    if (!rest.length) console.error(`proxy: subshell through ${HTTP_URL} / ${SOCKS_URL}; exit to leave`);
    result = spawnSync(cmd, args, { stdio: "inherit", env: proxyEnv() });
    break;
  }
  case "init":
    // A shell function: only the shell itself can change its own environment.
    console.log(`proxy() {
  case "$1" in
    on) local _proxy_env; _proxy_env=$(command proxy env) && eval "$_proxy_env" ;;
    off) eval "$(command proxy env --unset)" ;;
    *) command proxy "$@" ;;
  esac
}`);
    process.exit(0);
  case "on":
  case "off":
    console.error(`proxy: "proxy ${command}" changes this shell, so it needs the shell function: eval "$(proxy init)"`);
    process.exit(2);
  case "env":
    if (rest[0] === "--unset") {
      console.log(`unset ${Object.keys(PROXY_VARS).join(" ")}`);
      console.log(SH_REMOVE_NODE_OPTION);
    } else {
      requireProxy();
      for (const [name, value] of Object.entries(PROXY_VARS)) console.log(`export ${name}='${value}'`);
      console.log(SH_ADD_NODE_OPTION);
    }
    process.exit(0);
  case "restart":
    // With autostart on, stop the agent's tunnel, renew the lease, and let `up` kickstart it.
    if (existsSync(AGENT_PLIST)) {
      for (const step of ["down", "renew"]) {
        result = spawnSync("bash", [scripts("start-vm.sh"), step], { stdio: "inherit" });
        if (result.status !== 0) break;
      }
      if (result.status !== 0) break;
    } else {
      result = spawnSync("bash", [scripts("start-vm.sh"), "restart"], { stdio: "inherit" });
      break;
    }
  // falls through
  case "up":
    // With autostart on, let launchd run the tunnel so it is restarted when it drops.
    if (existsSync(AGENT_PLIST) && launchctl("kickstart", `${AGENT_TARGET}/${AGENT_LABEL}`).status === 0) {
      console.error("proxy: starting the autostart agent…");
      for (let i = 0; i < 120 && !(listening(SOCKS_PORT) && listening(HTTP_PORT)); i++) {
        spawnSync("sleep", ["0.5"]);
      }
      result = spawnSync("bash", [scripts("start-vm.sh"), "status"], { stdio: "inherit" });
      break;
    }
  // falls through
  case "down":
  case "status":
  case "ip":
    result = spawnSync("bash", [scripts("start-vm.sh"), command], { stdio: "inherit" });
    break;
  case "chrome":
    result = spawnSync(process.execPath, [scripts("attach-chrome.ts"), ...rest], { stdio: "inherit" });
    break;
  case "-h":
  case "--help":
  case "help":
    console.log(USAGE);
    process.exit(0);
  default:
    console.error(`proxy: unknown command "${command}"\n\n${USAGE}`);
    process.exit(2);
}

if (result.error) {
  console.error(`proxy: ${result.error.message}`);
  process.exit(1);
}
process.exit(result.status ?? 1);
