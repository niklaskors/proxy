#!/usr/bin/env -S node --disable-warning=ExperimentalWarning
// proxy: host Chrome with the network identity of the Lima "bridge" VM.
// Node >= 22.18 runs this TypeScript directly; see the README.

import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const USAGE = `Usage: proxy [up|down|status|ip]
       proxy chrome [URL...] [CHROME_FLAGS...]
  up       start the VM and the SOCKS5 proxy on 127.0.0.1:1080 (default)
  down     stop the SOCKS5 proxy (the VM keeps running)
  status   show the VM, proxy and bridged-IP state
  ip       print the VM's bridged-interface IP
  chrome   launch host Chrome through the proxy, with DevTools on 127.0.0.1:9222
  shell    open a subshell whose programs use the proxy (exit to leave);
           with a command, run just that: proxy shell curl https://ifconfig.me
  env      print the proxy variables for this shell: eval "$(proxy env)";
           eval "$(proxy env --unset)" clears them
  autostart enable|disable|status
           start the VM and tunnel when you log in, and restart the tunnel when it drops
           (a LaunchAgent; enable also starts it now, disable stops the tunnel)

shell and env only reach programs that honour ALL_PROXY / HTTPS_PROXY (curl, git, brew, …).
Environment overrides are listed in the README.`;

// Node resolves the ~/.local/bin symlink, so this is the clone's scripts/.
const scripts = (name: string) => fileURLToPath(new URL(`../scripts/${name}`, import.meta.url));

const SOCKS_HOST = process.env.SOCKS_BIND ?? process.env.SOCKS_HOST ?? "127.0.0.1";
const SOCKS_PORT = process.env.SOCKS_PORT ?? "1080";
// socks5h: hostnames are resolved in the VM too, so DNS doesn't leak from the host.
const PROXY_URL = `socks5h://${SOCKS_HOST}:${SOCKS_PORT}`;
const PROXY_VARS = ["ALL_PROXY", "all_proxy", "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy"];
const NO_PROXY = "localhost,127.0.0.1,::1";

function requireProxy(): void {
  if (spawnSync("nc", ["-z", SOCKS_HOST, SOCKS_PORT]).status !== 0) {
    console.error(`proxy: no SOCKS proxy on ${SOCKS_HOST}:${SOCKS_PORT}, run: proxy up`);
    process.exit(1);
  }
}

function proxyEnv(): NodeJS.ProcessEnv {
  const env: NodeJS.ProcessEnv = { ...process.env, NO_PROXY, no_proxy: NO_PROXY, PROXY_ACTIVE: PROXY_URL };
  for (const name of PROXY_VARS) env[name] = PROXY_URL;
  return env;
}

const AGENT_LABEL = "com.user.proxy";
const AGENT_PLIST = path.join(homedir(), "Library", "LaunchAgents", `${AGENT_LABEL}.plist`);
const AGENT_LOG = path.join(homedir(), "Library", "Logs", "proxy.log");
const AGENT_TARGET = `gui/${process.getuid?.()}`;
// Overrides set when enabling are kept for the LaunchAgent, which has no shell environment.
const AGENT_ENV_VARS = ["LIMA_VM", "SOCKS_BIND", "SOCKS_PORT", "VM_DNS"];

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

const [command = "up", ...rest] = process.argv.slice(2);

let result;
switch (command) {
  case "autostart":
    autostart(rest[0]);
  case "up":
    // With autostart on, let launchd run the tunnel so it is restarted when it drops.
    if (existsSync(AGENT_PLIST) && launchctl("kickstart", `${AGENT_TARGET}/${AGENT_LABEL}`).status === 0) {
      console.error("proxy: starting the autostart agent…");
      for (let i = 0; i < 120 && spawnSync("nc", ["-z", SOCKS_HOST, SOCKS_PORT]).status !== 0; i++) {
        spawnSync("sleep", ["0.5"]);
      }
      result = spawnSync("bash", [scripts("start-vm.sh"), "status"], { stdio: "inherit" });
      break;
    }
  // falls through
  case "shell": {
    requireProxy();
    const [cmd, ...args] = rest.length ? rest : [process.env.SHELL ?? "/bin/zsh"];
    if (!rest.length) console.error(`proxy: subshell through ${PROXY_URL}; exit to leave`);
    result = spawnSync(cmd, args, { stdio: "inherit", env: proxyEnv() });
    break;
  }
  case "env":
    if (rest[0] === "--unset") {
      console.log(`unset ${[...PROXY_VARS, "NO_PROXY", "no_proxy", "PROXY_ACTIVE"].join(" ")}`);
    } else {
      requireProxy();
      const env = proxyEnv();
      for (const name of [...PROXY_VARS, "NO_PROXY", "no_proxy", "PROXY_ACTIVE"]) {
        console.log(`export ${name}='${env[name]}'`);
      }
    }
    process.exit(0);
  case "up":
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
